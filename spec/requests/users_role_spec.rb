# frozen_string_literal: true

describe 'Creating users with a role' do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account:, role: User::ADMIN_ROLE) }

  before { sign_in(admin) }

  def create_user(role)
    user = { first_name: 'Vera', last_name: 'Viewer', email: 'vera@example.org' }
    user[:role] = role if role

    post '/users', params: { user: }, as: :turbo_stream
  end

  it 'creates a user with a valid role' do
    create_user(User::VIEWER_ROLE)

    expect(User.find_by!(email: 'vera@example.org').role).to eq(User::VIEWER_ROLE)
  end

  it 'refuses an invalid role instead of making the user an administrator' do
    create_user('superuser')

    expect(response).to have_http_status(:unprocessable_content)
    expect(User.find_by(email: 'vera@example.org')).to be_nil
  end

  it 'refuses a missing role' do
    create_user(nil)

    expect(response).to have_http_status(:unprocessable_content)
    expect(User.find_by(email: 'vera@example.org')).to be_nil
  end

  it 'does not restore an archived user as an administrator with an invalid role' do
    archived = create(:user, account:, email: 'vera@example.org', role: User::VIEWER_ROLE, archived_at: Time.current)

    create_user('superuser')

    expect(response).to have_http_status(:unprocessable_content)
    expect(archived.reload).to have_attributes(role: User::VIEWER_ROLE, archived_at: be_present)
  end
end
