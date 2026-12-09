# frozen_string_literal: true

# The FRM-108 version identity records comes from the template that was signed, not only from section 11's "Form
# version", which staff type (integration map F2, December 3, 2026). The SIS turns on child copies at 5.0, so "5.0"
# typed on a 4.10 packet must not count as 5.0.
describe Stevensed::IdentityEvents do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:parent_email) { 'pat@family.test' }
  let(:packet) do
    stevensed_template_from_map(account:, author: staff, map: 'First-Time-Enrollment-Under-13-M_354e6b3f.json',
                                external_id: 'First-Time-Enrollment-Under-13-M@7113db4d729a')
  end

  around do |example|
    with_env(described_class::URL_ENV => 'https://idp.test/api/v1/agreements/events',
             described_class::SECRET_ENV => 'test-shared-secret') { example.run }
  end

  def section11(version)
    { '1. Student legal name' => 'Sam Student', '1. Student date of birth' => '2016-04-03',
      '9. Your choice' => 'I consent', '11. Parent consent verified by StevensED staff on (date)' => '2026-12-02',
      '11. StevensED staff member' => 'Alec Stevens', '11. Form version' => version,
      '11. StevensED use only' => 'Video call or in person' }
  end

  def describe_packet(forms)
    prefs = packet.preferences.to_h
    sync = prefs[Stevensed::PolicySync::PREFERENCE_KEY].merge('forms' => forms)
    packet.update!(preferences: prefs.merge(Stevensed::PolicySync::PREFERENCE_KEY => sync))
  end

  def packet_event(typed)
    values = section11(typed).transform_keys { |k| "108 #{k}" }
    submission = stevensed_envelope(packet, family_email: parent_email, staff_email: staff.email, values:)
    described_class.build('envelope.completed', submission, event_id: 'x')
  end

  describe 'a packet whose forms PolicySync recorded' do
    before { describe_packet('FRM-103-M' => '7.0', 'FRM-108' => '4.10', 'FRM-105-M' => '4.0') }

    it 'reports the packet FRM-108 version, whatever section 11 says' do
      event = packet_event('5.0')

      expect(event['envelope']['form_version']).to eq('4.10')
      expect(event['facts']['section_11']).to include('template_version' => '4.10', 'form_version' => '5.0')
    end
  end

  describe 'a packet synced before its forms were recorded' do
    it 'reports section 11 as typed, with no template version' do
      event = packet_event('4.10')

      expect(event['envelope']['form_version']).to eq('4.10')
      expect(event['facts']['section_11']).to include('form_version' => '4.10')
      expect(event['facts']['section_11']).not_to have_key('template_version')
    end
  end

  describe 'the standalone FRM-108' do
    it 'reports the version in its external ID as the template version' do
      template = stevensed_form_template(account:, author: staff, external_id: 'FRM-108_v5.0',
                                         fields: StevensedIdentityHelper::FRM108_FIELDS)
      submission = stevensed_envelope(template, family_email: parent_email, staff_email: staff.email,
                                                values: section11('5'))
      event = described_class.build('envelope.completed', submission, event_id: 'y')

      expect(event['envelope']['form_version']).to eq('5.0')
      expect(event['facts']['section_11']).to include('template_version' => '5.0', 'form_version' => '5')
    end
  end
end
