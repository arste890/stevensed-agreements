# frozen_string_literal: true

describe Stevensed::EncryptionRotation do
  let(:account) { create(:account) }
  let(:user) { create(:user, account:) }

  it 're-encrypts every encrypted row and reads each one back, reporting counts only' do
    create(:encrypted_config, account:, key: 'action_mailer_smtp', value: { 'password' => 'not-shown' })
    token = user.access_token

    expect(described_class.reencrypt!).to include('EncryptedConfig' => be >= 1, 'AccessToken' => be >= 1)

    result = described_class.verify

    expect(result['EncryptedConfig']).to include('failed' => [])
    expect(result['AccessToken']).to include('failed' => [])
    expect(result['access_token_lookup']['found_by_value']).to eq(result['access_token_lookup']['tokens'])
    expect(AccessToken.find_by(sha256: Digest::SHA256.hexdigest(token.reload.token))).to eq(token)
    expect(result.to_json).not_to include('not-shown', token.token)
  end
end
