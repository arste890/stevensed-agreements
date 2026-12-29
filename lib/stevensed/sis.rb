# frozen_string_literal: true

module Stevensed
  # StevensED: the signing channel between the SIS (sis.stevensed.org) and Agreements, contract version 1
  # (contracts/sis-agreements/v1). The SIS asks Agreements for the forms a step needs (POST /stevensed/sis/requests,
  # Stevensed::SisRequests), opens one signer at a time in its own page (the embed endpoint), and learns of each
  # signature from Agreements' events.
  #
  # Requests from the SIS carry X-StevensED-Timestamp (Unix seconds) and X-StevensED-Signature: "v1=" and the hex
  # HMAC-SHA256, keyed with STEVENSED_SIS_SECRET, of "<timestamp>.<METHOD>.<path with query>.<raw body>". A timestamp
  # more than 300 seconds from the clock is refused as stale_timestamp, any other mismatch as bad_signature. Events
  # to the SIS are signed over "<timestamp>.<raw body>" (.event_signature), as Agreements' identity events are.
  module Sis
    SECRET_ENV = 'STEVENSED_SIS_SECRET'
    SIGNATURE_HEADER = 'X-StevensED-Signature'
    TIMESTAMP_HEADER = 'X-StevensED-Timestamp'
    EVENT_ID_HEADER = 'X-StevensED-Event-Id'
    TOLERANCE = 300
    CONTRACT_PATH = 'contracts/sis-agreements/v1'

    # Submitter metadata set on every submitter of a submission created through POST /stevensed/sis/requests.
    # The student, household, and request keys are the identity channel's, so the same links work for both.
    SIS_KEY = 'stevensed_sis'
    PERSON_ID_KEY = 'stevensed_person_id'
    STUDENT_AGE_KEY = 'stevensed_student_age'
    FORM_KEY_KEY = 'stevensed_form_key'
    FORM_VERSION_KEY = 'stevensed_form_version'
    STUDENT_ID_KEY = IdentityEvents::STUDENT_ID_KEY
    HOUSEHOLD_ID_KEY = IdentityEvents::HOUSEHOLD_ID_KEY
    REQUEST_ID_KEY = IdentityEvents::REQUEST_ID_KEY

    STAFF_ROLE = /\AStevensED\z/i

    module_function

    def secret
      ENV.fetch(SECRET_ENV, '').presence
    end

    def signature(key, message)
      "v1=#{OpenSSL::HMAC.hexdigest('SHA256', key.to_s, message)}"
    end

    # The string the SIS signs for a request: "<timestamp>.<METHOD>.<path with query>.<raw body>".
    def request_message(timestamp, method, fullpath, body)
      "#{timestamp}.#{method}.#{fullpath}.#{body}"
    end

    # The string Agreements signs for an event: "<timestamp>.<raw body>".
    def event_message(timestamp, body)
      "#{timestamp}.#{body}"
    end

    # :ok, :unconfigured (no STEVENSED_SIS_SECRET), :stale_timestamp, or :bad_signature.
    def verify_request(request, key: secret, now: Time.current)
      return :unconfigured if key.blank?

      ts = request.headers[TIMESTAMP_HEADER].to_s
      given = request.headers[SIGNATURE_HEADER].to_s

      return :bad_signature unless ts.match?(/\A\d{1,12}\z/)
      return :stale_timestamp if (now.to_i - ts.to_i).abs > TOLERANCE

      expected = signature(key, request_message(ts, request.request_method, request.fullpath, request.raw_post.to_s))

      ActiveSupport::SecurityUtils.secure_compare(expected, given) ? :ok : :bad_signature
    end

    # The age band Agreements keeps on a family signer (Stevensed::Consents.age_band uses the same names).
    def band_for_age(age)
      if age < 13 then 'under_13'
      elsif age < 18 then 'under_18'
      else 'adult'
      end
    end

    def sis_submitter?(submitter)
      submitter.metadata.to_h[SIS_KEY] == true
    end

    # Called in the transaction that saves a signer's answers, signature, or refusal. A void holds the same lock
    # (StevensedSisController#void), so the void sees this signature, or this signer sees that the form is withdrawn. Of
    # two tabs open on one form, the second sees what the first one did.
    def lock_for_signature!(submitter)
      return unless sis_submitter?(submitter)

      row = Submission.lock.where(id: submitter.submission_id).pick(:id, :archived_at)
      raise Submitters::SubmitValues::ValidationError, I18n.t('form_has_been_archived') unless row

      archived_at = row.last
      # Compare the link used to enter the request before any reload. The address
      # correction takes the same form lock and always rotates this link.
      completed_at, declined_at, slug = Submitter.lock.where(id: submitter.id).pick(:completed_at, :declined_at, :slug)
      unless slug && slug == submitter.slug
        raise Submitters::SubmitValues::ValidationError, 'This link is no longer current. Use the latest invitation.'
      end

      closed = if archived_at then 'form_has_been_archived'
               elsif completed_at then 'form_has_been_completed_already'
               elsif declined_at then 'form_has_been_declined'
               end

      raise Submitters::SubmitValues::ValidationError, I18n.t(closed) if closed
    end

    def with_current_link(submitter)
      return yield unless sis_submitter?(submitter)

      ApplicationRecord.transaction do
        lock_for_signature!(submitter)
        yield
      end
    end

    def sis_submission?(submission)
      submission.submitters.any? { |s| sis_submitter?(s) }
    end

    def staff_role?(name)
      name.to_s.match?(STAFF_ROLE)
    end

    def staff_submitter(submission)
      submission.submitters.find { |s| staff_role?(Consents.role_name(s)) }
    end

    # Every family signer of a SIS form has signed; only the StevensED slot, if there is one, can still be open.
    def family_signed?(submission)
      return false unless sis_submission?(submission)

      office = staff_submitter(submission)
      family = submission.submitters.reject { |s| s.id == office&.id }

      family.any? && family.all?(&:completed_at?)
    end

    # The roles are JSON text, so family_signed? decides in Ruby; few open SIS forms are past their date.
    def signed_past_expiry_ids
      sis = Submitter.where('metadata LIKE ?', "%\"#{SIS_KEY}\":true%").select(:submission_id)

      Submission.unscoped.where(id: sis, expire_at: ..Time.current, completed_at: nil).preload(:submitters)
                .select { |s| family_signed?(s) }.map(&:id)
    end

    # [form key, version] as the SIS asked for them. Kept on the submitters, so a template that is renamed or removed
    # later does not change what the SIS is told was signed.
    def form(submission)
      meta = submission.submitters.map { |s| s.metadata.to_h }.find { |m| m[FORM_KEY_KEY].present? }
      return meta.values_at(FORM_KEY_KEY, FORM_VERSION_KEY) if meta

      key, version = Records.form_key_and_version(submission)
      [key, version&.to_s]
    end
  end
end
