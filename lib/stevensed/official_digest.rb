# frozen_string_literal: true

module Stevensed
  # StevensED: one email a day to STEVENSED_SIS_OFFICIAL_EMAIL listing SIS forms that wait for a StevensED official.
  # It covers submissions created through
  # POST /stevensed/sis/requests whose family signers have all signed and whose StevensED slot is still open:
  #   verification  FRM-108 (section 11) and FRM-301-U13 (section 8): a person verifies the parent (COPPA);
  #   countersign   FRM-103, FRM-104, FRM-201, FRM-202: the automatic countersignature was skipped
  #                 (STEVENSED_COUNTERSIGN_NAME unset, or a required StevensED field empty);
  #   other         any other SIS form.
  # The email gives, for each submission, the form, the student's SIS ID, how long it has
  # waited, and a link to it in Agreements. It never carries a name, an email address, a date of birth, or a field
  # value.
  #
  # Nothing is sent when nothing waits, when STEVENSED_SIS_OFFICIAL_EMAIL is unset, or when STEVENSED_SIS_SIGNING_ENABLED
  # is not "true" (Agreements' switch, matching the SIS's agreements-signing switch; off unless set). At most one
  # email is sent per day in Denver, however often it runs: the day is recorded in stevensed_official_digests, in the
  # same transaction as the delivery. Run daily by tools/official-digest (a systemd timer, like the retention sweep).
  module OfficialDigest
    ENABLED_ENV = 'STEVENSED_SIS_SIGNING_ENABLED'
    ADDRESS_ENV = 'STEVENSED_SIS_OFFICIAL_EMAIL'
    KINDS = %w[verification countersign other].freeze
    VERIFICATION_FORMS = %w[FRM-108 FRM-301-U13].freeze
    # A countersignature runs within moments of the last family signature; this keeps one in progress off the list.
    COUNTERSIGN_GRACE = 15.minutes

    Item = Struct.new(:kind, :submission_id, :form_key, :title, :student_id, :waiting_since, :url, keyword_init: true)

    module_function

    def enabled?
      ENV.fetch(ENABLED_ENV, '') == 'true'
    end

    def address
      ENV.fetch(ADDRESS_ENV, '').strip.presence
    end

    def call(now: Time.current)
      return { 'sent' => false, 'reason' => 'switched off' } unless enabled?
      return { 'sent' => false, 'reason' => "#{ADDRESS_ENV} is not set" } unless address

      items = waiting(now:)
      day = now.in_time_zone(Stevensed::TIME_ZONE).to_date

      return { 'sent' => false, 'reason' => 'nothing waits' } if items.empty?
      return { 'sent' => false, 'reason' => 'already sent today' } if StevensedOfficialDigest.exists?(sent_on: day)

      deliver(items, day, now)
    rescue ActiveRecord::RecordNotUnique
      { 'sent' => false, 'reason' => 'already sent today' }
    end

    def deliver(items, day, now)
      counts = counts(items)

      StevensedOfficialDigest.transaction do
        StevensedOfficialDigest.create!(sent_on: day, sent_at: now, counts:, submission_ids: items.map(&:submission_id))
        Stevensed::OfficialDigestMailer.digest_email(address, items, now:).deliver_now
      end

      { 'sent' => true, 'day' => day.iso8601, 'counts' => counts }
    end

    def counts(items)
      KINDS.index_with { |kind| items.count { |i| i.kind == kind } }
    end

    # SIS submissions, open, whose family signers are all done and whose StevensED slot is open.
    def waiting(now: Time.current)
      sis_submission_ids = Submitter.where('metadata LIKE ?', "%\"#{Sis::SIS_KEY}\":true%").distinct
                                    .pluck(:submission_id)

      Submission.where(id: sis_submission_ids, archived_at: nil, completed_at: nil)
                .preload(:template, :submitters).order(:id)
                .filter_map { |submission| item_for(submission, now) }
    end

    def item_for(submission, now)
      return if submission.expired?

      office = Sis.staff_submitter(submission)
      family = submission.submitters.reject { |s| s.id == office&.id }

      return if office.nil? || office.completed_at? || office.declined_at?
      return if family.empty? || !family.all?(&:completed_at?)

      since = family.filter_map(&:completed_at).max
      kind = kind_for(submission)

      return if kind == 'countersign' && since > now - COUNTERSIGN_GRACE

      Item.new(kind:, submission_id: submission.id, form_key: form_key(submission), title: title(submission),
               waiting_since: since,
               student_id: office.metadata.to_h[Sis::STUDENT_ID_KEY].presence ||
                           family.filter_map { |s| s.metadata.to_h[Sis::STUDENT_ID_KEY].presence }.first,
               url: Rails.application.routes.url_helpers.submission_url(submission, **Docuseal.default_url_options))
    end

    def form_key(submission)
      Sis.form(submission).first
    end

    # "Term Registration Confirmation" from the template's "Term Registration Confirmation (FRM-201-M, Version 6.0)".
    def title(submission)
      submission.template&.name.to_s.sub(/\s*\(FRM-[^)]*\)\z/, '').presence || form_key(submission)
    end

    def kind_for(submission)
      key = form_key(submission).to_s

      if VERIFICATION_FORMS.include?(key) || VERIFICATION_FORMS.include?(key[/\AFRM-\d{3}/]) then 'verification'
      elsif SisCountersign::FORMS.include?(key[/\AFRM-\d{3}/]) then 'countersign'
      else 'other'
      end
    end

    # "3 days", "5 hours", "less than an hour".
    def waited(since, now)
      hours = ((now - since) / 1.hour).floor

      if hours >= 48 then "#{hours / 24} days"
      elsif hours >= 24 then '1 day'
      elsif hours >= 2 then "#{hours} hours"
      elsif hours == 1 then '1 hour'
      else 'less than an hour'
      end
    end
  end
end
