# frozen_string_literal: true

# FRM-108 in the January 2027 release (Policy Library #42 at 7733bc5): the standalone FRM-108 5.0, and FRM-108 inside
# the First-Time Enrollment, Student Under 13 envelopes, whose fields carry a "108 " prefix. Field maps are the real
# ones (spec/fixtures/stevensed).
describe Stevensed::IdentityEvents do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:parent_email) { 'pat@family.test' }
  let(:standalone) do
    stevensed_template_from_map(account:, author: staff, map: 'FRM-108_v5.0.json', external_id: 'FRM-108_v5.0')
  end
  let(:envelope_current) do
    stevensed_template_from_map(account:, author: staff, map: 'First-Time-Enrollment-Under-13-M_35e55615.json',
                                external_id: 'First-Time-Enrollment-Under-13-M@b0e55c087861')
  end
  let(:envelope_previous) do
    stevensed_template_from_map(account:, author: staff, map: 'First-Time-Enrollment-Under-13-M_354e6b3f.json',
                                external_id: 'First-Time-Enrollment-Under-13-M@7113db4d729a')
  end

  around do |example|
    with_env(described_class::URL_ENV => 'https://idp.test/api/v1/agreements/events',
             described_class::SECRET_ENV => 'test-shared-secret') { example.run }
  end

  def prefixed(values, prefix)
    values.transform_keys { |k| "#{prefix}#{k}" }
  end

  def base_values(method:, version:)
    { '1. Student legal name' => 'Sam Student', '1. Student date of birth' => '2016-04-03',
      '1. Parent/guardian full name' => 'Pat Parent', '1. Parent/guardian email on file' => parent_email,
      '11. Parent consent verified by StevensED staff on (date)' => '2026-12-02',
      '11. StevensED staff member' => 'Alec Stevens', '11. Form version' => version,
      '11. StevensED use only' => method }
  end

  describe 'the field patterns' do
    it 'match exactly one field in each January map, with or without the 108 prefix' do
      { standalone => true, envelope_current => true, envelope_previous => false }.each do |template, has_copies|
        names = template.fields.pluck('name')

        described_class::FRM108_FIELDS.each do |key, re|
          expected = key == :child_copies && !has_copies ? 0 : 1
          expect(names.count { |n| n.strip.match?(re) }).to eq(expected), "#{template.external_id} #{key}"
        end
      end
    end

    it 'do not match another form inside the envelope' do
      others = envelope_current.fields.pluck('name').grep_v(/\A108\s/)

      described_class::FRM108_FIELDS.each_value { |re| expect(others.grep(re)).to be_empty }
    end
  end

  describe 'the standalone FRM-108 5.0' do
    def complete(copies)
      values = base_values(method: 'In person', version: '5.0')
               .merge('9. Your Choice' => 'I consent', '9. Copies of SIS email to my child (optional)' => copies)
      stevensed_envelope(standalone, family_email: parent_email, staff_email: staff.email, values:)
    end

    it 'reports consent, section 11 and child_copies true only for an explicit Yes' do
      event = described_class.build('envelope.completed', complete('Yes'), event_id: 'x')

      expect(event['envelope']).to include('form' => 'FRM-108', 'form_key' => 'FRM-108', 'form_version' => '5.0')
      expect(event['facts']).to include('choice' => 'consent', 'child_copies' => true, 'section_11_complete' => true,
                                        'student_birth_date' => '2016-04-03')
      expect(event['facts']['section_11']).to include('method' => 'in_person', 'form_version' => '5.0')
      expect(described_class.build('envelope.completed', complete('No'), event_id: 'y')['facts']['child_copies'])
        .to be(false)
      loose = described_class.build('envelope.completed', complete('yes please'), event_id: 'z')
      expect(loose['facts']['child_copies']).to be(false)
    end
  end

  describe 'FRM-108 inside the Under 13 envelope (5.0, from January 1, 2027)' do
    let(:values) do
      prefixed(base_values(method: 'Video call', version: '5.0')
        .merge('9. Your Choice' => 'I consent', '9. Copies of SIS email to my child (optional)' => 'Yes'), '108 ')
    end
    let(:submission) do
      stevensed_envelope(envelope_current, family_email: parent_email, staff_email: staff.email, values:,
                                           metadata: { 'stevensed_student_id' => 'u_kid' })
    end

    it 'is sent to identity on completion' do
      expect { described_class.enqueue_completed(submission) }.to change(StevensedIdentityEventJob.jobs, :size).by(1)
    end

    it 'is reported as FRM-108 with the section 11 facts and child_copies' do
      event = described_class.build('envelope.completed', submission, event_id: "agr_#{submission.id}_completed")

      expect(event['envelope']).to include('form' => 'FRM-108', 'form_key' => 'FRM-108', 'form_version' => '5.0',
                                           'title' => 'First-Time Enrollment, Student Under 13')
      expect(event['links']).to include('student_id' => 'u_kid')
      expect(event['facts']).to include('student_name' => 'Sam Student', 'parent_email' => parent_email,
                                        'choice' => 'consent', 'child_copies' => true, 'section_11_complete' => true)
      expect(event['facts']['section_11']).to include('method' => 'video', 'staff' => 'Alec Stevens')
    end
  end

  describe 'FRM-108 4.10 inside the Under 13 envelope (in effect since November 27, 2026)' do
    let(:submission) do
      values = prefixed(base_values(method: 'Video call or in person', version: '4.10')
        .merge('9. Your choice' => 'I consent'), '108 ')
      stevensed_envelope(envelope_previous, family_email: parent_email, staff_email: staff.email, values:)
    end

    it 'is reported as FRM-108, in person, without child_copies' do
      event = described_class.build('envelope.completed', submission, event_id: 'x')

      expect(described_class.relevant?(submission)).to be(true)
      expect(event['envelope']).to include('form' => 'FRM-108', 'form_version' => '4.10')
      expect(event['facts']).to include('choice' => 'consent', 'section_11_complete' => true)
      expect(event['facts']['section_11']).to include('method' => 'in_person')
      expect(event['facts']).not_to have_key('child_copies')
    end
  end

  describe 'an envelope without FRM-108, FRM-103 or FRM-105' do
    it 'is not sent' do
      template = stevensed_form_template(account:, author: staff, external_id: 'FRM-201-M_v6.0',
                                         fields: [['Parent', 'text', '201 1. Student legal name']])
      template.update!(external_id: 'Annual-Renewal-M@f822ee16aaaa')
      submission = stevensed_envelope(template, family_email: parent_email, staff_email: staff.email)

      expect(described_class.relevant?(submission)).to be(false)
      expect { described_class.enqueue_completed(submission) }.not_to change(StevensedIdentityEventJob.jobs, :size)
    end
  end

  describe '.managed_external_ids' do
    it 'lists envelopes holding FRM-108 for the reconcile' do
      ids = [envelope_current, standalone].map(&:external_id)

      expect(described_class.managed_external_ids).to include(*ids)
    end
  end
end
