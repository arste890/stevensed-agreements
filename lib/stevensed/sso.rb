# frozen_string_literal: true

module Stevensed
  # StevensED: maps identity provider accounts to users. The identity provider is authoritative for
  # users it created; accounts created locally (for example the break-glass administrator) keep their role.
  module Sso
    CONFIG_KEY = 'stevensed_sso'
    ROLE_MAP = JSON.parse(ENV.fetch('SSO_ROLE_MAP', '{"admin":"admin","staff":"editor","teacher":"editor"}'))
    CLIENT_ROLES = ENV.fetch('SSO_CLIENT_ROLES', 'guardian,parent,client').split(',').map(&:strip)

    STUDENT_ROLE = 'student'

    Error = Class.new(StandardError)
    StudentRefused = Class.new(Error)

    # The browser session records a sign-in through auth.stevensed.org (OpenID Connect provider "stevensed"), so
    # features that depend on how the user signed in can check it. Any other sign-in clears it (see
    # config/initializers/stevensed_sso_session.rb).
    SESSION_KEY = 'stevensed_sso'
    OIDC_PROVIDER = 'stevensed'
    SAML_PROVIDER = 'saml'

    module_function

    def oidc_enabled?
      ENV['OIDC_CLIENT_ID'].present?
    end

    # RP-initiated logout at the identity provider; returns to the public landing page.
    def logout_url(id_token)
      issuer = ENV.fetch('OIDC_ISSUER', 'https://auth.stevensed.org')
      query = {
        id_token_hint: id_token,
        post_logout_redirect_uri: "https://#{Docuseal::HOST}/",
        client_id: ENV.fetch('OIDC_CLIENT_ID', nil),
        state: SecureRandom.hex(8)
      }.compact.to_query

      "#{issuer}/logout?#{query}"
    end

    # The origins a sign-in form on this host may be redirected to: the OpenID Connect issuer when OIDC is set up,
    # and the SAML identity provider when SAML is. Used for form-action on the sign-in pages.
    def sign_in_origins
      urls = []
      urls << ENV.fetch('OIDC_ISSUER', 'https://auth.stevensed.org') if oidc_enabled?
      urls << saml_config['idp_sso_service_url'] if saml_enabled?

      urls.filter_map { |url| origin_of(url) }.uniq
    end

    def origin_of(url)
      uri = URI.parse(url.to_s)
      return unless %w[https http].include?(uri.scheme) && uri.host.present?

      uri.port == uri.default_port ? "#{uri.scheme}://#{uri.host}" : "#{uri.scheme}://#{uri.host}:#{uri.port}"
    rescue URI::InvalidURIError
      nil
    end

    def saml_config
      account = Account.order(:id).first
      return unless account

      EncryptedConfig.find_by(account:, key: 'saml_configs')&.value.presence
    end

    def saml_enabled?
      saml_config.present? && saml_config['idp_sso_service_url'].present?
    end

    def saml_settings
      config = saml_config
      return if config.blank? || config['idp_sso_service_url'].blank?

      {
        idp_sso_service_url: config['idp_sso_service_url'],
        idp_cert: config['idp_cert'],
        idp_cert_fingerprint: config['idp_cert_fingerprint'].presence,
        sp_entity_id: config['sp_entity_id'].presence || "https://#{Docuseal::HOST}/auth/saml/metadata",
        assertion_consumer_service_url: "https://#{Docuseal::HOST}/auth/saml/callback",
        name_identifier_format: 'urn:oasis:names:tc:SAML:1.1:nameid-format:emailAddress',
        attribute_statements: {
          email: ['email', 'mail', 'http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress'],
          first_name: ['first_name', 'given_name', 'http://schemas.xmlsoap.org/ws/2005/05/identity/claims/givenname'],
          last_name: ['last_name', 'family_name', 'http://schemas.xmlsoap.org/ws/2005/05/identity/claims/surname'],
          role: %w[role]
        }
      }.compact
    end

    def map_role(idp_role)
      idp_role = idp_role.to_s.downcase

      return ROLE_MAP[idp_role] if ROLE_MAP.key?(idp_role)
      return User::CLIENT_ROLE if CLIENT_ROLES.include?(idp_role)

      nil
    end

    # The Agreements role for this sign-in. A student has the access of a parent, and only while identity says they are
    # known to be 18 or older ("known_adult", read again at every sign-in). A no, a missing answer, or anything but
    # true is a refusal, whatever the role settings say. Agreements never receives a date of birth.
    def role_for(idp_role, raw)
      return map_role(idp_role) unless idp_role.to_s.downcase == STUDENT_ROLE
      raise StudentRefused, 'This student is not known to be 18 or older.' unless raw['known_adult'] == true

      User::CLIENT_ROLE
    end

    # Marks the session as established through auth.stevensed.org, with the ID token's acr claim when present. The
    # account ID and address are kept only when this sign-in reported the address as verified, because signed forms
    # are linked to the account on that basis (Stevensed::AgreementLinks).
    def mark_session!(session, user, auth)
      session.delete(SESSION_KEY)
      return unless auth&.provider.to_s == OIDC_PROVIDER

      session[SESSION_KEY] = { 'user_id' => user.id, 'issuer' => ENV.fetch('OIDC_ISSUER', 'https://auth.stevensed.org'),
                               'acr' => acr(auth), 'at' => Time.current.iso8601, **verified_address(auth) }.compact
    end

    def verified_address(auth)
      return {} unless email_verified?(auth, auth.extra&.raw_info.to_h)

      { 'sub' => auth.uid.presence&.to_s, 'email' => auth.info&.email.to_s.downcase.strip.presence }
    end

    # The SSO marker for the signed-in user, or nil when this session was not established through auth.stevensed.org.
    def session_for(session, user)
      data = session[SESSION_KEY]
      return unless user && data.is_a?(Hash) && data['user_id'] == user.id

      data
    end

    def acr(auth)
      claims = id_token_claims(auth&.credentials&.id_token)
      (claims['acr'] || auth&.extra&.raw_info.to_h['acr']).presence&.to_s&.first(100)
    end

    # The ID token has been verified by the OpenID Connect strategy; this only reads its claims.
    def id_token_claims(id_token)
      payload = id_token.to_s.split('.')[1]
      return {} if payload.blank?

      JSON.parse(Base64.urlsafe_decode64(payload + ('=' * ((4 - (payload.length % 4)) % 4))))
    rescue ArgumentError, JSON::ParserError
      {}
    end

    # Returns the signed-in user or raises Error with a message safe to show.
    def find_or_create_user(auth)
      info = auth.info || {}
      email, role = validate!(auth, info)

      account = Account.order(:id).first
      raise Error, 'This service is not set up yet.' unless account

      user = User.find_by(email:)

      user ? update_user(user, auth, info, role) : create_user(account, auth, info, email, role)
    end

    def validate!(auth, info)
      raw = auth.extra&.raw_info.to_h

      email = info['email'].to_s.downcase.strip
      raise Error, 'Your account has no email address.' if email.blank?

      raise Error, 'Your email address is not verified.' unless email_verified?(auth, raw)

      role = role_for(raw['role'] || saml_role(auth), raw)
      raise Error, 'Your account does not have access to this service.' if role.nil?

      [email, role]
    end

    # Only an explicit email_verified of true counts; a missing claim is not verified. (Identity always sends it
    # with the email scope, which Agreements requests, so this changes nothing for StevensED accounts.) SAML has no
    # such claim: the signed assertion of the identity provider set up in Settings vouches for the email.
    def email_verified?(auth, raw)
      return true if auth.provider.to_s == SAML_PROVIDER

      ActiveModel::Type::Boolean.new.cast(raw['email_verified']) == true
    end

    def saml_role(auth)
      response = auth.extra&.response_object
      return unless response.respond_to?(:attributes)

      Array(response.attributes.multi(:role)).first
    end

    # Is this browser still signed in as the account identity just answered for?
    def same_account?(user, auth)
      return false unless user && auth&.uid.present?

      link = user.user_configs.find_by(key: CONFIG_KEY)&.value
      link.is_a?(Hash) && link.values_at('provider', 'sub') == [auth.provider, auth.uid].map(&:to_s)
    end

    def update_user(user, auth, info, role)
      raise Error, 'Your account is not active.' if user.archived_at?

      link = user.user_configs.find_or_initialize_by(key: CONFIG_KEY)
      # A local account signing in by SSO for the first time is linked and keeps its role.
      managed = link.persisted? && link.value.is_a?(Hash) && link.value['managed'] == true
      link.value = { 'provider' => auth.provider, 'sub' => auth.uid, 'managed' => managed }
      user.role = role if managed

      user.first_name = info['first_name'].presence || user.first_name
      user.last_name = info['last_name'].presence || user.last_name
      user.save!
      link.save!

      user
    end

    def create_user(account, auth, info, email, role)
      names = info['name'].to_s.split

      user = account.users.create!(email:,
                                   first_name: info['first_name'].presence || names.first,
                                   last_name: info['last_name'].presence || names.drop(1).join(' ').presence,
                                   role:,
                                   password: SecureRandom.base58(40))
      user.user_configs.create!(key: CONFIG_KEY,
                                value: { 'provider' => auth.provider, 'sub' => auth.uid, 'managed' => true })

      user
    end
  end
end
