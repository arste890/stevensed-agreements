# frozen_string_literal: true

module Stevensed
  # StevensED: lifecycle of signed records. A record stays active even when PolicySync archives its template as a
  # superseded version. It leaves the active list only when (a) the same signer completes a newer version of the same
  # form, which supersedes it automatically, or (b) staff archive it and record a reason. Nothing is deleted; both
  # cases keep the record under Archived and add an event to its event log.
  module Records
    ARCHIVE_KEY = 'stevensed_archive'
    ARCHIVE_REASONS = %w[entered_in_error duplicate withdrawn replaced_by_paper other].freeze

    # What one signed form is for, beyond its student: a form for another term, invoice, or year replaces nothing.
    # Policy Library's forms/signing.json has each form's scope. A form that is not here stands until a newer one.
    SCOPES = { 'FRM-105' => %i[year], 'FRM-106' => %i[year], 'FRM-107' => %i[year],
               'FRM-301' => %i[year], 'FRM-302' => %i[year],
               'FRM-201' => %i[term course], 'FRM-202' => %i[term invoice], 'FRM-303' => %i[term course],
               'FRM-402' => %i[term], 'FRM-404' => %i[first_term last_term] }.freeze
    SCOPE_FIELDS = { first_term: /\A2\. First term of leave\z/i, last_term: /\A2\. Last term of leave\z/i,
                     term: /\A1\.\s*(?:Academic Term\z|First Term to which)|\A2\.\s*Term \(/i,
                     invoice: /\A1\.\s*Term invoice number/i,
                     year: /\A(?:1\.\s*)?Academic year\b/i, course: /\A1\.\s*(?:Performance )?Course\z/i }.freeze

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

    # Signer emails that identify the person or family who signed: account users (staff countersigners, shared office
    # mailboxes that belong to users) are left out, so a staff signature never links unrelated families' records.
    def signer_emails(submission)
      staff = submission.account.users.pluck(:email).map(&:downcase)

      submission.submitters.where.not(completed_at: nil).filter_map { |s| s.email&.downcase }.uniq - staff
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

        signer = earlier.submitters.find { |s| s.completed_at? && emails.include?(s.email&.downcase) }

        next unless signer && same_students?(key, earlier, submission) && same_scope?(earlier, submission)

        archive!(earlier, signer:, event_type: 'stevensed_superseded',
                          info: { 'kind' => 'superseded', 'superseded_by_submission_id' => submission.id,
                                  'superseded_by_version' => version.to_s })
      end
    end

    def scope(submission)
      key, = form_key_and_version(submission)

      SCOPES.fetch(key.to_s[/\AFRM-\d{3}/], []).index_with do |name|
        next signed_year(submission) if key.start_with?('FRM-105')

        IdentityEvents.value_for(submission, SCOPE_FIELDS[name]).to_s.squish.presence
      end
    end

    # FRM-105 has no field for its academic year (July 1 to June 30), so the year comes from the date it was signed, as
    # in the SIS. One signed in June may be for the year about to start, so it does not say.
    def signed_year(submission)
      date = Retention.completed_on(submission)

      return if date.nil? || date.month == 6

      first = date.month > 6 ? date.year : date.year - 1

      format('%<first>d-%<last>02d', first:, last: (first + 1) % 100)
    end

    # Older FRM-202 versions write the invoice's date after its number, and a year can be 2026-27 or 2026-2027.
    def scope_id(name, value)
      case name
      when :invoice then value.to_s.upcase[/[A-Z]+(?:-[A-Z0-9]+)+/] || value.to_s.downcase
      when :year then value.to_s[/\d{4}/] || value.to_s.downcase
      else value.to_s.downcase
      end
    end

    # When either form does not say, staff decide.
    def same_scope?(first, second)
      current = scope(second)
      scope(first).all? do |name, value|
        other = current[name]

        value && other && scope_id(name, value) == scope_id(name, other)
      end
    end

    # Policy Library field maps. FRM-102 covers the signer, even when it lists several
    # students. Staff and general forms keep their existing signer-only rule too.
    def same_students?(key, earlier, newer)
      form = IdentityEvents.form_base(key)

      return true if form == 'FRM-102' || !IdentityEvents::FAMILY_FORM.match?(form)

      old_ids, new_ids = [earlier, newer].map do |record|
        record.submitters.filter_map { |s| s.metadata.to_h[IdentityEvents::STUDENT_ID_KEY].presence }.uniq
      end

      return false if old_ids.size > 1 || new_ids.size > 1

      if old_ids.any? && new_ids.any?
        return false if old_ids != new_ids
        return true if form != 'FRM-104'
      end

      names = student_names(earlier, form)

      return false if names.empty? || names != student_names(newer, form)

      births = [earlier, newer].filter_map do |record|
        IdentityEvents.value_for(record, IdentityEvents::DOB_FIELD).presence
      end

      births.uniq.size <= 1
    end

    def student_names(record, form)
      if form == 'FRM-104'
        first = IdentityEvents.value_for(record, /\A1\. Student 1 legal name\z/i)
        second = IdentityEvents.value_for(record, /\A1\. Student 2 legal name \(if any\)\z/i)

        return [] unless first.is_a?(String) && first.present? && (second.nil? || second.is_a?(String))

        return [first, second].compact_blank.map { |name| name.squish.downcase }.uniq.sort
      end

      field = case form
              when 'FRM-105' then /\A1\. Legal name\z/i
              when 'FRM-107' then /\AStudent name\z/i
              when 'FRM-109' then /\AStudent\(s\)\z/i
              when 'FRM-202' then /\A1\. Student\z/i
              else IdentityEvents::STUDENT_NAME_FIELD
              end
      [IdentityEvents.value_for(record, field).to_s.squish.downcase].compact_blank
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
      end

      submission
    end

    # A type that a later version recorded and this one does not know.
    def unknown_event_text(event)
      type = event.read_attribute_before_type_cast('event_type').to_s.delete_prefix('stevensed_')

      "<b>Other event:</b> #{ERB::Util.html_escape(type.humanize(capitalize: false))}"
    end

    # Text for the event log and audit log. Returns nil for other events.
    def event_text(event, submitter_name)
      data = event.data.to_h

      case event.event_type
      when nil then unknown_event_text(event)
      when 'stevensed_superseded'
        I18n.t('submission_event_names.stevensed_superseded_by_html',
               envelope: data['superseded_by_submission_id'], version: data['superseded_by_version'], submitter_name:)
      when 'stevensed_archived'
        I18n.t('submission_event_names.stevensed_archived_by_html',
               user: data['user_name'].presence || I18n.t('stevensed.records.staff'),
               reason: [I18n.t("stevensed.records.reasons.#{data['reason']}", default: data['reason'].to_s),
                        data['note']].compact_blank.join(': '))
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
