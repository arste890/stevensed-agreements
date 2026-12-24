# frozen_string_literal: true

describe 'Ending sessions for identity' do
  let!(:account) { create(:account) }
  let(:session_cookie) { Rails.application.config.session_options[:key] }

  it 'ends the session and the remember-me cookie of a password sign-in when the session version goes up' do
    user = create(:user, account:)
    sign_in(user)
    get '/settings/profile'
    expect(response).to have_http_status(:ok)
    expect(cookies['remember_user_token']).to be_present

    cookies.delete(session_cookie)
    get '/settings/profile'
    expect(response).to have_http_status(:ok)

    user.end_all_sessions!

    get '/settings/profile'
    expect(response).to redirect_to(new_user_session_path)

    cookies.delete(session_cookie)
    get '/settings/profile'
    expect(response).to redirect_to(new_user_session_path)
  end

  it 'keeps existing sessions while the version is zero' do
    user = create(:user, account:)

    expect(user.stevensed_session_version).to eq(0)
    expect(user.authenticatable_salt).to eq(user.encrypted_password[0, 29])
  end

  it 'sets no remember-me cookie for a single sign-on session and removes an old one' do
    create(:user, account:, email: 'legal@example.org')
    cookies['remember_user_token'] = 'from-an-earlier-password-sign-in'
    auth = OmniAuth::AuthHash.new(
      provider: 'stevensed', uid: 'u_example1',
      info: { email: 'teacher@example.org', first_name: 'Terry', last_name: 'Teacher' },
      extra: { raw_info: { 'sub' => 'u_example1', 'email_verified' => true, 'role' => 'teacher' } }
    )

    post '/auth/stevensed/callback', env: { 'omniauth.auth' => auth }

    expect(response).to redirect_to(root_path)
    expect(cookies['remember_user_token']).to be_blank

    get '/settings/profile'
    expect(response).to have_http_status(:ok)

    User.find_by!(email: 'teacher@example.org').end_all_sessions!

    get '/settings/profile'
    expect(response).to redirect_to(new_user_session_path)
  end
end
