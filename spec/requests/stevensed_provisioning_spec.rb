# frozen_string_literal: true

describe 'POST /stevensed/identity/provisioning' do
  let(:secret) { 'test-provisioning-secret' }
  let!(:account) { create(:account) }
  let!(:user) do
    create(:user, account:, role: User::VIEWER_ROLE, email: 'registrar@example.org').tap do |u|
      u.user_configs.create!(key: Stevensed::Sso::CONFIG_KEY,
                             value: { 'provider' => 'stevensed', 'sub' => 'u_example1', 'managed' => true })
    end
  end
  let(:state) do
    { app: 'agreements', sub: 'u_example1', version: 1_796_342_400, issued_at: 1_796_342_460, status: 'active',
      left: false, email: 'registrar@example.org', name: 'Example Registrar', roles: ['registrar'],
      entitlements: ['editor'] }
  end

  around do |example|
    with_env(Stevensed::Provisioning::SECRET_ENV => secret, 'STEVENSED_ROLE_SOURCE' => 'identity') { example.run }
  end

  def push(body, key: secret, at: Time.current, signature: nil)
    ts = at.to_i.to_s
    signature ||= "v1=#{OpenSSL::HMAC.hexdigest('SHA256', key, "#{ts}.#{body}")}"

    post '/stevensed/identity/provisioning', params: body,
                                             headers: { 'Content-Type' => 'application/json',
                                                        'X-StevensED-Timestamp' => ts,
                                                        'X-StevensED-Signature' => signature }
  end

  it 'applies a signed state' do
    push(state.to_json)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq('result' => 'applied')
    expect(user.reload.role).to eq(User::EDITOR_ROLE)
  end

  it 'archives a leaver and ends their sessions' do
    push(state.merge(status: 'disabled', left: true, entitlements: []).to_json)

    expect(response).to have_http_status(:ok)
    expect(user.reload.archived_at).to be_present
    expect(user.stevensed_session_version).to eq(1)
  end

  it 'answers 200 for an older state and for a person with no user here' do
    push(state.to_json)
    push(state.merge(version: 1, entitlements: ['admin']).to_json)

    expect(response.parsed_body).to eq('result' => 'older')
    expect(user.reload.role).to eq(User::EDITOR_ROLE)

    push(state.merge(sub: 'u_nobody').to_json)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq('result' => 'unknown')
  end

  it 'refuses a wrong secret, a stale timestamp, or a missing signature with 400 and changes nothing' do
    push(state.to_json, key: 'wrong')
    expect(response).to have_http_status(:bad_request)

    push(state.to_json, at: 301.seconds.ago)
    expect(response).to have_http_status(:bad_request)

    push(state.to_json, signature: '')
    expect(response).to have_http_status(:bad_request)

    expect(user.reload.role).to eq(User::VIEWER_ROLE)
  end

  it 'refuses a state for another application' do
    push(state.merge(app: 'sis').to_json)

    expect(response).to have_http_status(:bad_request)
    expect(response.parsed_body['error']).to eq('app is not agreements')
  end

  it 'answers 503 until the secret is set' do
    with_env(Stevensed::Provisioning::SECRET_ENV => nil) { push(state.to_json, key: '') }

    expect(response).to have_http_status(:service_unavailable)
    expect(user.reload.role).to eq(User::VIEWER_ROLE)
  end

  it 'answers 503 while roles do not come from identity, and changes nobody' do
    with_env('STEVENSED_ROLE_SOURCE' => nil) { push(state.to_json) }

    expect(response).to have_http_status(:service_unavailable)
    expect(user.reload.role).to eq(User::VIEWER_ROLE)
  end
end
