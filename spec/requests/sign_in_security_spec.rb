# frozen_string_literal: true

# StevensED: after sign-in, params[:redir] is followed only when it is a relative path on this host, and the sign-in
# and other authentication pages send a strict Content-Security-Policy on every response and refuse to be framed.
describe 'Sign-in security' do
  let(:account) { create(:account) }
  let!(:user) { create(:user, account:, email: 'robin@example.org', password: 'strong_password') }

  def sign_in_with(redir)
    post user_session_path, params: { user: { email: user.email, password: 'strong_password' }, redir: }
  end

  def csp
    response.headers['Content-Security-Policy'].to_s
  end

  describe 'the redirect after sign-in' do
    it 'follows a relative path on this host' do
      sign_in_with('/submissions?tab=pending')

      expect(response).to redirect_to('http://www.example.com/submissions?tab=pending')
    end

    [
      'https://evil.example/sign_in',
      'HTTPS://evil.example',
      'javascript:alert(1)',
      '//evil.example',
      '///evil.example',
      '/\\evil.example',
      '\\\\evil.example',
      "/\t/evil.example",
      '/%2F%2Fevil.example',
      '/%2Fevil.example',
      '%2F%2Fevil.example',
      '/%5Cevil.example',
      '/%252F%252Fevil.example'
    ].each do |redir|
      it "falls back to the default for #{redir.inspect}" do
        sign_in_with(redir)

        expect(response).to have_http_status(:see_other).or have_http_status(:found)
        expect(response.location).to eq('http://www.example.com/')
      end
    end

    it 'falls back to the default when redir is not a string' do
      post user_session_path, params: { user: { email: user.email, password: 'strong_password' },
                                        redir: { host: 'evil.example' } }

      expect(response.location).to eq('http://www.example.com/')
    end
  end

  describe 'Content-Security-Policy on the authentication pages' do
    def expect_strict_policy
      expect(csp).to include("default-src 'self'")
      expect(csp).to include("frame-ancestors 'none'")
      expect(csp).to include("object-src 'none'")
      expect(csp).to include("base-uri 'self'")
      expect(csp).to match(/script-src 'self' 'nonce-[^']+'/)
      expect(csp).to include("form-action 'self'")
      expect(response.headers['X-Frame-Options']).to eq('DENY')
    end

    it 'is sent with the sign-in page' do
      get new_user_session_path

      expect(response).to have_http_status(:ok)
      expect_strict_policy
    end

    it 'is sent with a HEAD request for the sign-in page' do
      head new_user_session_path

      expect_strict_policy
    end

    it 'is sent when a failed sign-in renders the page again' do
      post user_session_path, params: { user: { email: user.email, password: 'wrong_password' } }

      expect(response).to have_http_status(:unprocessable_content)
      expect_strict_policy
    end

    it 'is sent with the multi-factor authentication step' do
      user.update!(otp_required_for_login: true, otp_secret: User.generate_otp_secret)

      post user_session_path, params: { user: { email: user.email, password: 'strong_password' } }

      expect(response.body).to include('otp_attempt')
      expect_strict_policy
    end

    it 'is sent with the password reset pages' do
      get new_user_password_path
      expect_strict_policy

      post user_password_path, params: { user: { email: user.email } }
      expect_strict_policy
    end

    it 'names the identity provider in form-action, because single sign-on redirects there' do
      stub_const('ENV', ENV.to_h.merge('OIDC_CLIENT_ID' => 'agreements', 'OIDC_ISSUER' => 'https://auth.stevensed.org'))

      get new_user_session_path

      expect(csp).to include("form-action 'self' https://auth.stevensed.org")
    end

    it 'leaves the policy of the signed-in pages unchanged' do
      sign_in(user)

      get settings_profile_index_path

      expect(csp).to include("frame-ancestors 'self'")
      expect(response.headers['X-Frame-Options']).to eq('SAMEORIGIN')
    end
  end
end
