# frozen_string_literal: true

module Stevensed
  # StevensED: lifecycle of signed records. A record stays active even when PolicySync archives its template as a
  # superseded version. It leaves the active list only when (a) the same signer completes a newer version of the same
  # form, which supersedes it automatically, or (b) staff archive it and record a reason. Nothing is deleted; both
  # cases keep the record under Archived and add an event to its event log.
  module Records
    ARCHIVE_KEY = 'stevensed_archive'
    ARCHIVE_REASONS = %w[entered_in_error duplicate withdrawn replaced_by_paper other].freeze

    module_function

    def form_key_and_version(submission)
      match = submission.template&.external_id.to_s.match(PolicySync::FORM_EXTERNAL_ID)

      return unless match

      [match[:key], Gem::Version.new(match[:version])]
    end

    # The human reference staff and families see in emails and on the envelope page, e.g. SA-2026-00036.
    def reference(submission)
      format('SA-%<year>d-%<id>05d', year: submission.created_at.year, id: submission.id)
    end

    # The Document ID people see on the record and in the audit trail, and that identity stores (the MD5 of the
    # submission slug, upper case, as upstream's audit trail computes it). Changing it breaks those links.
    def document_id(submission)
      Digest::MD5.hexdigest(submission.slug).upcase
    end

    def archive_info(submission)
      submission.preferences.to_h[ARCHIVE_KEY].presence
    end

    # Signer emails that identify the person or family who signed: the StevensED role and account users (staff
    # countersigners, shared office mailboxes) are left out, so a staff signature never links unrelated families' records.
    def signer_emails(submission)
      staff = submission.account.users.pluck(:email).map(&:downcase)

      submission.submitters.select { |s| s.completed_at? && !Sis.staff_role?(Consents.role_name(s)) }
                .filter_map { |s| s.email&.downcase }.uniq - staff
    end

    # Case (a): called once the newer submission is complete.
    def supersede_earlier!(submission)
      key, version = form_key_and_version(submission)

      return [] unless key && submission.completed_at?

      emails = signer_emails(submission)

      return [] if emails.empty?

      candidates = Submission.where(account_id: submission.account_id, archived_at: nil)
                             .where.not(id: submission.id).where.not(completed_at: nil)
                             .joins(:template).where('templates.external_id LIKE ?', "#{key}\\_v%")
                             .preload(:template, :submitters)

      candidates.filter_map do |earlier|
        earlier_key, earlier_version = form_key_and_version(earlier)

        next unless earlier_key == key && earlier_version < version
        next unless same_student?(earlier, submission, key) # one parent signs the same form for each child

        signer = earlier.submitters.find { |s| s.completed_at? && emails.include?(s.email&.downcase) }

        next unless signer

        archive!(earlier, signer:, event_type: 'stevensed_superseded',
                          info: { 'kind' => 'superseded', 'superseded_by_submission_id' => submission.id,
                                  'superseded_by_version' => version.to_s })
      end
    end

    # When either family form does not say which student it is for, staff decide (archive_by_staff!). A form about no
    # student, such as an employment form, has none to compare.
    def same_student?(first, second, key)
      return true unless Consents.audience_for(key, '') == 'family'

      ids = [first, second].map { |s| SisEvents.meta(s, Sis::STUDENT_ID_KEY) }

      ids.all?(&:present?) && ids.uniq.one?
    end

    # Case (b): staff archive with a recorded reason.
    def archive_by_staff!(submission, user:, reason:, note: nil)
      reason = ARCHIVE_REASONS.include?(reason.to_s) ? reason.to_s : 'other'

      archive!(submission, signer: submission.submitters.min_by(&:id), event_type: 'stevensed_archived',
                           info: { 'kind' => 'staff', 'reason' => reason, 'note' => note.to_s.strip.presence,
                                   'user_id' => user&.id, 'user_name' => user&.full_name.presence || user&.email })
    end

    def unarchive!(submission, user:)
      signer = submission.submitters.min_by(&:id)

      submission.transaction do
        submission.update!(archived_at: nil, preferences: submission.preferences.to_h.except(ARCHIVE_KEY))

        if signer
          SubmissionEvent.create!(submitter: signer, event_type: 'stevensed_unarchived',
                                  data: { 'user_name' => user&.full_name.presence || user&.email })
        end
      end

      submission
    end

    def archive!(submission, signer:, event_type:, info:)
      info = info.merge('archived_at' => Time.current.iso8601).compact

      submission.transaction do
        submission.update!(archived_at: Time.current,
                           preferences: submission.preferences.to_h.merge(ARCHIVE_KEY => info))

        SubmissionEvent.create!(submitter: signer, event_type:, data: info) if signer
        SisEvents.store_archived(submission)
      end

      submission
    end

    # The reason, then the note, as the event log words them.
    def archive_reason_text(info)
      return if info['reason'].blank?

      [I18n.t("stevensed.records.reasons.#{info['reason']}", default: info['reason'].to_s), info['note']]
        .compact_blank.join(': ')
    end

    # Text for the event log and audit log. Returns nil for other events.
    def event_text(event, submitter_name)
      data = event.data.to_h

      case event.event_type
      when 'stevensed_superseded'
        I18n.t('submission_event_names.stevensed_superseded_by_html',
               envelope: data['superseded_by_submission_id'], version: data['superseded_by_version'], submitter_name:)
      when 'stevensed_archived'
        I18n.t('submission_event_names.stevensed_archived_by_html',
               user: data['user_name'].presence || I18n.t('stevensed.records.staff'), reason: archive_reason_text(data))
      when 'stevensed_unarchived'
        I18n.t('submission_event_names.stevensed_unarchived_by_html',
               user: data['user_name'].presence || I18n.t('stevensed.records.staff'))
      when 'stevensed_hold_placed'
        I18n.t('submission_event_names.stevensed_hold_placed_by_html',
               user: data['user_name'].presence || I18n.t('stevensed.records.staff'),
               note: data['note'].presence || I18n.t('stevensed.retention.no_note'))
      when 'stevensed_hold_released'
        I18n.t('submission_event_names.stevensed_hold_released_by_html',
               user: data['user_name'].presence || I18n.t('stevensed.records.staff'))
      when 'stevensed_unsigned_copy_downloaded'
        files = Array(data['files']).map { |f| "#{ERB::Util.html_escape(f['name'])} (SHA-256 #{f['sha256']})" }

        I18n.t('submission_event_names.stevensed_unsigned_copy_downloaded_html',
               submitter_name:, files: files.join('; '))
      when 'stevensed_countersigned_automatically' then SisCountersign.event_text(data, submitter_name)
      when 'stevensed_signed_as_official'
        I18n.t('submission_event_names.stevensed_signed_as_official_html',
               name: ERB::Util.html_escape(data['official_name'].presence || submitter_name),
               role: ERB::Util.html_escape([data['official_role'].presence || I18n.t('stevensed.records.staff'),
                                            ("acr #{data['official_acr']}" if data['official_acr'].present?)]
                                           .compact.join(', ')),
               basis: Stevensed::Consents::OFFICIAL_BASIS)
      end
    end
  end
end
