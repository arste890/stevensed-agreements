# frozen_string_literal: true

describe Stevensed::Sso do
  let!(:account) { create(:account) }

  def oidc_auth(email: 'teacher@example.org', sub: 'u_example1', raw: {})
    OmniAuth::AuthHash.new(
      provider: 'stevensed', uid: sub,
      info: { email:, first_name: 'Terry', last_name: 'Teacher', name: 'Terry Teacher' },
      extra: { raw_info: { 'sub' => sub, 'email' => email, 'email_verified' => true, 'role' => 'teacher' }.merge(raw) }
    )
  end

  def link_value(user)
    user.user_configs.find_by(key: described_class::CONFIG_KEY)&.value
  end

  describe '.map_role' do
    it 'maps identity roles through the role map and the client roles' do
      expect(described_class.map_role('admin')).to eq(User::ADMIN_ROLE)
      expect(described_class.map_role('Staff')).to eq(User::EDITOR_ROLE)
      expect(described_class.map_role('teacher')).to eq(User::EDITOR_ROLE)
      expect(described_class.map_role('guardian')).to eq(User::CLIENT_ROLE)
      expect(described_class.map_role('parent')).to eq(User::CLIENT_ROLE)
    end

    it 'gives no role for an unknown or missing identity role' do
      expect(described_class.map_role('student')).to be_nil
      expect(described_class.map_role(nil)).to be_nil
    end

    it 'follows SSO_ROLE_MAP' do
      stub_const("#{described_class}::ROLE_MAP", { 'staff' => 'viewer' })

      expect(described_class.map_role('staff')).to eq(User::VIEWER_ROLE)
      expect(described_class.map_role('admin')).to be_nil
    end
  end

  describe '.find_or_create_user' do
    it 'creates a managed user with the mapped role' do
      user = described_class.find_or_create_user(oidc_auth)

      expect(user).to be_persisted
      expect(user.email).to eq('teacher@example.org')
      expect(user.role).to eq(User::EDITOR_ROLE)
      expect([user.first_name, user.last_name]).to eq(%w[Terry Teacher])
      expect(link_value(user)).to eq('provider' => 'stevensed', 'sub' => 'u_example1', 'managed' => true)
    end

    it 'matches the email case-insensitively' do
      existing = create(:user, account:, email: 'teacher@example.org', role: User::VIEWER_ROLE)

      expect(described_class.find_or_create_user(oidc_auth(email: 'Teacher@Example.org '))).to eq(existing)
    end

    it 'links a local account on its first SSO sign-in and keeps its role (break-glass)' do
      local = create(:user, account:, email: 'teacher@example.org', role: User::ADMIN_ROLE)

      user = described_class.find_or_create_user(oidc_auth)

      expect(user).to eq(local)
      expect(user.reload.role).to eq(User::ADMIN_ROLE)
      expect(link_value(user)).to include('sub' => 'u_example1', 'managed' => false)

      described_class.find_or_create_user(oidc_auth(raw: { 'role' => 'guardian' }))

      expect(user.reload.role).to eq(User::ADMIN_ROLE)
    end

    it 'updates the role of a managed user on every sign-in' do
      user = described_class.find_or_create_user(oidc_auth)

      described_class.find_or_create_user(oidc_auth(raw: { 'role' => 'admin' }))

      expect(user.reload.role).to eq(User::ADMIN_ROLE)
      expect(link_value(user)['managed']).to be(true)
    end

    it 'refuses an archived user' do
      create(:user, account:, email: 'teacher@example.org', archived_at: Time.current)

      expect { described_class.find_or_create_user(oidc_auth) }
        .to raise_error(described_class::Error, 'Your account is not active.')
    end

    it 'refuses a person whose identity role has no Agreements role' do
      expect { described_class.find_or_create_user(oidc_auth(raw: { 'role' => 'student' })) }
        .to raise_error(described_class::Error, 'Your account does not have access to this service.')
      expect(User.count).to eq(0)
    end

    it 'refuses an account without an email address' do
      expect { described_class.find_or_create_user(oidc_auth(email: '')) }
        .to raise_error(described_class::Error, 'Your account has no email address.')
    end

    it 'refuses an email address identity marks unverified' do
      expect { described_class.find_or_create_user(oidc_auth(raw: { 'email_verified' => false })) }
        .to raise_error(described_class::Error, 'Your email address is not verified.')
    end

    it 'treats a missing email_verified claim as not verified' do
      auth = oidc_auth
      auth.extra.raw_info.delete('email_verified')

      expect { described_class.find_or_create_user(auth) }
        .to raise_error(described_class::Error, 'Your email address is not verified.')
    end

    it 'accepts a SAML assertion, which has no email_verified claim, with its role attribute' do
      response = instance_double(OneLogin::RubySaml::Response,
                                 attributes: OneLogin::RubySaml::Attributes.new('role' => ['staff']))
      auth = OmniAuth::AuthHash.new(provider: 'saml', uid: 'teacher@example.org',
                                    info: { email: 'teacher@example.org', name: 'Terry Teacher' },
                                    extra: { raw_info: {}, response_object: response })

      user = described_class.find_or_create_user(auth)

      expect(user.role).to eq(User::EDITOR_ROLE)
      expect(link_value(user)).to include('provider' => 'saml', 'managed' => true)
    end

    it 'refuses everyone before the service is set up' do
      account.destroy!

      expect { described_class.find_or_create_user(oidc_auth) }
        .to raise_error(described_class::Error, 'This service is not set up yet.')
    end
  end

  describe '.entitlement_role' do
    it 'gives the strongest Agreements entitlement' do
      expect(described_class.entitlement_role(%w[client viewer])).to eq(User::VIEWER_ROLE)
      expect(described_class.entitlement_role(%w[client admin editor])).to eq(User::ADMIN_ROLE)
      expect(described_class.entitlement_role(%w[editor])).to eq(User::EDITOR_ROLE)
      expect(described_class.entitlement_role(%w[client])).to eq(User::CLIENT_ROLE)
    end

    it 'gives no role for an empty claim, unknown keys only, or a claim that is not an array' do
      expect(described_class.entitlement_role([])).to be_nil
      expect(described_class.entitlement_role(%w[registrar staff])).to be_nil
      expect(described_class.entitlement_role('admin')).to be_nil
      expect(described_class.entitlement_role(nil)).to be_nil
    end
  end

  describe 'entitlements from identity (RBAC_CLAIMS)' do
    around { |example| with_env('STEVENSED_ROLE_SOURCE' => 'identity') { example.run } }

    it 'ignores the claim and uses the role map while the switch is off' do
      with_env('STEVENSED_ROLE_SOURCE' => nil) do
        user = described_class.find_or_create_user(oidc_auth(raw: { 'role' => 'teacher', 'entitlements' => [] }))

        expect(user.role).to eq(User::EDITOR_ROLE)
      end
    end

    it 'uses the role map when the switch is on but identity sends no claim' do
      expect(described_class.find_or_create_user(oidc_auth(raw: { 'role' => 'teacher' })).role)
        .to eq(User::EDITOR_ROLE)
    end

    it 'prefers the entitlements claim over the identity role' do
      user = described_class.find_or_create_user(oidc_auth(raw: { 'role' => 'admin', 'entitlements' => ['viewer'] }))

      expect(user.role).to eq(User::VIEWER_ROLE)
    end

    it 'gives every key of a President or Administrator the strongest role' do
      raw = { 'role' => 'staff', 'entitlements' => %w[admin client editor viewer] }

      expect(described_class.find_or_create_user(oidc_auth(raw:)).role).to eq(User::ADMIN_ROLE)
    end

    it 'refuses a person identity gives no Agreements entitlement, whatever their role' do
      [[], %w[registrar]].each do |entitlements|
        expect do
          described_class.find_or_create_user(oidc_auth(raw: { 'role' => 'admin', 'entitlements' => entitlements }))
        end
          .to raise_error(described_class::Error, 'Your account does not have access to this service.')
      end

      expect(User.count).to eq(0)
    end

    it 'refuses a linked local account too when identity gives it no entitlement' do
      create(:user, account:, email: 'teacher@example.org', role: User::ADMIN_ROLE)
      described_class.find_or_create_user(oidc_auth)

      expect { described_class.find_or_create_user(oidc_auth(raw: { 'entitlements' => [] })) }
        .to raise_error(described_class::Error, 'Your account does not have access to this service.')
    end

    it 'updates a managed user from the entitlements and leaves a local account its role' do
      managed = described_class.find_or_create_user(oidc_auth)
      local = create(:user, account:, email: 'admin@example.org', role: User::ADMIN_ROLE)

      described_class.find_or_create_user(oidc_auth(raw: { 'entitlements' => ['client'] }))
      described_class.find_or_create_user(oidc_auth(email: 'admin@example.org', sub: 'u_example9',
                                                    raw: { 'entitlements' => ['viewer'] }))

      expect(managed.reload.role).to eq(User::CLIENT_ROLE)
      expect(local.reload.role).to eq(User::ADMIN_ROLE)
    end
  end

  describe 'matching by the identity account id' do
    it 'links on the first sign-in and finds the user by sub after an email change at identity' do
      user = described_class.find_or_create_user(oidc_auth)

      again = described_class.find_or_create_user(oidc_auth(email: 'terry.teacher@example.org'))

      expect(again).to eq(user)
      expect(user.reload.email).to eq('terry.teacher@example.org')
      expect(User.count).to eq(1)
    end

    it 'keeps the email address of a managed user when the new one belongs to someone else here' do
      user = described_class.find_or_create_user(oidc_auth)
      create(:user, account:, email: 'taken@example.org')

      expect(described_class.find_or_create_user(oidc_auth(email: 'taken@example.org'))).to eq(user)
      expect(user.reload.email).to eq('teacher@example.org')
    end

    it 'does not change the email address of a local account' do
      local = create(:user, account:, email: 'teacher@example.org', role: User::ADMIN_ROLE)
      described_class.find_or_create_user(oidc_auth)

      described_class.find_or_create_user(oidc_auth(email: 'terry.teacher@example.org'))

      expect(local.reload.email).to eq('teacher@example.org')
    end

    it 'refuses an email match already linked to another identity account' do
      described_class.find_or_create_user(oidc_auth(sub: 'u_example1'))

      expect { described_class.find_or_create_user(oidc_auth(sub: 'u_example2')) }
        .to raise_error(described_class::Error, /belongs to another account/)
    end

    it 'does not confuse a sub that is a prefix of another' do
      first = described_class.find_or_create_user(oidc_auth(sub: 'u_1'))
      second = described_class.find_or_create_user(oidc_auth(email: 'other@example.org', sub: 'u_12'))

      expect(second).not_to eq(first)
      expect(described_class.link_for('stevensed', 'u_1').user).to eq(first)
      expect(described_class.link_for('saml', 'u_1')).to be_nil
    end

    it 'keeps other values stored on the link' do
      user = described_class.find_or_create_user(oidc_auth)
      link = user.user_configs.find_by(key: described_class::CONFIG_KEY)
      link.update!(value: link.value.merge('note' => 'kept'))

      described_class.find_or_create_user(oidc_auth)

      expect(link_value(user)).to include('note' => 'kept', 'managed' => true)
    end
  end

  describe '.mark_session! and .session_for' do
    it 'records an auth.stevensed.org sign-in with the acr claim and ignores other providers' do
      user = create(:user, account:)
      session = {}
      id_token = "x.#{Base64.urlsafe_encode64({ acr: 'urn:stevensed:mfa' }.to_json, padding: false)}.y"
      auth = OmniAuth::AuthHash.new(provider: 'stevensed', credentials: { id_token: })

      described_class.mark_session!(session, user, auth)

      expect(described_class.session_for(session, user)).to include('user_id' => user.id, 'acr' => 'urn:stevensed:mfa')
      expect(described_class.session_for(session, create(:user, account:))).to be_nil

      described_class.mark_session!(session, user, OmniAuth::AuthHash.new(provider: 'saml'))

      expect(described_class.session_for(session, user)).to be_nil
    end
  end
end
