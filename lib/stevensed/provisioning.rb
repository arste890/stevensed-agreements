# frozen_string_literal: true

module Stevensed
  # StevensED: one person's Agreements access, pushed by auth.stevensed.org on every change (identity's contract
  # docs/contracts/rbac-provisioning-v1.json). The body is the person's complete state:
  #
  #   { "app": "agreements", "sub", "version" (epoch seconds), "issued_at", "status": "active|invited|disabled",
  #     "left", "email", "name", "roles", "entitlements" }
  #
  # signed with X-StevensED-Timestamp and X-StevensED-Signature: "v1=" and the lower-case hex HMAC-SHA256 of
  # "<timestamp>.<raw body>" with STEVENSED_PROVISIONING_SECRET (identity's PROVISIONING_SECRET_<CLIENT ID>).
  #
  # Only users created by single sign-on (managed) are changed. A state applies when its version is newer than or
  # equal to the one applied last. With an Agreements entitlement, the user takes the strongest one as their role
  # (Stevensed::Sso.entitlement_role). With none, or when the account is disabled or has left, the user is archived
  # and every session ends. A user archived this way is restored when an entitlement returns; a user an
  # administrator archived here is not.
  module Provisioning
    APP = 'agreements'
    SECRET_ENV = 'STEVENSED_PROVISIONING_SECRET'
    TIMESTAMP_HEADER = 'X-StevensED-Timestamp'
    SIGNATURE_HEADER = 'X-StevensED-Signature'
    TOLERANCE = 300
    STATUSES = %w[active invited disabled].freeze
    VERSION_KEY = 'provisioning_version'
    ARCHIVED_BY_KEY = 'archived_by'
    ARCHIVED_BY = 'provisioning'

    Invalid = Class.new(StandardError)

    module_function

    def secret
      ENV.fetch(SECRET_ENV, nil).presence
    end

    def signature(timestamp, body, key:)
      "v1=#{OpenSSL::HMAC.hexdigest('SHA256', key.to_s, "#{timestamp}.#{body}")}"
    end

    # Raises Invalid unless the signature is right for this secret and the timestamp is within 300 seconds.
    def verify!(timestamp, given, body, key: secret, now: Time.current)
      raise Invalid, 'not configured' if key.blank?
      raise Invalid, 'timestamp is missing' unless timestamp.to_s.match?(/\A\d{1,12}\z/)
      raise Invalid, 'timestamp is too far from this server clock' if (now.to_i - timestamp.to_i).abs > TOLERANCE

      expected = signature(timestamp, body, key:)
      raise Invalid, 'signature does not match' unless ActiveSupport::SecurityUtils.secure_compare(expected, given.to_s)

      true
    end

    # Returns the parsed state or raises Invalid with the reason.
    def parse!(body)
      state = JSON.parse(body.to_s)
      raise Invalid, 'the body is not a JSON object' unless state.is_a?(Hash)
      raise Invalid, "app is not #{APP}" unless state['app'] == APP
      raise Invalid, 'sub is required' unless state['sub'].is_a?(String) && state['sub'].present?
      raise Invalid, 'version is not an integer' unless state['version'].is_a?(Integer) && state['version'] >= 0
      raise Invalid, 'status is not valid' unless STATUSES.include?(state['status'])
      raise Invalid, 'entitlements is not an array' unless state['entitlements'].is_a?(Array)

      state
    rescue JSON::ParserError
      raise Invalid, 'the body is not JSON'
    end

    # Applies the state. Returns :unknown (no user linked to the sub), :unmanaged (a local account, left alone),
    # :older (a newer state was already applied), or :applied.
    def apply(state, now: Time.current)
      link = Stevensed::Sso.link_for(Stevensed::Sso::OIDC_PROVIDER, state['sub'])
      return :unknown unless link
      return :unmanaged unless link.value.is_a?(Hash) && link.value['managed'] == true

      link.with_lock do
        value = link.value.is_a?(Hash) ? link.value.dup : {}
        next :older if state['version'] < value[VERSION_KEY].to_i

        apply_to_user(link.user, value, state, now)
        link.update!(value: value.merge(VERSION_KEY => state['version']))

        :applied
      end
    end

    def apply_to_user(user, value, state, now)
      role = Stevensed::Sso.entitlement_role(state['entitlements'])

      if role.nil? || state['status'] == 'disabled' || state['left'] == true
        unless user.archived_at?
          user.update!(archived_at: now)
          value[ARCHIVED_BY_KEY] = ARCHIVED_BY
        end

        user.end_all_sessions!
      else
        user.role = role

        if user.archived_at? && value[ARCHIVED_BY_KEY] == ARCHIVED_BY
          user.archived_at = nil
          value.delete(ARCHIVED_BY_KEY)
        end

        user.save!
      end
    end
  end
end
