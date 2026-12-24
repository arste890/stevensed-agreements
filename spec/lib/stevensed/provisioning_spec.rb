# frozen_string_literal: true

describe Stevensed::Provisioning do
  let(:contract) { JSON.parse(Rails.root.join('spec/fixtures/stevensed/identity/rbac-provisioning-v1.json').read) }
  let(:vector) { contract.fetch('signature_test_vector') }
  let!(:account) { create(:account) }

  describe 'the contract signature test vector' do
    it 'computes the signature identity sends' do
      expect(described_class.signature(vector['timestamp'], vector['body'], key: vector['secret']))
        .to eq(vector['signature'])
    end

    it 'verifies it within 300 seconds of the timestamp and refuses it outside' do
      at = Time.zone.at(vector['timestamp'].to_i)
      args = [vector['timestamp'], vector['signature'], vector['body']]

      expect(described_class.verify!(*args, key: vector['secret'], now: at + 300)).to be(true)
      expect { described_class.verify!(*args, key: vector['secret'], now: at + 301) }
        .to raise_error(described_class::Invalid, /timestamp/)
      expect { described_class.verify!(*args, key: 'another-secret', now: at) }
        .to raise_error(described_class::Invalid, /signature/)
      expect { described_class.verify!(*args[0, 2], "#{vector['body']} ", key: vector['secret'], now: at) }
        .to raise_error(described_class::Invalid, /signature/)
      expect { described_class.verify!(*args, key: nil, now: at) }.to raise_error(described_class::Invalid)
    end

    it 'refuses the vector body, which is for the SIS' do
      expect { described_class.parse!(vector['body']) }
        .to raise_error(described_class::Invalid, 'app is not agreements')
    end
  end

  describe '.parse!' do
    it 'accepts the contract examples for Agreements' do
      expect(described_class.parse!(contract.dig('examples', 'agreements').to_json)['entitlements']).to eq(['editor'])
      expect(described_class.parse!(contract.dig('examples', 'agreements, a leaver').to_json)['left']).to be(true)
    end

    it 'refuses a body that is not a complete state' do
      state = contract.dig('examples', 'agreements')

      ['not json', '[]', state.merge('sub' => '').to_json, state.merge('version' => '1').to_json,
       state.merge('status' => 'gone').to_json, state.except('entitlements').to_json].each do |body|
        expect { described_class.parse!(body) }.to raise_error(described_class::Invalid)
      end
    end
  end

  describe '.apply' do
    def managed_user(sub: 'u_example1', role: User::VIEWER_ROLE, managed: true, **attrs)
      user = create(:user, account:, role:, **attrs)
      user.user_configs.create!(key: Stevensed::Sso::CONFIG_KEY,
                                value: { 'provider' => 'stevensed', 'sub' => sub, 'managed' => managed })
      user
    end

    def state(**changes)
      { 'app' => 'agreements', 'sub' => 'u_example1', 'version' => 1_796_342_400, 'issued_at' => 1_796_342_460,
        'status' => 'active', 'left' => false, 'email' => 'registrar@example.org', 'name' => 'Example Registrar',
        'roles' => ['registrar'], 'entitlements' => ['editor'] }.merge(changes.transform_keys(&:to_s))
    end

    def link(user)
      user.user_configs.find_by(key: Stevensed::Sso::CONFIG_KEY).value
    end

    it 'sets the role of a managed user from the entitlements and records the version' do
      user = managed_user

      expect(described_class.apply(state)).to eq(:applied)
      expect(user.reload.role).to eq(User::EDITOR_ROLE)
      expect(link(user)['provisioning_version']).to eq(1_796_342_400)
    end

    it 'applies an equal version again and ignores an older one' do
      user = managed_user
      described_class.apply(state)

      expect(described_class.apply(state(entitlements: ['admin']))).to eq(:applied)
      expect(user.reload.role).to eq(User::ADMIN_ROLE)

      expect(described_class.apply(state(version: 1_796_342_399, entitlements: ['client']))).to eq(:older)
      expect(user.reload.role).to eq(User::ADMIN_ROLE)
    end

    it 'archives the user and ends every session when entitlements are empty, the account is disabled, or left' do
      [state(entitlements: []), state(status: 'disabled'), state(left: true)].each_with_index do |s, i|
        user = managed_user(sub: "u_leaver#{i}", email: "leaver#{i}@example.org")

        expect(described_class.apply(s.merge('sub' => "u_leaver#{i}"))).to eq(:applied)
        expect(user.reload.archived_at).to be_present
        expect(user.role).to eq(User::VIEWER_ROLE)
        expect(user.stevensed_session_version).to eq(1)
        expect(link(user)['archived_by']).to eq('provisioning')
      end
    end

    it 'restores a user it archived when an entitlement returns' do
      user = managed_user
      described_class.apply(state(entitlements: []))

      described_class.apply(state(version: 1_796_342_500, entitlements: ['client']))

      expect(user.reload.archived_at).to be_nil
      expect(user.role).to eq(User::CLIENT_ROLE)
      expect(link(user)).not_to have_key('archived_by')
    end

    it 'does not restore a user an administrator archived' do
      user = managed_user(archived_at: 1.day.ago)

      described_class.apply(state)

      expect(user.reload.archived_at).to be_present
    end

    it 'leaves a local account alone and ignores an unknown person' do
      local = managed_user(role: User::ADMIN_ROLE, managed: false)

      expect(described_class.apply(state(entitlements: []))).to eq(:unmanaged)
      expect(local.reload).to have_attributes(role: User::ADMIN_ROLE, archived_at: nil)

      expect(described_class.apply(state(sub: 'u_nobody'))).to eq(:unknown)
      expect(User.count).to eq(1)
    end
  end
end
