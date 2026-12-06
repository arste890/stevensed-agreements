# frozen_string_literal: true

describe 'POST /auth/backchannel-logout' do
  let(:issuer) { 'https://auth.stevensed.org' }
  let(:client_id) { 'stevensed-agreements' }
  let(:key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:jwk) { JWT::JWK.new(key, kid: 'identity-key-1') }
  let!(:account) { create(:account) }
  let!(:user) do
    create(:user, account:, role: User::EDITOR_ROLE, email: 'teacher@example.org').tap do |u|
      u.user_configs.create!(key: Stevensed::Sso::CONFIG_KEY,
                             value: { 'provider' => 'stevensed', 'sub' => 'u_example1', 'managed' => true })
    end
  end

  before do
    stub_request(:get, "#{issuer}/.well-known/jwks.json")
      .to_return(status: 200, body: { keys: [jwk.export] }.to_json, headers: { 'Content-Type' => 'application/json' })
  end

  around do |example|
    with_env('OIDC_ISSUER' => issuer, 'OIDC_CLIENT_ID' => client_id) { example.run }
  end

  def logout_token(signing_key: key, kid: 'identity-key-1', typ: 'logout+jwt', alg: 'RS256', **claims)
    now = Time.current.to_i
    payload = { iss: issuer, aud: client_id, iat: now, exp: now + 120, jti: SecureRandom.uuid, sub: 'u_example1',
                events: { Stevensed::BackchannelLogout::EVENT => {} } }.merge(claims).compact

    JWT.encode(payload, signing_key, alg, { kid:, typ: })
  end

  def logout(token)
    post '/auth/backchannel-logout', params: { logout_token: token }
  end

  it 'ends every session of the user for a valid token, with or without sid' do
    logout(logout_token)

    expect(response).to have_http_status(:ok)
    expect(response.headers['Cache-Control']).to include('no-store')
    expect(user.reload.stevensed_session_version).to eq(1)

    logout(logout_token(sid: 'browser-session-1'))

    expect(response).to have_http_status(:ok)
    expect(user.reload.stevensed_session_version).to eq(2)
  end

  it 'answers 200 for a valid token of someone with no user here' do
    logout(logout_token(sub: 'u_nobody'))

    expect(response).to have_http_status(:ok)
    expect(user.reload.stevensed_session_version).to eq(0)
  end

  it 'answers 400 for a token it refuses, and ends no session' do
    other_key = OpenSSL::PKey::RSA.generate(2048)
    now = Time.current.to_i

    [
      logout_token(signing_key: other_key),
      logout_token(iss: 'https://evil.example'),
      logout_token(aud: 'stevensed-sis'),
      logout_token(exp: now - 600, iat: now - 720),
      logout_token(typ: 'JWT'),
      logout_token(events: { 'something-else' => {} }),
      logout_token(nonce: 'n-0S6_WzA2Mj'),
      logout_token(sub: nil),
      logout_token(signing_key: 'shared-secret', alg: 'HS256'),
      'not-a-jwt',
      ''
    ].each do |token|
      logout(token)

      expect(response).to have_http_status(:bad_request)
    end

    expect(user.reload.stevensed_session_version).to eq(0)
  end

  it 'fetches the keys again for a key it has not seen' do
    rotated = OpenSSL::PKey::RSA.generate(2048)
    rotated_jwk = JWT::JWK.new(rotated, kid: 'identity-key-2')
    stub_request(:get, "#{issuer}/.well-known/jwks.json")
      .to_return({ status: 200, body: { keys: [jwk.export] }.to_json },
                 { status: 200, body: { keys: [jwk.export, rotated_jwk.export] }.to_json })

    logout(logout_token(signing_key: rotated, kid: 'identity-key-2'))

    expect(response).to have_http_status(:ok)
  end

  it "answers 503 when identity's keys cannot be fetched" do
    stub_request(:get, "#{issuer}/.well-known/jwks.json").to_return(status: 502)

    logout(logout_token)

    expect(response).to have_http_status(:service_unavailable)
    expect(user.reload.stevensed_session_version).to eq(0)
  end

  it 'answers 503 when single sign-on is not configured' do
    with_env('OIDC_CLIENT_ID' => nil) { logout(logout_token) }

    expect(response).to have_http_status(:service_unavailable)
  end

  # StevensED (#25): identity posts here server to server; the answer never redirects, whatever the request carries.
  it 'never redirects, even with a redir parameter' do
    post '/auth/backchannel-logout', params: { logout_token: logout_token, redir: 'https://evil.example/' }

    expect(response).to have_http_status(:ok)
    expect(response.headers['Location']).to be_nil
  end
end
