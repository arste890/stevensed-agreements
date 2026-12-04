# frozen_string_literal: true

require 'jwt'

module Stevensed
  # StevensED: OpenID Connect Back-Channel Logout 1.0 from auth.stevensed.org (identity's docs/sis-integration.md,
  # section 3). Identity POSTs a `logout_token`: an RS256 JWT with header typ "logout+jwt", signed with the keys at
  # /.well-known/jwks.json, with iss, aud (this client's id), iat, exp, jti, the back-channel logout event, sub, and
  # sid when one browser session ended.
  #
  # Agreements keeps sessions in cookies, so it cannot end one browser session alone. Every token, with or without
  # sid, ends all of that user's sessions and remember-me cookies (User#end_all_sessions!).
  module BackchannelLogout
    EVENT = 'http://schemas.openid.net/event/backchannel-logout'
    TOKEN_TYPE = 'logout+jwt'
    JWKS_CACHE_KEY = 'stevensed:identity_jwks'
    JWKS_TTL = 10.minutes
    LEEWAY = 30

    Invalid = Class.new(StandardError)
    KeysUnavailable = Class.new(StandardError)

    module_function

    def configured?
      client_id.present?
    end

    def issuer
      ENV.fetch('OIDC_ISSUER', 'https://auth.stevensed.org').chomp('/')
    end

    def client_id
      ENV.fetch('OIDC_CLIENT_ID', nil).presence
    end

    def jwks_uri
      "#{issuer}/.well-known/jwks.json"
    end

    # Returns the verified claims or raises Invalid (answer 400) or KeysUnavailable (answer 503).
    def verify!(token)
      raise Invalid, 'logout_token is required' if token.blank? || token.bytesize > 8_000

      claims, header = JWT.decode(token.to_s, nil, true,
                                  algorithms: ['RS256'], jwks: method(:jwks_loader),
                                  iss: issuer, verify_iss: true, aud: client_id, verify_aud: true,
                                  verify_iat: true, leeway: LEEWAY,
                                  required_claims: %w[iss aud iat exp jti events sub])

      check_claims!(claims, header)

      claims
    rescue JWT::DecodeError => e
      raise Invalid, e.message
    end

    def check_claims!(claims, header)
      raise Invalid, 'typ is not logout+jwt' unless header['typ'].to_s.casecmp?(TOKEN_TYPE)
      raise Invalid, 'the back-channel logout event is missing' unless claims['events'].is_a?(Hash) &&
                                                                       claims['events'].key?(EVENT)
      raise Invalid, 'a logout token carries no nonce' if claims.key?('nonce')
      raise Invalid, 'sub is required' unless claims['sub'].is_a?(String) && claims['sub'].present?
    end

    # Ends the sessions of the user linked to `sub`. A token for someone with no account here is still valid.
    def end_sessions!(claims)
      user = Stevensed::Sso.link_for(Stevensed::Sso::OIDC_PROVIDER, claims['sub'])&.user
      user&.end_all_sessions!

      user
    end

    # The JWT key finder calls this with kid_not_found: true when no cached key matches, so a rotated key is fetched.
    def jwks_loader(options = {})
      Rails.cache.delete(JWKS_CACHE_KEY) if options[:kid_not_found] || options[:invalidate]

      Rails.cache.fetch(JWKS_CACHE_KEY, expires_in: JWKS_TTL) { fetch_jwks }
    end

    def fetch_jwks
      uri = URI(jwks_uri)
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 5,
                                                     read_timeout: 5) do |http|
        http.get(uri.request_uri, 'Accept' => 'application/json', 'User-Agent' => 'StevensED Agreements')
      end
      raise KeysUnavailable, "JWKS answered #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      jwks = JSON.parse(response.body)
      raise KeysUnavailable, 'JWKS has no keys' unless jwks.is_a?(Hash) && jwks['keys'].is_a?(Array)

      jwks
    rescue JSON::ParserError, SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError => e
      raise KeysUnavailable, e.message
    end
  end
end
