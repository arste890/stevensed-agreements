# frozen_string_literal: true

# Identity answers "known_adult" for a student (18 or older in Utah's date, on evidence the student did not supply
# alone). Its own tests cover ages and birthdays; these cover what Agreements does with each answer.
describe 'StevensED student sign-in' do
  let!(:account) { create(:account) }
  let!(:author) { create(:user, account:, role: User::ADMIN_ROLE, email: 'office@example.org') }
  let(:student) { { email: 'sam@example.org', sub: 'u_sam', role: 'student' } }
  let(:user) { User.find_by(email: 'sam@example.org') }

  def signed_form(email)
    template = create(:template, account:, author:, only_field_types: %w[text])
    submission = create(:submission, template:, created_by_user: author, source: 'invite')
    submitter = create(:submitter, submission:, uuid: template.submitters.first['uuid'], email:, name: email,
                                   completed_at: 1.day.ago)
    submitter.documents.attach(io: StringIO.new('%PDF-1.4 signed'), filename: 'agreement.pdf')
    submitter
  end

  def expect_refused
    expect(response).to have_http_status(:forbidden)
    expect(response.body).to include('You can’t sign in to Agreements with this student account yet',
                                     'mailto:legal@stevensed.org')
    expect(response.headers).to include('X-Frame-Options' => 'DENY')
    expect(response.headers['Content-Security-Policy']).to include("frame-ancestors 'none'")
    get my_agreements_path
    expect(response).to redirect_to(new_user_session_path)
  end

  it 'gives an adult student their own forms and nothing else' do
    own = signed_form('sam@example.org')
    other = signed_form('parent@example.org')

    stevensed_sign_in(**student, known_adult: true)

    expect(response).to redirect_to(my_agreements_path)
    expect(user.role).to eq(User::CLIENT_ROLE)
    follow_redirect!
    expect(response.body).to include(my_agreement_path(own.id))
    expect(response.body).not_to include(my_agreement_path(other.id))
    get my_agreement_path(other.id)
    expect(response).to have_http_status(:not_found)
    get submission_path(other.submission)
    expect(response).not_to have_http_status(:ok)
    get templates_path
    expect(response).not_to have_http_status(:ok)
  end

  # Only the JSON value true is a yes.
  [false, nil, 'true', 'yes', 1].each do |answer|
    it "refuses a student when identity answers #{answer.inspect}" do
      stevensed_sign_in(**student, known_adult: answer)

      expect(user).to be_nil
      expect_refused
    end
  end

  it 'refuses a student when identity sends no answer, even if the role settings list students' do
    stub_const('Stevensed::Sso::CLIENT_ROLES', %w[parent student])
    stevensed_sign_in(**student)

    expect(user).to be_nil
    expect_refused
  end

  it 'offers a way to sign out at identity, so a parent can sign in on the same device' do
    stevensed_sign_in(**student)

    expect(response.body).to include('/logout?', 'id_token_hint=header.e30.signature',
                                     'Signed in to StevensED as sam@example.org.')
  end

  it 'asks again at every sign-in, and a refusal ends the open session' do
    stevensed_sign_in(**student, known_adult: true)
    get my_agreements_path
    expect(response).to have_http_status(:ok)

    stevensed_sign_in(**student, known_adult: false)
    expect_refused

    stevensed_sign_in(**student, known_adult: true)
    expect(response).to redirect_to(my_agreements_path)
  end

  it 'ends the open session on any other refusal too' do
    stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat', role: 'parent')
    stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat', role: 'applicant')

    expect(session.to_hash).not_to include(Stevensed::Sso::SESSION_KEY, 'stevensed_id_token')
    get my_agreements_path
    expect(response).to redirect_to(new_user_session_path)
  end

  it 'does not end the session of another account' do
    stevensed_sign_in(email: 'parent@example.org', sub: 'u_parent', role: 'parent')
    stevensed_sign_in(**student)
    expect(response).to have_http_status(:forbidden)

    get my_agreements_path
    expect(response).to have_http_status(:ok)
  end

  it 'never asks a parent or staff member, who may also be a student' do
    { 'parent' => User::CLIENT_ROLE, 'teacher' => User::EDITOR_ROLE, 'staff' => User::EDITOR_ROLE }.each do |role, own|
      stevensed_sign_in(**student, role:, known_adult: false)

      expect(response).to have_http_status(:found)
      expect(user.reload.role).to eq(own)
    end
  end

  it 'follows a role that changes between sign-ins' do
    stevensed_sign_in(**student, role: 'staff')
    expect(user.role).to eq(User::EDITOR_ROLE)

    stevensed_sign_in(**student)
    expect_refused

    stevensed_sign_in(**student, known_adult: true)
    expect(user.reload.role).to eq(User::CLIENT_ROLE)

    stevensed_sign_in(**student, role: 'parent')
    expect(response).to redirect_to(my_agreements_path)
  end
end
