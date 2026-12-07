# frozen_string_literal: true

describe 'StevensED single sign-on callback' do
  let!(:account) { create(:account) }

  # With no user at all the app sends every request to /setup.
  before { create(:user, account:, email: 'legal@example.org') }

  def oidc_auth(email: 'teacher@example.org', sub: 'u_example1', raw: {})
    OmniAuth::AuthHash.new(
      provider: 'stevensed', uid: sub,
      info: { email:, first_name: 'Terry', last_name: 'Teacher' },
      extra: { raw_info: { 'sub' => sub, 'email_verified' => true, 'role' => 'teacher' }.merge(raw) },
      credentials: { id_token: 'header.e30.signature' }
    )
  end

  def callback(auth)
    post '/auth/stevensed/callback', env: { 'omniauth.auth' => auth }
  end

  it 'signs a staff member in, marks the session as SSO, and keeps the ID token for sign-out' do
    callback(oidc_auth)

    expect(response).to redirect_to(root_path)
    user = User.find_by!(email: 'teacher@example.org')
    expect(user.role).to eq(User::EDITOR_ROLE)
    expect(session[Stevensed::Sso::SESSION_KEY]).to include('user_id' => user.id)
    expect(session[:stevensed_id_token]).to eq('header.e30.signature')
  end

  it 'sends a family member to their agreements' do
    callback(oidc_auth(email: 'parent@example.org', raw: { 'role' => 'guardian' }))

    expect(response).to redirect_to(my_agreements_path)
    expect(User.find_by!(email: 'parent@example.org').role).to eq(User::CLIENT_ROLE)
  end

  it 'refuses a person without access and does not sign them in' do
    callback(oidc_auth(raw: { 'role' => 'student' }))

    expect(response).to redirect_to(new_user_session_path(local: 1))
    expect(flash[:alert]).to eq('Your account does not have access to this service.')
    expect(session[Stevensed::Sso::SESSION_KEY]).to be_nil
    expect(User.exists?(email: 'teacher@example.org')).to be(false)
  end

  it 'refuses a person identity gives no Agreements entitlement' do
    with_env('STEVENSED_ROLE_SOURCE' => 'identity') do
      callback(oidc_auth(raw: { 'role' => 'staff', 'entitlements' => [] }))
    end

    expect(flash[:alert]).to eq('Your account does not have access to this service.')
    expect(User.exists?(email: 'teacher@example.org')).to be(false)
  end

  it 'gives the role from the entitlements claim when identity sends it' do
    with_env('STEVENSED_ROLE_SOURCE' => 'identity') do
      callback(oidc_auth(raw: { 'role' => 'teacher', 'entitlements' => ['viewer'] }))
    end

    expect(response).to redirect_to(root_path)
    expect(User.find_by!(email: 'teacher@example.org').role).to eq(User::VIEWER_ROLE)
  end

  it 'refuses an unverified email address' do
    auth = oidc_auth
    auth.extra.raw_info.delete('email_verified')

    callback(auth)

    expect(flash[:alert]).to eq('Your email address is not verified.')
    expect(User.exists?(email: 'teacher@example.org')).to be(false)
  end

  it 'refuses an archived user' do
    create(:user, account:, email: 'teacher@example.org', archived_at: Time.current)

    callback(oidc_auth)

    expect(flash[:alert]).to eq('Your account is not active.')
  end

  it 'answers a failed sign-in at the identity provider' do
    get '/auth/failure'

    expect(response).to redirect_to(new_user_session_path(local: 1))
    expect(flash[:alert]).to eq(I18n.t('stevensed.sso_failed'))
  end

  # StevensED (#25): the callback is an authentication page, so it follows no redirect target from the browser and
  # sends the strict policy of the sign-in pages.
  describe 'sign-in hardening' do
    def expect_strict_policy
      csp = response.headers['Content-Security-Policy'].to_s

      expect(csp).to include("default-src 'self'")
      expect(csp).to include("frame-ancestors 'none'")
      expect(csp).to include("object-src 'none'")
      expect(csp).to include("base-uri 'self'")
      expect(csp).to include("form-action 'self'")
      expect(response.headers['X-Frame-Options']).to eq('DENY')
    end

    it 'follows no redir or OmniAuth origin, so a sign-in cannot be sent off this host' do
      post '/auth/stevensed/callback', params: { redir: 'https://evil.example/' },
                                       env: { 'omniauth.auth' => oidc_auth, 'omniauth.origin' => '//evil.example/' }

      expect(response).to redirect_to(root_path)
    end

    it 'sends the strict policy and refuses to be framed on a sign-in, a refusal and a failure' do
      callback(oidc_auth)
      expect_strict_policy

      callback(oidc_auth(email: 'student@example.org', raw: { 'role' => 'student' }))
      expect_strict_policy

      get '/auth/failure'
      expect_strict_policy
    end
  end
end
