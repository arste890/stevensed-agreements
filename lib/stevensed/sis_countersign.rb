# frozen_string_literal: true

module Stevensed
  # StevensED: the automatic StevensED countersignature on SIS forms (Alec Stevens's decision of December 3, 2026,
  # "Automatic, if feasible"; design section 2.5).
  #
  # For a submission created through POST /stevensed/sis/requests whose form is FRM-103, FRM-104, FRM-201, or
  # FRM-202, once every family signer has completed, Agreements completes the StevensED submitter itself:
  #   "StevensED — Signature"     the text in STEVENSED_COUNTERSIGN_SIGNATURE (default "StevensED LLC"), drawn as a
  #                               typed signature (Submitters::NormalizeValues takes text under 60 characters);
  #   "StevensED — Printed name"  STEVENSED_COUNTERSIGN_NAME. It has no default: when it is unset nothing is
  #                               countersigned, and the slot waits for an official;
  #   "StevensED — Date"          today in America/Denver.
  # Any other required StevensED field must already hold a value from the request's stevensed_values (set when the
  # submission was created); if one is empty, the slot is left for an official. The completion takes the path the
  # API update takes (PUT /api/submitters/:id with completed: true), so the result documents, the Vault seal, the
  # webhooks, and the completion events all follow as for any signer. The submission's event log records
  # stevensed_countersigned_automatically with the printed name, the basis, and the request ID.
  #
  # FRM-108 and FRM-301 are never countersigned automatically: COPPA verification stays with a person.
  module SisCountersign
    FORMS = %w[FRM-103 FRM-104 FRM-201 FRM-202].freeze
    NEVER = %w[FRM-108 FRM-301].freeze
    SIGNATURE_ENV = 'STEVENSED_COUNTERSIGN_SIGNATURE'
    NAME_ENV = 'STEVENSED_COUNTERSIGN_NAME'
    DEFAULT_SIGNATURE = 'StevensED LLC'
    SIGNATURE_FIELD = 'StevensED — Signature'
    NAME_FIELD = 'StevensED — Printed name'
    DATE_FIELD = 'StevensED — Date'
    EVENT_TYPE = 'stevensed_countersigned_automatically'
    BASIS = "Automatic countersignature for StevensED LLC under Alec Stevens's decision of December 3, 2026"
    # Read by Stevensed::SisEvents (submission.countersigned "automatic").
    COUNTERSIGNED_KEY = 'stevensed_countersigned'

    module_function

    def form_base(submission)
      submission.template&.external_id.to_s[PolicySync::FORM_EXTERNAL_ID, :key].to_s[/\AFRM-\d{3}/]
    end

    def staff_submitter(submission)
      roles = submission.template_submitters.to_a.index_by { |s| s['uuid'] }

      submission.submitters.find { |s| Sis.staff_role?(roles.dig(s.uuid, 'name')) }
    end

    # A SIS submission of a countersigned form whose family signers have all completed and whose StevensED slot is
    # still open.
    def due?(submission)
      base = form_base(submission)
      office = staff_submitter(submission)

      return false if base.nil? || NEVER.include?(base) || FORMS.exclude?(base)
      return false unless office && Sis.sis_submission?(submission)
      return false if office.completed_at? || office.declined_at? || submission.archived_at? || submission.expired?

      submission.submitters.reject { |s| s.id == office.id }.all?(&:completed_at?)
    end

    # Completes the StevensED slot when it is due and nothing is missing. Returns the submitter, or nil. Callers use
    # .call_locked, which also queues the completion job.
    def call(submission)
      submission.reload
      return unless due?(submission)

      office = staff_submitter(submission)
      name = ENV.fetch(NAME_ENV, '').squish.presence

      return wait(submission, "#{NAME_ENV} is not set") unless name

      values = { SIGNATURE_FIELD => signature_text, NAME_FIELD => name, DATE_FIELD => today.iso8601 }
      missing = missing_required(submission, office, values.keys)

      return wait(submission, "required StevensED fields are empty: #{missing.join(', ')}") if missing.any?

      complete!(office, values, name)
    end

    # Two family signers can finish at once: the row lock lets one of them countersign, and the other then finds
    # the slot completed. The completion job is queued after the commit.
    def call_locked(submission)
      return unless due?(submission)

      office = submission.transaction do
        submission.lock!
        call(submission)
      end

      enqueue_completion(office) if office
      office
    end

    def enqueue_completion(office)
      is_last = Submissions.maybe_update_completed_at(office.submission)

      ProcessSubmitterCompletionJob.perform_async('submitter_id' => office.id, 'is_last' => is_last)
    end

    # The event log and audit log line for EVENT_TYPE (Stevensed::Records.event_text).
    def event_text(data, submitter_name)
      I18n.t('submission_event_names.stevensed_countersigned_automatically_html',
             name: ERB::Util.html_escape(data['printed_name'].presence || submitter_name),
             basis: ERB::Util.html_escape(data['basis'].presence || BASIS),
             request_id: ERB::Util.html_escape(data['request_id'].to_s))
    end

    def signature_text
      text = ENV.fetch(SIGNATURE_ENV, '').squish.presence || DEFAULT_SIGNATURE

      text.length < 60 ? text : DEFAULT_SIGNATURE
    end

    def today
      Time.current.in_time_zone(PolicySync::TIME_ZONE).to_date
    end

    def fields(submission)
      submission.template_fields.presence || submission.template.fields
    end

    # Required StevensED fields, other than the three filled here, that hold no value.
    def missing_required(submission, office, filled)
      fields(submission).select do |f|
        f['submitter_uuid'] == office.uuid && f['required'] && filled.exclude?(f['name']) &&
          office.values[f['uuid']].blank?
      end.pluck('name')
    end

    def wait(submission, reason)
      Rails.logger.info("StevensED countersignature for submission #{submission.id} waits for an official: #{reason}")

      nil
    end

    # The steps of Api::SubmittersController#update for { completed: true, values: }.
    def complete!(office, values, name)
      submission = office.submission
      template = office.template || Template.new(submitters: submission.template_submitters, account: office.account)
      role = submission.template_submitters.find { |s| s['uuid'] == office.uuid }['name']
      params = ActionController::Parameters.new(role:, values: values.compact, completed: true).permit!

      normalized, new_attachments = Submissions::NormalizeParamUtils.normalize_submitter_params!(
        params, template, for_submitter: office, purpose: :api
      )

      Submissions::CreateFromSubmitters.maybe_set_template_fields(submission, [normalized],
                                                                  default_submitter_uuid: office.uuid)
      submission.template_fields ||= submission.template.fields
      submission.template_schema ||= submission.template.schema

      normalized_values = normalized[:values]
      normalized_values = normalized_values.to_unsafe_h if normalized_values.respond_to?(:to_unsafe_h)

      assign_completed!(office, normalized_values.to_h)

      ApplicationRecord.transaction do
        Submissions::NormalizeParamUtils.save_default_value_attachments!(new_attachments, [office])

        office.save!
        submission.save!

        SubmissionEvent.create!(submitter: office, event_type: 'api_complete_form')
        SubmissionEvent.create!(submitter: office, event_type: EVENT_TYPE,
                                data: { 'printed_name' => name, 'basis' => BASIS,
                                        'request_id' => office.metadata.to_h[Sis::REQUEST_ID_KEY] })
      end

      office
    end

    def assign_completed!(office, values)
      office.values = office.values.merge(values)
      office.metadata = office.metadata.to_h.merge(COUNTERSIGNED_KEY => 'automatic')
      office.completed_at = Time.current
      office.values = Submitters::SubmitValues.merge_default_values(office)
      office.values = Submitters::SubmitValues.maybe_remove_condition_values(
        office, formula_values: Submitters::SubmitValues.build_formula_values(office)
      )

      formula_values = Submitters::SubmitValues.build_formula_values(office)

      if formula_values.present?
        office.values = office.values.merge(formula_values)
        office.values = Submitters::SubmitValues.maybe_remove_condition_values(office)
      end

      office.values = Submitters::SubmitValues.replace_current_date_placeholders(office)
    end
  end
end
