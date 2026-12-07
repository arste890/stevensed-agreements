# frozen_string_literal: true

describe Ability do
  let(:account) { create(:account) }

  it 'gives an administrator and an API integration user full access' do
    [User::ADMIN_ROLE, 'integration'].each do |role|
      ability = described_class.new(build(:user, account:, role:))

      expect(ability.can?(:manage, account)).to be(true)
      expect(ability.can?(:manage, User.new(account:))).to be(true)
    end
  end

  it 'gives an editor, a viewer, and a client their own limited access' do
    expect(described_class.new(build(:user, account:, role: User::EDITOR_ROLE)).can?(:manage, account)).to be(false)
    expect(described_class.new(build(:user, account:, role: User::VIEWER_ROLE)).can?(:read, account)).to be(true)
    expect(described_class.new(build(:user, account:, role: User::CLIENT_ROLE)).can?(:read, account)).to be(false)
  end

  it 'gives an unknown role no abilities at all' do
    ability = described_class.new(build(:user, account:, role: 'superuser'))

    expect(ability.can?(:read, account)).to be(false)
    expect(ability.can?(:manage, User.new(account:))).to be(false)
    expect(ability.can?(:read, Template.new(account:))).to be(false)
  end
end
