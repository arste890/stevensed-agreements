# frozen_string_literal: true

module Stevensed
  # StevensED: events for auth.stevensed.org (the StevensED identity provider).
  #
  # When an envelope is completed, declined, or archived by staff with a reason, Agreements sends a signed event to
  # POST /api/v1/agreements/events on auth.stevensed.org. The event carries references only (envelope number, form key
  # and version, Document ID, the signed PDFs' SHA-256, times), the student and household IDs that identity attached
  # when it sent the envelope, and the facts agreed for that form (FRM-108 section 11 and the parent's choice; the
  # student's date of birth, owner, 27 November 2026). No PDF, signature image or other form contents leave Agreements.
  #
  # Signing: HMAC-SHA256 over "<timestamp>.<body>" with the shared secret STEVENSED_IDENTITY_EVENTS_SECRET, sent as
  # X-StevensED-Signature: v1=<hex>, with X-StevensED-Timestamp and X-StevensED-Event-Id. Identity rejects a timestamp
  # more than five minutes away and ignores an event ID it has already applied. Delivery is retried with back-off by
  # Sidekiq (StevensedIdentityEventJob); identity's daily reconcile reads GET /stevensed/identity/events for any
  # completion it has not seen.
  #
  # Requests from identity to Agreements (the reconcile and "Send for signature") are signed the same way over
  # "<timestamp>.<METHOD>.<path and query>.<body>" and verified by .verify_request.
  module IdentityEvents
    URL_ENV = 'STEVENSED_IDENTITY_EVENTS_URL'
    SECRET_ENV = 'STEVENSED_IDENTITY_EVENTS_SECRET'
    SIGNATURE_HEADER = 'X-StevensED-Signature'
    TIMESTAMP_HEADER = 'X-StevensED-Timestamp'
    EVENT_ID_HEADER = 'X-StevensED-Event-Id'
    TOLERANCE = 300
    SCHEMA_VERSION = 1

    # Submitter metadata keys set when identity sends an envelope (StevensedIdentityController#create_envelope).
    STUDENT_ID_KEY = 'stevensed_student_id'
    HOUSEHOLD_ID_KEY = 'stevensed_household_id'
    REQUEST_ID_KEY = 'stevensed_request_id'
    SENT_BY_KEY = 'stevensed_sent_by'

    # Forms whose events identity acts on in phase 1. Other managed forms are not sent.
    CONSENT_FORM = 'FRM-108'
    BIRTH_YEAR_FORMS = %w[FRM-101 FRM-103 FRM-105].freeze
    MEDIA_FORM = 'FRM-301'
    # Family forms (FRM-101 to FRM-499): identity keeps a reference to each for "Forms on file" in the StevensED app.
    # Faculty and staff forms (FRM-5xx) and general forms (FRM-6xx) stay in Agreements only.
    FAMILY_FORM = /\AFRM-[1-4]\d{2}\z/
    FAMILY_EXTERNAL_IDS = '^FRM-[1-4][0-9]{2}(-[A-Z0-9]+)?_v'

    # FRM-301 media choices (sections 1 and 2; 3.2 and later). The under-13 version adds section 8, completed by
    # StevensED after verifying the parent, like FRM-108 section 11.
    FRM301_CHOICES = {
      'a' => /\A2\.\s*\(a\)/, 'b' => /\A2\.\s*\(b\)/, 'c' => /\A2\.\s*\(c\)/, 'd' => /\A2\.\s*\(d\)/,
      'e' => /\A2\.\s*\(e\)/, 'f' => /\A2\.\s*\(f\)/, 'g' => /\A2\.\s*\(g\)/
    }.freeze
    # Name with images: three checkboxes through 3.x; from 4.0 (effective January 1, 2027) one radio, "2. Name with
    # images", which stores the chosen option's label, and a "2. All uses" box that grants (a) to (g) at once.
    FRM301_NAMES = { 'none' => /\A2\.\s*No name\z/i, 'first' => /\A2\.\s*First name only\z/i,
                     'full' => /\A2\.\s*Full name\z/i }.freeze
    FRM301_NAME_CHOICE = /\A2\.\s*Name with images\z/i
    FRM301_NAME_OPTIONS = { 'no name' => 'none', 'first name only' => 'first',
                            'first name and last initial' => 'first_initial', 'full name' => 'full' }.freeze
    FRM301_ALL_USES = /\A2\.\s*All uses\b/i
    FRM301_FIELDS = {
      student_name: /\A1\.\s*Student name\z/i, academic_year: /\A1\.\s*Academic year\z/i,
      student_dob: /\A1\.\s*Student date of birth\z/i,
      verified_on: /\A8\.\s*Parent consent verified by StevensED staff on/i, staff: /\A8\.\s*StevensED staff member\z/i,
      form_version: /\A8\.\s*Form version\z/i,
      # "StevensED use only" through 3.x; "Verification method" from 4.0.
      method: /\A8\.\s*(?:StevensED use only|Verification method)\z/i
    }.freeze

    # FRM-108 field names (v4.6 and later). Inside a combined envelope (First-Time Enrollment, Student Under 13) the
    # Policy Library prefixes each FRM-108 field with "108 ", e.g. "108 9. Your choice"; the prefix is optional here.
    FRM108_PREFIX = '(?:108\\s+)?'
    FRM108_FIELDS = {
      student_name: /\A#{FRM108_PREFIX}1\.\s*Student legal name\z/i,
      student_dob: /\A#{FRM108_PREFIX}1\.\s*Student date of birth\z/i,
      parent_name: %r{\A#{FRM108_PREFIX}1\.\s*Parent/guardian full name\z}i,
      parent_email: %r{\A#{FRM108_PREFIX}1\.\s*Parent/guardian email on file\z}i,
      choice: /\A#{FRM108_PREFIX}9\.\s*Your choice\z/i,
      child_copies: /\A#{FRM108_PREFIX}9\.\s*Copies of SIS email to my child\b/i,
      verified_on: /\A#{FRM108_PREFIX}11\.\s*Parent consent verified by StevensED staff on/i,
      staff: /\A#{FRM108_PREFIX}11\.\s*StevensED staff member\z/i,
      form_version: /\A#{FRM108_PREFIX}11\.\s*Form version\z/i,
      method: /\A#{FRM108_PREFIX}11\.\s*StevensED use only\z/i
    }.freeze
    # A combined envelope holding FRM-108 (its fields carry the "108 " prefix). Its template is a Policy Library
    # packet (external ID "<family>@<digest>"), so Records.form_key_and_version does not name a form; for identity it
    # is an FRM-108 envelope. Its other forms (FRM-103, FRM-105) are not sent.
    ENVELOPE_FRM108_FIELD = /\A108\s/
    # Any form's fields inside a packet: "103 1. Student legal name", "106-U13 2. ...".
    ENVELOPE_FORM_FIELD = /\A(?<number>\d{3})(?:-[A-Z0-9]+)?\s/
    # A packet without FRM-108 is reported as the first of these it holds (First-Time Enrollment: FRM-103; Annual
    # Renewal: FRM-105), with its date of birth. An Under 13 packet stays FRM-108: nothing about a child under 13 is
    # recorded before StevensED completes section 11 (phase 1 rule, confirmed December 2, 2026).
    ENVELOPE_BIRTH_FORMS = %w[FRM-103 FRM-105].freeze
    ENVELOPE_DOB_FIELDS = { 'FRM-103' => /\A103\s+1\.\s*Student date of birth\z/i,
                            'FRM-105' => /\A105\s+1\.\s*Date of birth\z/i }.freeze
    ENVELOPE_NAME_FIELDS = [/\A103\s+1\.\s*Student legal name\z/i, /\A105\s+1\.\s*Legal name\z/i].freeze
    PACKET_EXTERNAL_ID = /\A[A-Za-z0-9-]+@[0-9a-f]{12}\z/
    PACKET_EXTERNAL_IDS = '^[A-Za-z0-9-]+@[0-9a-f]{12}$'
    LEGACY_PACKET_EXTERNAL_IDS = '^first-time-enrollment-(m|a|u13)-[0-9]{4}-[0-9]{2}-[0-9]{2}$'

    # FRM-108 section 11 methods, as printed on the form, to identity's consent method codes (lib/children.js
    # CONSENT_METHODS). FRM-108 4.x has one box for "Video call or in person"; StevensED used it only for meetings in
    # person (owner, 27 November 2026), so it is recorded as in_person. FRM-108 5.0 and later have separate boxes.
    METHODS = {
      'identity check' => 'photo_id_match',
      'payment' => 'payment',
      'video call or in person' => 'in_person',
      'video call' => 'video',
      'in person' => 'in_person',
      'signed form returned' => 'signed_return',
      'government id check' => 'government_id'
    }.freeze

    DOB_FIELD = /\A1\.\s*(?:(?:Applicant|Student)\s+)?date of birth\z/i
    STUDENT_NAME_FIELD = /\A1\.\s*(?:Student|Applicant)(?:'s)?\s+(?:legal\s+|full\s+)?name\z/i

    module_function

    def url
      ENV.fetch(URL_ENV, '').presence
    end

    def secret
      ENV.fetch(SECRET_ENV, '').presence
    end

    def configured?
      url.present? && secret.present?
    end

    def form_base(key)
      key.to_s[/\AFRM-\d{3}/]
    end

    def relevant?(submission)
      key, = form_key_and_version(submission)

      form_base(key).to_s.match?(FAMILY_FORM)
    end

    # The form key and version identity is told about. A managed form's come from its external ID. A Policy Library
    # packet (combined envelope) has a PDF digest for a version, so it is reported as one of its forms: FRM-108 when
    # it holds FRM-108 (form version from section 11), otherwise FRM-103 or FRM-105 with the packet's audience
    # ("-A" for an adult student, else "-M") and no form version.
    def form_key_and_version(submission)
      found = Records.form_key_and_version(submission)

      return found if found
      return unless packet?(submission)

      contained = envelope_forms(submission)

      if contained.include?(CONSENT_FORM)
        return [CONSENT_FORM, frm108_template_version(submission) ||
                              value_for(submission, FRM108_FIELDS[:form_version]).to_s.strip.presence]
      end

      base = ENVELOPE_BIRTH_FORMS.find { |f| contained.include?(f) }

      [audience_key(base, submission), nil] if base
    end

    # The FRM-108 version of the template that was signed: from a form's external ID ("FRM-108_v5.0"), or for a
    # packet from the forms PolicySync recorded in its preferences. Nil for a packet synced before those were recorded
    # and not yet described by a later sync. Section 11's "Form version" is typed by staff, so identity takes this
    # one when it is known (integration map F2: a 4.10 packet with "5.0" typed must not count as 5.0).
    def frm108_template_version(submission)
      key, version = Records.form_key_and_version(submission)

      return version.to_s if form_base(key) == CONSENT_FORM && version
      return unless packet?(submission)

      forms = submission.template.preferences.to_h.dig(PolicySync::PREFERENCE_KEY, 'forms').to_h
      forms.find { |variant, _| form_base(variant) == CONSENT_FORM }&.last.presence
    end

    # Policy Library packets: "<family>@<digest>" since the sync of November 26, 2026, and the earlier uploads
    # ("first-time-enrollment-m-2026-10-01"), whose completed envelopes are still records.
    def packet?(submission)
      id = submission.template&.external_id.to_s
      id.match?(PACKET_EXTERNAL_ID) || id.match?(PolicySync::LEGACY_PACKET_EXTERNAL_ID)
    end

    def frm108_envelope?(submission)
      packet?(submission) && envelope_forms(submission).include?(CONSENT_FORM)
    end

    # The forms a packet holds, from its field prefixes ("106-U13 2. ..." is FRM-106), in field order.
    def envelope_forms(submission)
      forms_in(fields(submission))
    end

    def forms_in(template_fields)
      template_fields.to_a.filter_map { |f| f['name'].to_s[ENVELOPE_FORM_FIELD, :number] }.uniq.map { |n| "FRM-#{n}" }
    end

    def audience_key(base, submission)
      id = submission.template.external_id.to_s
      adult = id.split('@').first.end_with?('-A') || id.start_with?('first-time-enrollment-a-')
      "#{base}#{adult ? '-A' : '-M'}"
    end

    # Templates whose completed envelopes the reconcile lists: managed family forms, and packets holding FRM-108,
    # FRM-103 or FRM-105.
    def managed_external_ids
      forms = Template.where('external_id ~ ?', FAMILY_EXTERNAL_IDS).pluck(:external_id)
      reported = [CONSENT_FORM, *ENVELOPE_BIRTH_FORMS]
      packets = Template.where('external_id ~ ? OR external_id ~ ?', PACKET_EXTERNAL_IDS, LEGACY_PACKET_EXTERNAL_IDS)
                        .select { |t| forms_in(t.fields).intersect?(reported) }

      forms + packets.map(&:external_id)
    end

    # -- Enqueueing ------------------------------------------------------------------------------------------------

    def enqueue_completed(submission)
      enqueue('envelope.completed', submission, event_id: "agr_#{submission.id}_completed")
    end

    def enqueue_declined(submitter)
      submission = submitter.submission

      enqueue('envelope.declined', submission, event_id: "agr_#{submission.id}_declined_#{submitter.id}",
                                               submitter_id: submitter.id)
    end

    def enqueue_archived(submission)
      info = Records.archive_info(submission) || {}

      return unless info['kind'] == 'staff'

      at = Time.zone.parse(info['archived_at'].to_s) || submission.archived_at || Time.current

      enqueue('envelope.archived', submission, event_id: "agr_#{submission.id}_archived_#{at.to_i}")
    end

    def enqueue(type, submission, event_id:, submitter_id: nil)
      return unless configured? && relevant?(submission)

      StevensedIdentityEventJob.perform_async('type' => type, 'submission_id' => submission.id,
                                              'submitter_id' => submitter_id, 'event_id' => event_id)
    rescue StandardError => e
      # Never stop the signing flow over the event channel; the daily reconcile catches completions.
      Rails.logger.error("StevensED identity event not queued: #{e.class}")
    end

    # -- The event -------------------------------------------------------------------------------------------------

    def build(type, submission, event_id:, submitter: nil, at: Time.current)
      key, version = form_key_and_version(submission)
      base = form_base(key)

      {
        'schema' => SCHEMA_VERSION,
        'id' => event_id,
        'type' => type,
        'created_at' => at.utc.iso8601,
        'envelope' => envelope(submission, key, version),
        'links' => links(submission),
        'signers' => signers(submission),
        'facts' => type == 'envelope.completed' ? facts(base, submission) : {},
        'declined' => (decline_details(submitter) if type == 'envelope.declined'),
        'archived' => (archive_details(submission) if type == 'envelope.archived')
      }.compact
    end

    def envelope(submission, key, version)
      {
        'id' => submission.id,
        'form_key' => key,
        'form' => form_base(key),
        'form_version' => version&.to_s,
        'title' => submission.template&.name.to_s.sub(/\s*\(from [^)]*\)\z/, '').presence,
        'contains' => (envelope_forms(submission) if packet?(submission)),
        'template_id' => submission.template_id,
        'document_id' => Digest::MD5.hexdigest(submission.slug).upcase,
        'pdf_sha256' => pdf_hashes(submission),
        'created_at' => submission.created_at&.utc&.iso8601,
        'completed_at' => submission.completed_at&.utc&.iso8601,
        'archived_at' => submission.archived_at&.utc&.iso8601,
        'superseded_by' => Records.archive_info(submission)&.dig('superseded_by_submission_id')
      }.compact
    end

    # The signed documents' hashes (computed by Agreements when it generated them), never the documents.
    def pdf_hashes(submission)
      last = submission.submitters.select(&:completed_at?).max_by(&:completed_at)

      return [] unless last

      last.documents.filter_map { |a| a.metadata.to_h['sha256'].presence }
    end

    def links(submission)
      meta = submission.submitters.map { |s| s.metadata.to_h }

      {
        'student_id' => meta.filter_map { |m| m[STUDENT_ID_KEY].presence }.first,
        'household_id' => meta.filter_map { |m| m[HOUSEHOLD_ID_KEY].presence }.first,
        'sent_by' => meta.filter_map { |m| m[SENT_BY_KEY].presence }.first
      }.compact
    end

    def signers(submission)
      roles = submission.template_submitters.to_a.index_by { |s| s['uuid'] }

      submission.submitters.sort_by(&:id).map do |s|
        {
          'role' => roles.dig(s.uuid, 'name'),
          'email' => s.email&.downcase,
          'staff' => submission.account.users.exists?(email: s.email.to_s.downcase),
          'completed_at' => s.completed_at&.utc&.iso8601,
          'declined_at' => s.declined_at&.utc&.iso8601
        }.compact
      end
    end

    def decline_details(submitter)
      return {} unless submitter

      event = submitter.submission_events.where(event_type: 'decline_form').order(:id).last

      { 'role' => submitter.submission.template_submitters.to_a.find { |s| s['uuid'] == submitter.uuid }&.dig('name'),
        'at' => submitter.declined_at&.utc&.iso8601,
        'reason' => event&.data.to_h['reason'].to_s.strip.presence&.first(500) }.compact
    end

    def archive_details(submission)
      info = Records.archive_info(submission) || {}

      { 'reason' => info['reason'], 'note' => info['note'].to_s.first(500).presence, 'by' => info['user_name'],
        'at' => info['archived_at'] }.compact
    end

    # -- Facts by form ---------------------------------------------------------------------------------------------

    def facts(base, submission)
      case base
      when CONSENT_FORM then frm108_facts(submission)
      when *BIRTH_YEAR_FORMS then birth_year_facts(submission)
      when MEDIA_FORM then frm301_facts(submission)
      else {}
      end
    end

    def frm108_facts(submission)
      v = FRM108_FIELDS.transform_values { |re| value_for(submission, re) }
      method_label = v[:method].to_s.strip
      section11 = {
        'verified_on' => date_only(v[:verified_on]),
        'staff' => v[:staff].to_s.squish.presence,
        'form_version' => v[:form_version].to_s.strip.presence,
        'template_version' => frm108_template_version(submission),
        'method_label' => method_label.presence,
        'method' => METHODS[method_label.downcase]
      }

      {
        'student_name' => v[:student_name].to_s.squish.presence,
        'student_birth_date' => birth_date(v[:student_dob]),
        'student_birth_year' => year_only(v[:student_dob]),
        'parent_name' => v[:parent_name].to_s.squish.presence,
        'parent_email' => v[:parent_email].to_s.strip.downcase.presence,
        'choice' => choice(v[:choice]),
        'child_copies' => child_copies(v[:child_copies]),
        'section_11' => section11.compact,
        'section_11_complete' => section11.values_at('verified_on', 'staff', 'form_version', 'method').all?(&:present?)
      }.compact
    end

    def birth_year_facts(submission)
      return envelope_birth_facts(submission) if packet?(submission)

      dob = value_for(submission, DOB_FIELD)

      { 'student_name' => value_for(submission, STUDENT_NAME_FIELD).to_s.squish.presence,
        'birth_date' => birth_date(dob), 'birth_year' => year_only(dob) }.compact
    end

    # FRM-103 and FRM-105 inside a packet. When both give a date of birth and they differ, neither is sent as the
    # date: both go to identity as a discrepancy for staff to resolve (decision of December 2, 2026), and identity
    # applies neither.
    def envelope_birth_facts(submission)
      name = ENVELOPE_NAME_FIELDS.lazy.filter_map { |re| value_for(submission, re).to_s.squish.presence }.first
      dates = ENVELOPE_DOB_FIELDS.transform_values { |re| birth_date(value_for(submission, re)) }.compact
      facts = { 'student_name' => name }

      if dates.values.uniq.size > 1
        facts['birth_date_discrepancy'] = dates
      elsif dates.any?
        facts['birth_date'] = dates.values.first
        facts['birth_year'] = year_only(dates.values.first)
      end

      facts.compact
    end

    def frm301_facts(submission)
      v = FRM301_FIELDS.transform_values { |re| value_for(submission, re) }
      under13 = fields(submission).any? { |f| f['name'].to_s.match?(FRM301_FIELDS[:verified_on]) }
      all_uses = checked?(value_for(submission, FRM301_ALL_USES))
      choices = FRM301_CHOICES.transform_values { |re| all_uses || checked?(value_for(submission, re)) }
      name = frm301_name(submission)
      facts = { 'student_name' => v[:student_name].to_s.squish.presence,
                'academic_year' => v[:academic_year].to_s.squish.presence,
                'choices' => choices, 'name_display' => name, 'under_13' => under13 }

      return facts.compact unless under13

      label = v[:method].to_s.strip
      section8 = { 'verified_on' => date_only(v[:verified_on]), 'staff' => v[:staff].to_s.squish.presence,
                   'form_version' => v[:form_version].to_s.strip.presence, 'method_label' => label.presence,
                   'method' => METHODS[label.downcase] }

      facts.merge('student_birth_date' => birth_date(v[:student_dob]), 'section_8' => section8.compact,
                  'section_8_complete' => section8.values_at('verified_on', 'staff', 'form_version', 'method')
                                                  .all?(&:present?)).compact
    end

    # 4.0 and later: the radio's stored label. 3.x: the first checked box.
    def frm301_name(submission)
      label = value_for(submission, FRM301_NAME_CHOICE)

      return FRM301_NAME_OPTIONS[label.to_s.strip.downcase] unless label.nil?

      FRM301_NAMES.find { |_, re| checked?(value_for(submission, re)) }&.first
    end

    # FRM-108 5.0 section 9, "Copies of SIS email to my child (optional)": true only for an explicit Yes (Alec, 1
    # December 2026); false for No or blank; left out when the form has no such question (4.x).
    def child_copies(value)
      return if value.nil?

      value.to_s.strip == 'Yes'
    end

    def checked?(value)
      value == true || value.to_s.strip.downcase.in?(%w[true 1 yes on checked])
    end

    def choice(value)
      case value.to_s.strip.downcase
      when 'i consent' then 'consent'
      when 'i do not consent' then 'no_consent'
      end
    end

    def date_only(value)
      value.to_s[/\A\d{4}-\d{2}-\d{2}/]
    end

    def birth_date(value)
      date_only(value) if year_only(value)
    end

    def year_only(value)
      year = value.to_s[/\A(\d{4})-\d{2}-\d{2}/, 1]&.to_i

      year if year && year >= 1900 && year <= Time.current.year
    end

    def fields(submission)
      submission.template_fields.presence || submission.template&.fields || []
    end

    def value_for(submission, name_regexp)
      field = fields(submission).find { |f| f['name'].to_s.strip.match?(name_regexp) }

      return unless field

      submitter = submission.submitters.find { |s| s.uuid == field['submitter_uuid'] }

      submitter&.values.to_h[field['uuid']]
    end

    # -- Signing ---------------------------------------------------------------------------------------------------

    def signature(timestamp, body, key: secret)
      "v1=#{OpenSSL::HMAC.hexdigest('SHA256', key.to_s, "#{timestamp}.#{body}")}"
    end

    def headers_for(body, event_id: nil, now: Time.current)
      ts = now.to_i.to_s

      { 'Content-Type' => 'application/json', TIMESTAMP_HEADER => ts, SIGNATURE_HEADER => signature(ts, body),
        EVENT_ID_HEADER => event_id, 'User-Agent' => 'StevensED Agreements' }.compact
    end

    # A request from identity: "<timestamp>.<METHOD>.<path and query>.<body>".
    def verify_request(request, now: Time.current)
      return false unless configured?

      ts = request.headers[TIMESTAMP_HEADER].to_s
      given = request.headers[SIGNATURE_HEADER].to_s

      return false unless ts.match?(/\A\d{9,11}\z/) && (now.to_i - ts.to_i).abs <= TOLERANCE

      body = request.raw_post.to_s
      expected = signature(ts, "#{request.request_method}.#{request.fullpath}.#{body}")

      ActiveSupport::SecurityUtils.secure_compare(expected, given)
    end
  end
end
