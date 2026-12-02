# frozen_string_literal: true

# FRM-103 and FRM-105 inside the First-Time Enrollment and Annual Renewal envelopes (Policy Library packets), with the
# real field maps from Policy Library #42 at 7733bc5 (spec/fixtures/stevensed).
describe Stevensed::IdentityEvents do
  let(:account) { create(:account) }
  let(:agreeing) do
    { '103 1. Student legal name' => 'Sam Student', '103 1. Student date of birth' => '2011-05-06',
      '105 1. Legal name' => 'Sam Student', '105 1. Date of birth' => '2011-05-06' }
  end
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:minor) do
    stevensed_template_from_map(account:, author: staff, map: 'First-Time-Enrollment-M_4de77893.json',
                                external_id: 'First-Time-Enrollment-M@4de77893aaaa')
  end
  let(:adult) do
    stevensed_template_from_map(account:, author: staff, map: 'First-Time-Enrollment-A_ca4f5148.json',
                                external_id: 'First-Time-Enrollment-A@ca4f5148aaaa')
  end
  let(:renewal) do
    stevensed_template_from_map(account:, author: staff, map: 'Annual-Renewal-M_f822ee16.json',
                                external_id: 'Annual-Renewal-M@f822ee16aaaa')
  end
  let(:under13) do
    stevensed_template_from_map(account:, author: staff, map: 'First-Time-Enrollment-Under-13-M_35e55615.json',
                                external_id: 'First-Time-Enrollment-Under-13-M@b0e55c087861')
  end

  around do |example|
    with_env(described_class::URL_ENV => 'https://idp.test/api/v1/agreements/events',
             described_class::SECRET_ENV => 'test-shared-secret') { example.run }
  end

  def complete(template, values)
    stevensed_envelope(template, family_email: 'pat@family.test', staff_email: staff.email, values:)
  end

  def event_for(submission)
    described_class.build('envelope.completed', submission, event_id: "agr_#{submission.id}_completed")
  end

  it 'reports a First-Time Enrollment (Minor Student) envelope as FRM-103-M with the date of birth' do
    submission = complete(minor, agreeing)
    event = event_for(submission)

    expect(event['envelope']).to include('form' => 'FRM-103', 'form_key' => 'FRM-103-M',
                                         'title' => 'First-Time Enrollment (Minor Student)')
    expect(event['envelope']).not_to have_key('form_version')
    expect(event['envelope']['contains'])
      .to eq(%w[FRM-102 FRM-103 FRM-104 FRM-105 FRM-106 FRM-107 FRM-201])
    expect(event['facts']).to eq('student_name' => 'Sam Student', 'birth_date' => '2011-05-06', 'birth_year' => 2011)
    expect { described_class.enqueue_completed(submission) }.to change(StevensedIdentityEventJob.jobs, :size).by(1)
  end

  it 'reports an adult envelope as FRM-103-A, so identity can match the student who signed' do
    event = event_for(complete(adult, agreeing))

    expect(event['envelope']).to include('form' => 'FRM-103', 'form_key' => 'FRM-103-A')
    expect(event['facts']).to include('birth_date' => '2011-05-06')
  end

  it 'reports an Annual Renewal envelope as FRM-105-M from FRM-105 alone' do
    event = event_for(complete(renewal, '105 1. Legal name' => 'Sam Student', '105 1. Date of birth' => '2011-05-06'))

    expect(event['envelope']).to include('form' => 'FRM-105', 'form_key' => 'FRM-105-M',
                                         'contains' => %w[FRM-105 FRM-106 FRM-107])
    expect(event['facts']).to eq('student_name' => 'Sam Student', 'birth_date' => '2011-05-06', 'birth_year' => 2011)
  end

  it 'sends both dates as a discrepancy, and no date, when FRM-103 and FRM-105 disagree' do
    event = event_for(complete(minor, agreeing.merge('105 1. Date of birth' => '2011-06-05')))

    expect(event['facts']).to eq('student_name' => 'Sam Student',
                                 'birth_date_discrepancy' => { 'FRM-103' => '2011-05-06', 'FRM-105' => '2011-06-05' })
  end

  it 'uses the one date given when only one of the two forms has it' do
    event = event_for(complete(minor, agreeing.except('105 1. Date of birth')))

    expect(event['facts']).to include('birth_date' => '2011-05-06')
    expect(event['facts']).not_to have_key('birth_date_discrepancy')
  end

  it 'keeps the Under 13 envelope as FRM-108, without the FRM-103 or FRM-105 date of birth' do
    event = event_for(complete(under13, agreeing.merge('108 9. Your Choice' => 'I consent')))

    expect(event['envelope']).to include('form' => 'FRM-108', 'form_key' => 'FRM-108')
    expect(event['envelope']['contains']).to include('FRM-103', 'FRM-105', 'FRM-108')
    expect(event['facts']).not_to have_key('birth_date')
    expect(event['facts']).not_to have_key('birth_date_discrepancy')
  end

  it 'leaves contains out for a standalone form' do
    form = stevensed_template_from_map(account:, author: staff, map: 'FRM-108_v5.0.json', external_id: 'FRM-108_v5.0')

    expect(event_for(complete(form, {}))['envelope']).not_to have_key('contains')
  end

  it 'reports an envelope on an earlier uploaded packet template (before the November 26, 2026 sync)' do
    legacy = stevensed_template_from_map(account:, author: staff, map: 'First-Time-Enrollment-A_ca4f5148.json',
                                         external_id: 'First-Time-Enrollment-A@ca4f5148bbbb')
    legacy.update!(external_id: 'first-time-enrollment-a-2026-10-01')
    event = event_for(complete(legacy, agreeing))

    expect(event['envelope']).to include('form' => 'FRM-103', 'form_key' => 'FRM-103-A')
    expect(described_class.managed_external_ids).to include('first-time-enrollment-a-2026-10-01')
  end

  it 'lists the envelopes for the reconcile' do
    ids = [minor, adult, renewal, under13].map(&:external_id)

    expect(described_class.managed_external_ids).to include(*ids)
  end
end
