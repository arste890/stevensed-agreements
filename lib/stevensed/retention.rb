# frozen_string_literal: true

module Stevensed
  # StevensED: retention of signed records under the Records Retention Policy (INF-002, January 2027 version).
  #
  # Signed agreements are kept (INF-002 §3.7: at least their minimum period, and StevensED may retain them
  # indefinitely). Nothing here deletes a signed record. The one deletion is FRM-105 (Student Information, Emergency
  # Contact, and Medical Authorization), whose health and emergency information is deleted 3 years after 31 December
  # of the year in which the academic year that the form covers ends (§3.3). The signature record is kept, together
  # with the form's Document ID, version, signers and dates (§3.7(d)). Where FRM-105 is part of a document signed
  # together with other forms, only its entries are deleted, and a record of the deletion is kept. A litigation
  # hold suspends every deletion (§3.7(h), §4).
  #
  # The deletion clears the health and emergency entries from the signing service's database and regenerates the
  # signed document and its audit log without them, sealed again by StevensED. The fingerprints of the documents
  # before the deletion are kept in the deletion record and shown in the record's event log.
  #
  # The academic year that a form covers is not a field on FRM-105, so it is taken from the date the form was
  # completed: StevensED's academic year runs from the Fall Term to the Summer Term, so a form completed from
  # January to May covers the year ending that summer, and one completed from June onwards the year that ends the
  # next summer. A form completed in June to August may cover the year just ending, so the later year is used:
  # deletion may come late, never early.
  module Retention
    RULE_FRM105 = 'INF-002 §3.3 and §3.7(d): FRM-105 health and emergency information, 3 years after 31 December ' \
                  'of the year in which the academic year it covers ends'
    FRM105 = 'FRM-105'
    ENVELOPE_FIELD_PREFIX = /\A105\s+/
    YEARS_AFTER = 3
    NEXT_YEAR_FROM_MONTH = 6

    # Sections of FRM-105 that hold health and emergency information: emergency contacts, health information,
    # emergency medical authorization and emergency medication authorization. The Minor Student (and Under-13)
    # version numbers them 5 to 8, the Adult Student version 2 to 5.
    HEALTH_SECTIONS = { minor: %w[5 6 7 8], adult: %w[2 3 4 5] }.freeze

    HOLD_KEY = 'stevensed_litigation_hold'
    DELETED_KEY = 'stevensed_health_deleted'

    module_function

    # -- Periods ---------------------------------------------------------------------------------------------------

    def completed_on(submission)
      time = submission.submitters.filter_map(&:completed_at).max

      time&.in_time_zone(submission.account.timezone.presence || 'UTC')&.to_date
    end

    def academic_year_end_year(date)
      date.month >= NEXT_YEAR_FROM_MONTH ? date.year + 1 : date.year
    end

    def frm105_period_end(submission)
      date = completed_on(submission)

      return unless date

      Date.new(academic_year_end_year(date) + YEARS_AFTER, 12, 31)
    end

    # -- Which records and fields ----------------------------------------------------------------------------------

    def form_key(submission)
      key, = Records.form_key_and_version(submission)

      key.to_s
    end

    def standalone_frm105?(submission)
      form_key(submission).split('-').first(2).join('-') == FRM105
    end

    def envelope_with_frm105?(submission)
      return false if standalone_frm105?(submission)

      submission.template_fields.to_a.any? { |f| f['name'].to_s.match?(ENVELOPE_FIELD_PREFIX) }
    end

    def applies?(submission)
      standalone_frm105?(submission) || envelope_with_frm105?(submission)
    end

    def variant(submission)
      text = standalone_frm105?(submission) ? form_key(submission) : submission.template&.external_id.to_s

      text.match?(/-a(?:[@_-]|\z)/i) ? :adult : :minor
    end

    def health_field?(name, variant, envelope:)
      name = name.to_s

      if envelope
        return false unless name.match?(ENVELOPE_FIELD_PREFIX)

        name = name.sub(ENVELOPE_FIELD_PREFIX, '')
      end

      section = name[/\A(\d+A?)\.\s/, 1]

      section.present? && HEALTH_SECTIONS.fetch(variant).include?(section)
    end

    def health_fields(submission)
      envelope = envelope_with_frm105?(submission)
      kind = variant(submission)

      submission.template_fields.to_a.select { |f| health_field?(f['name'], kind, envelope:) }
    end

    def completed?(submission)
      submission.submitters.any? && submission.submitters.all? { |s| s.completed_at? || s.declined_at? } &&
        submission.submitters.any?(&:completed_at?)
    end

    def deleted?(submission)
      submission.preferences.to_h[DELETED_KEY].present?
    end

    # -- Litigation holds ------------------------------------------------------------------------------------------

    def hold(submission)
      submission.preferences.to_h[HOLD_KEY].presence
    end

    def held?(submission)
      hold(submission).present?
    end

    def place_hold!(submission, user:, note:)
      note = note.to_s.strip.first(200)
      info = { 'placed_at' => Time.current.iso8601, 'user_id' => user&.id,
               'user_name' => user&.full_name.presence || user&.email, 'note' => note.presence }.compact

      submission.transaction do
        submission.update!(preferences: submission.preferences.to_h.merge(HOLD_KEY => info))
        record_event!(submission, 'stevensed_hold_placed', info.slice('user_name', 'note'))
      end

      submission
    end

    def release_hold!(submission, user:)
      submission.transaction do
        submission.update!(preferences: submission.preferences.to_h.except(HOLD_KEY))
        record_event!(submission, 'stevensed_hold_released',
                      'user_name' => user&.full_name.presence || user&.email)
      end

      submission
    end

    def record_event!(submission, event_type, data)
      signer = submission.submitters.min_by(&:id)

      SubmissionEvent.create!(submitter: signer, event_type:, data: data.compact) if signer
    end

    # -- Sweep -----------------------------------------------------------------------------------------------------

    # Finds FRM-105 records (standalone, or inside a combined envelope) whose period has ended. With apply: true,
    # deletes the health and emergency information of each one that is not on hold. Returns a summary without
    # personal data: submission IDs only. With apply: false (the default) it only reports.
    def sweep(apply: false, today: Time.zone.today)
      result = { 'rule' => RULE_FRM105, 'today' => today.iso8601, 'apply' => apply,
                 'deleted' => [], 'due' => [], 'held' => [], 'errors' => [] }

      candidates.find_each { |submission| classify(submission, today, apply, result) }

      result.merge('counts' => result.slice('deleted', 'due', 'held', 'errors').transform_values(&:size))
    end

    def candidates
      Submission.where.not(template_id: nil).joins(:template)
                .where("templates.external_id ILIKE 'FRM-105%' OR submissions.template_fields ~ ?", '"name": ?"105 ')
                .preload(:account, :template, submitters: { documents_attachments: :blob })
    end

    def classify(submission, today, apply, result)
      return unless applies?(submission) && completed?(submission) && !deleted?(submission)

      period_end = frm105_period_end(submission)

      return if period_end.nil? || period_end >= today

      entry = { 'submission_id' => submission.id, 'period_ended_on' => period_end.iso8601 }

      if held?(submission)
        result['held'] << entry
      elsif apply
        delete_health_information!(submission, period_end:)
        result['deleted'] << entry
      else
        result['due'] << entry
      end
    rescue StandardError => e
      Rails.logger.error("Retention: submission #{submission.id}: #{e.class}: #{e.message}")
      result['errors'] << { 'submission_id' => submission.id, 'error' => e.class.name }
    end

    # -- Deletion --------------------------------------------------------------------------------------------------

    def hex_sha256(attachment)
      stored = attachment.metadata.to_h['sha256']

      return Base64.urlsafe_decode64(stored).unpack1('H*') if stored.present?

      Digest::SHA256.hexdigest(attachment.download)
    end

    def document_fingerprints(submission)
      submission.submitters.select(&:completed_at?).sort_by(&:completed_at)
                .flat_map { |s| s.documents.reload.map { |a| hex_sha256(a) } }.uniq
    end

    # Deletes the FRM-105 health and emergency entries, regenerates each signer's signed documents and the audit log
    # without them, and keeps a deletion record. Safe to run again after a failure: the fingerprints taken before the
    # first attempt are kept on the record until the deletion completes.
    def delete_health_information!(submission, period_end:)
      raise ArgumentError, 'record is on a litigation hold' if held?(submission)

      fields = health_fields(submission)
      uuids = fields.pluck('uuid')
      started = submission.preferences.to_h.dig(DELETED_KEY, 'started').presence ||
                { 'original_pdf_sha256' => document_fingerprints(submission),
                  'original_audit_sha256' => (hex_sha256(submission.audit_trail) if submission.audit_trail.attached?) }

      submission.transaction do
        submission.update!(preferences: submission.preferences.to_h.merge(DELETED_KEY => { 'started' => started }))
        submission.submitters.each { |submitter| clear_values!(submitter, uuids) }
      end

      regenerate!(submission)

      key, version = Records.form_key_and_version(submission)
      key ||= submission.template&.external_id.to_s.split('@').first

      submission.transaction do
        StevensedRetentionDisposal.create!(
          account: submission.account, submission_id: submission.id, template_id: submission.template_id,
          document_id: Digest::MD5.hexdigest(submission.slug).upcase, form_key: key.presence || FRM105,
          form_version: version&.to_s, rule: RULE_FRM105, completed_on: completed_on(submission),
          period_ended_on: period_end, action: 'health_information_deleted', fields_deleted: uuids.size,
          original_pdf_sha256: started['original_pdf_sha256'], original_audit_sha256: started['original_audit_sha256'],
          pdf_sha256: document_fingerprints(submission), disposed_at: Time.current
        )

        submission.update!(preferences: submission.preferences.to_h.merge(
          DELETED_KEY => { 'deleted_at' => Time.current.iso8601, 'fields' => uuids.size }
        ))
      end

      submission
    end

    def clear_values!(submitter, uuids)
      removed = submitter.values.to_h.slice(*uuids)

      return if removed.empty?

      attachment_uuids = removed.values.flatten.grep(String)
      submitter.attachments.select { |a| a.uuid.in?(attachment_uuids) }.each(&:purge)

      submitter.update_columns(values: submitter.values.to_h.except(*uuids), updated_at: Time.current)
    end

    def regenerate!(submission)
      started = submission.preferences.to_h.dig(DELETED_KEY, 'started')

      submission.submitters.select(&:completed_at?).sort_by(&:completed_at).each do |submitter|
        submitter.documents.each(&:purge)
        submitter.preview_documents.each(&:purge)
        LockEvent.where(key: ['result_attachments', submitter.id].join(':')).delete_all
        Submissions::GenerateResultAttachments.call(submitter.reload)
      end

      %i[combined_document merged_document preview_merged_document].each do |name|
        submission.public_send(name).purge if submission.public_send(name).attached?
      end
      submission.preview_documents.each(&:purge)

      already = submission.submission_events.exists?(event_type: 'stevensed_health_deleted')
      already || record_event!(submission, 'stevensed_health_deleted',
                    'fields' => health_fields(submission).size,
                    'original_sha256' => started.to_h['original_pdf_sha256'].to_a.first(4))

      submission.audit_trail.purge if submission.audit_trail.attached?
      LockEvent.where(key: ['audit_trail', submission.id].join(':')).delete_all
      Submissions::GenerateAuditTrail.call(submission.reload)
    end
  end
end
