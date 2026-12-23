# frozen_string_literal: true

# StevensED: signs in through the auth.stevensed.org callback (OpenID Connect provider "stevensed").
module StevensedSsoHelper
  def stevensed_sign_in(email:, sub:, role: 'guardian', verified: true, id_token: 'header.e30.signature', **claims)
    auth = OmniAuth::AuthHash.new(
      provider: :stevensed, uid: sub, info: { email:, first_name: 'Sam', last_name: 'Sample' },
      extra: { raw_info: { 'sub' => sub, 'email_verified' => verified, 'role' => role, **claims.stringify_keys } },
      credentials: { id_token: }
    )

    post '/auth/stevensed/callback', env: { 'omniauth.auth' => auth }
  end
end

RSpec.configure do |config|
  config.include StevensedSsoHelper, type: :request
end
