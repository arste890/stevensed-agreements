# frozen_string_literal: true

# StevensED: the suite Apps menu from the identity service sits in the header for signed-in people, the account menu
# links to Account and security there, and the Content-Security-Policy allows that script and its one request.
describe 'Suite Apps menu' do
  let(:account) { create(:account) }
  let!(:user) { create(:user, account:, email: 'robin@example.org', password: 'strong_password') }

  before do
    sign_in(user)
    get '/'
    follow_redirect! while response.redirect?
  end

  it 'loads the menu from the identity service, showing only the Apps menu' do
    expect(response.body).to include('data-suite-menu data-parts="apps"')
    expect(response.body).to include(%(src="#{Stevensed::IDENTITY_ISSUER}/suite-menu.js"))
  end

  it 'links the account menu to Account and security' do
    expect(response.body).to include(%(href="#{Stevensed::IDENTITY_ISSUER}/account#security-h"))
    expect(response.body).to include('Account and security')
  end

  it 'allows the script and its request, and nothing else from other sites' do
    csp = response.headers['Content-Security-Policy'].to_s
    directives = csp.split(';').map(&:split).to_h { |d| [d.first, d.drop(1)] }
    expect(directives['script-src']).to include("'self'", Stevensed::IDENTITY_ISSUER)
    expect(directives['connect-src']).to eq(["'self'", Stevensed::IDENTITY_ISSUER])
  end
end
