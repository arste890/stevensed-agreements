# frozen_string_literal: true

module Stevensed
  # Signed records keep the same student, scope, and version checks regardless
  # of origin. If either record came from the SIS, also verify everyone who signed.
  module Records
    ARCHIVE_KEY = 'stevensed_archive'
    ARCHIVE_REASONS = %w[entered_in_error duplicate withdrawn replaced_by_paper other].freeze

    # What one signed form is for, beyond its student: a form for another term, invoice, or year replaces nothing.
    # Policy Library's forms/signing.json has each form's scope. A form that is not here stands until a newer one.
    SCOPES = { 'FRM-105' => %i[year], 'FRM-106' => %i[year], 'FRM-107' => %i[year],
               'FRM-301' => %i[year], 'FRM-302' => %i[year],
               'FRM-201' => %i[term course], 'FRM-202' => %i[term invoice], 'FRM-303' => %i[term course] }.freeze
    SCOPE_FIELDS = { term: /\A1\.\s*(?:Academic Term\z|First Term to which)/i, invoice: /\A1\.\s*Term invoice number/i,
                     year: /\A(?:1\.\s*)?Academic year\b/i, course: /\A1\.\s*(?:Performance )?Course\z/i }.freeze
    # Each of these is a notice or request of its own (one debt, release, withdrawal, dispute, or leave), so a later one
    # never replaces it. Staff can still archive one with a reason.
    SEPARATE_FORMS = %w[FRM-109 FRM-401 FRM-402 FRM-403 FRM-404].freeze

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

    # The completed signers who identify the person or family. The StevensED role and staff users (countersigners,
    # shared office mailboxes; not a family's own account) are left out, so a staff signature never links unrelated
    # families' records.
    def family_signers(submission)
      staff = submission.account.users.where.not(role: User::CLIENT_ROLE).pluck(:email).map(&:downcase)

      submission.submitters.select do |s|
        s.completed_at? && s.email.present? && staff.exclude?(s.email.downcase) &&
          !Sis.staff_role?(Consents.role_name(s))
      end
    end

    # Someone on the newer form who may be a signer of the earlier one under another name.
    def renamed?(signer, earlier)
      people = signing_people(earlier).select { |s| signer_name(s).present? && maybe_same_signer?(s, signer) }

      signer_name(signer).present? && people.any? && people.none? { |s| same_signer?(s, signer) }
    end

    # Everyone who signed for themselves, staff who signed as a parent included.
    def signing_people(submission)
      submission.submitters.select { |s| s.completed_at? && !Sis.staff_role?(Consents.role_name(s)) }
    end

    # The people who signed this form and, as far as the records show, did not sign the newer one. Someone on the newer
    # form who is known to be one of them is not taken for another.
    def not_on_newer(submission, newer)
      people = signing_people(submission).reject do |s|
        signing_people(newer).any? { |other| same_signer?(s, other) }
      end
      others = signing_people(newer).reject do |other|
        signing_people(submission).any? { |s| same_signer?(s, other) }
      end

      people.reject { |s| others.any? { |other| maybe_same_signer?(s, other) } }
    end

    # Two people can share an email address, so the name must match too.
    def same_signer?(first, second)
      names = [first, second].map { |s| signer_name(s) }

      maybe_same_signer?(first, second) && names.all?(&:present?) && names.uniq.one?
    end

    # The same address, and nothing on record that says these are two people. A person whose name changed keeps the
    # SIS's person ID, or at least a first name; without either, staff can still archive the form with a reason.
    def maybe_same_signer?(first, second)
      return false unless first.email.present? && first.email.downcase == second.email.to_s.downcase

      ids = [first, second].filter_map { |s| s.metadata.to_h[Sis::PERSON_ID_KEY].presence }
      return ids.uniq.one? if ids.size == 2

      first_names = [first, second].filter_map { |s| signer_name(s).split.first }
      first_names.size < 2 || first_names.uniq.one?
    end

    def signer_name(signer)
      signer.name.to_s.squish.downcase
    end

    # Case (a): called once the newer submission is complete.
    def supersede_earlier!(submission)
      key, version = form_key_and_version(submission)

      return [] unless key && submission.completed_at? && !separate_form?(key)

      emails = signer_emails(submission)
      from_sis = Sis.sis_submission?(submission)

      signed_versions(submission, key).filter_map do |earlier|
        earlier_key, earlier_version = form_key_and_version(earlier)

        next unless earlier_key == key && earlier_version < version

        signer = if from_sis || Sis.sis_submission?(earlier)
                   sis_replacement_signer(earlier, submission, key)
                 else
                   earlier.submitters.find { |s| s.completed_at? && emails.include?(s.email&.downcase) }
                 end

        next unless signer && same_students?(key, earlier, submission) && same_scope?(earlier, submission)

        archive!(earlier, signer:, event_type: 'stevensed_superseded', info: superseded_info(submission))
      end
    end

    def sis_replacement_signer(earlier, submission, key)
      return unless same_student?(earlier, submission, key)

      people = signing_people(submission)
      return unless signing_people(earlier).all? { |s| people.any? { |newer| same_signer?(s, newer) } }

      signers = family_signers(submission)
      family_signers(earlier).find { |s| signers.any? { |newer| same_signer?(s, newer) } }
    end

    # A form about no student, and the signer's own consent, are for the signer alone.
    def same_student_needed?(submission)
      key, = form_key_and_version(submission)

      Consents.audience_for(key, '') == 'family' && !key.start_with?('FRM-102')
    end

    # When either family form does not say which student it is for, staff decide (supersede_by_staff!). A form about no
    # student, such as an employment form, has none to compare.
    def same_student?(first, second, key)
      return true unless Consents.audience_for(key, '') == 'family'
      return true if key.start_with?('FRM-102') # the signer's own consent, whichever student it was signed for

      ids = [first, second].filter_map { |s| SisEvents.meta(s, Sis::STUDENT_ID_KEY) }

      return ids.uniq.one? if ids.size == 2

      signers = [first, second].map { |s| adult_student_signer(s, key) }

      signers.all? && signers.uniq.one?
    end

    def separate_form?(key)
      SEPARATE_FORMS.include?(key[/\AFRM-\d{3}/])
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
              when 'FRM-202' then /\A1\. Student\z/i
              else IdentityEvents::STUDENT_NAME_FIELD
              end
      [IdentityEvents.value_for(record, field).to_s.squish.downcase].compact_blank
    end

    # Known to be for another term, invoice, or year. A changed course is for staff to judge.
    def other_scope?(first, second)
      scope(first).except(:course).any? do |name, value|
        other = scope(second)[name]

        value && other && scope_id(name, value) != scope_id(name, other)
      end
    end

    # The signer of an adult student's form who signed it as the student, by address and name. A payer's form does not
    # say whether the payer is the student.
    def adult_student_signer(submission, key)
      return unless Consents.variant_for(key) == 'adult'

      student = submission.submitters.find { |s| s.completed_at? && Consents.role_name(s).match?(/\Astudent\z/i) }
      signer = [student&.email, student&.name].map { |v| v.to_s.squish.downcase }

      signer if signer.all?(&:present?)
    end

    # The completed newer versions of this form that the same person signed, or may have signed under another name,
    # newest first, for staff to choose from. A record known to be for another student, term, invoice, or year is left
    # out.
    def newer_versions(submission)
      key, version = form_key_and_version(submission)

      return [] unless key && submission.completed_at? && !submission.archived_at? && !separate_form?(key)

      student = SisEvents.meta(submission, Sis::STUDENT_ID_KEY)
      from_sis = Sis.sis_submission?(submission)

      signed_versions(submission, key).select do |newer|
        next unless from_sis || Sis.sis_submission?(newer)

        newer_key, newer_version = form_key_and_version(newer)

        newer_key == key && newer_version > version && matching_signers(submission, newer) &&
          !other_scope?(submission, newer) && [nil, student].include?(student && SisEvents.meta(newer, Sis::STUDENT_ID_KEY))
      end.sort_by(&:completed_at).reverse
    end

    # [this form's signer, the newer form's signer]: the pair with the same name if there is one.
    def matching_signers(submission, newer)
      pairs = family_signers(submission).product(family_signers(newer))

      pairs.find { |pair| same_signer?(*pair) } || pairs.find { |pair| maybe_same_signer?(*pair) }
    end

    # Case (c): staff record that a chosen newer version replaced this one. The family keeps both, and neither the SIS
    # nor the sign-in site hears of a withdrawal, as in case (a).
    def supersede_by_staff!(submission, newer:, user:)
      archive!(submission, signer: submission.submitters.min_by(&:id), event_type: 'stevensed_superseded',
                           info: superseded_info(newer).merge('user_id' => user.id,
                                                              'user_name' => user.full_name.presence || user.email))
    end

    def superseded_info(newer)
      { 'kind' => 'superseded', 'superseded_by_submission_id' => newer.id,
        'superseded_by_version' => form_key_and_version(newer).last.to_s }
    end

    def signed_versions(submission, key)
      Submission.where(account_id: submission.account_id, archived_at: nil)
                .where.not(id: submission.id).where.not(completed_at: nil)
                .joins(:template).where('templates.external_id LIKE ?', "#{key}\\_v%")
                .preload(:template, :submitters)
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

      SisLifecycle.update!(submission) do |sis|
        next if sis && !submission.archived_at?

        submission.archived_at = nil
        submission.preferences = submission.preferences.to_h.except(ARCHIVE_KEY) unless sis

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
        if Sis.sis_submission?(submission)
          submission.lock!
          next if submission.archived_at?
        end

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
        if data['user_name']
          return I18n.t('submission_event_names.stevensed_superseded_by_staff_html',
                        envelope: data['superseded_by_submission_id'], version: data['superseded_by_version'],
                        user: ERB::Util.html_escape(data['user_name']))
        end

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
