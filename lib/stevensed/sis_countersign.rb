# frozen_string_literal: true

module Stevensed
  # StevensED: the automatic StevensED countersignature on SIS forms.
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
    SIGNATURE_ENV = 'STEVENSED_COUNTERSIGN_SIGNATURE'
    NAME_ENV = 'STEVENSED_COUNTERSIGN_NAME'
    DEFAULT_SIGNATURE = 'StevensED LLC'
    SIGNATURE_FIELD = 'StevensED — Signature'
    NAME_FIELD = 'StevensED — Printed name'
    DATE_FIELD = 'StevensED — Date'
    EVENT_TYPE = 'stevensed_countersigned_automatically'
    BASIS = 'Applied by StevensED Agreements after every family signer had signed. No person signed at that time'
    # Read by Stevensed::SisEvents (submission.countersigned "automatic").
    COUNTERSIGNED_KEY = 'stevensed_countersigned'

    RESUME_AFTER = 5.minutes
    CLAIM_FOR = 1.hour
    CLAIMED_KEY = 'stevensed_completion_claimed_at'
    NOTIFIED_KEY = 'stevensed_completion_sent_at'

    module_function

    # A SIS submission of a countersigned form whose family signers have all completed and whose StevensED slot is
    # still open.
    def due?(submission)
      office = Sis.staff_submitter(submission)

      return false unless FORMS.include?(IdentityEvents.form_base(Sis.form(submission).first))
      return false unless office && Sis.family_signed?(submission)
      return false if office.completed_at? || office.declined_at? || submission.archived_at?

      # StevensED never binds itself to a form whose signer did not agree to sign electronically.
      submission.submitters.all? { |s| s.id == office.id || Consents.accepted?(s) }
    end

    # Completes the StevensED slot when it is due and nothing is missing. Returns the submitter, or nil. Callers use
    # .call_locked, which also queues the completion job.
    def call(submission)
      submission.reload
      return unless due?(submission)

      office = Sis.staff_submitter(submission)
      name = ENV.fetch(NAME_ENV, '').squish.presence

      return wait(submission, "#{NAME_ENV} is not set") unless name

      values = { SIGNATURE_FIELD => signature_text, NAME_FIELD => name, DATE_FIELD => Stevensed.today.iso8601 }
      missing = missing_required(submission, office, values.keys)

      return wait(submission, "required StevensED fields are empty: #{missing.join(', ')}") if missing.any?

      complete!(office, values, name)
    end

    # Two family signers can finish at once: the row lock lets one of them countersign, and the other then finds
    # the slot completed. The completion job is queued after the commit.
    def call_locked(submission)
      return resume(submission.reload) unless due?(submission)

      office = submission.transaction do
        submission.lock!
        call(submission)
      end

      enqueue_completion(office) if office
      office
    end

    # A signature that was saved while its completion was never queued, or never finished: the form then has no
    # NOTIFIED_KEY. StevensedSisSweepJob brings each one here again until it has.
    def resume(submission)
      office = Sis.staff_submitter(submission)

      return if submission.archived_at? || !office&.completed_at? || submission.preferences.to_h[NOTIFIED_KEY]
      return unless office.metadata.to_h[COUNTERSIGNED_KEY] == 'automatic'

      enqueue_completion(office) if claim_resume(submission, office)

      nil
    end

    # One caller at a time queues the completion again. A claim ends after CLAIM_FOR, in case the process that made it
    # stopped before it queued anything.
    def claim_resume(submission, office)
      submission.with_lock do
        prefs = submission.preferences.to_h
        claimed_at = prefs[CLAIMED_KEY]&.to_time

        next if prefs[NOTIFIED_KEY] || office.completed_at > RESUME_AFTER.ago
        next if claimed_at && claimed_at > CLAIM_FOR.ago

        submission.update!(preferences: prefs.merge(CLAIMED_KEY => Time.current.iso8601))
      end
    end

    # The completion emails and webhooks of a SIS form go out once, however many completion jobs run. The mark is saved
    # with them under the row lock, so a job that stops partway leaves no mark and the next one sends them.
    def notify_once(submission)
      return yield unless Sis.sis_submission?(submission)

      submission.with_lock do
        next if submission.preferences.to_h[NOTIFIED_KEY]

        yield
        submission.update!(preferences: submission.preferences.to_h.merge(NOTIFIED_KEY => Time.current.iso8601))
      end
    end

    def enqueue_completion(office)
      is_last = Submissions.maybe_update_completed_at(office.submission) || office.submission.reload.completed_at?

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
