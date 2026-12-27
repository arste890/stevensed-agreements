# frozen_string_literal: true

describe Stevensed::SisEvents do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'registrar@example.org') }
  let(:url) { 'https://sis.test/api/integrations/agreements/events' }
  let(:court_order_form) do
    stevensed_form_template(account:, author: staff, external_id: 'FRM-105-M_v5.0', roles: %w[Parent],
                            fields: [['Parent', 'text', '1. Legal name'], ['Parent', 'radio', '3. Court orders']])
  end
  let(:countersigned_form) do
    stevensed_form_template(account:, author: staff, external_id: 'FRM-103-M_v4.0', roles: %w[Parent StevensED],
                            fields: [['Parent', 'text', '1. Student legal name'],
                                     ['StevensED', 'text', 'StevensED — Printed name']])
  end
  let(:consent_form) do
    stevensed_form_template(account:, author: staff, external_id: 'FRM-108_v5.0',
                            fields: StevensedIdentityHelper::FRM108_FIELDS +
                                    [['Parent', 'radio', '9. Copies of SIS email to my child (optional)']])
  end

  around do |example|
    with_env(described_class::URL_ENV => url, described_class::SECRET_ENV => 'test-events-secret') { example.run }
  end

  before do
    court_order_form
    countersigned_form
    consent_form
  end

  def complete!(submitter, values = {})
    template = submitter.submission.template
    submitter.update!(completed_at: Time.current,
                      values: values.to_h { |name, value| [field_uuid(template, name), value] })
  end

  it 'signs the outbound event exactly as the "event POST to the SIS" vector' do
    v = sis_vector('event POST to the SIS')
    headers = described_class.headers_for(v['body'], event_id: v['event_id'], key: v['secret'],
                                                     now: Time.zone.at(v['timestamp'].to_i))

    expect(headers).to include('X-StevensED-Timestamp' => v['timestamp'], 'X-StevensED-Signature' => v['header'],
                               'X-StevensED-Event-Id' => v['event_id'])
  end

  it 'builds events with exactly the fields of the contract examples' do
    example = sis_example('event-submission-completed.json')
    submission = sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first
    complete!(submission.submitters.first, '3. Court orders' => 'There is no court order that limits either')
    submission.update!(completed_at: Time.current)

    event = described_class.build('submission.completed', submission, event_id: "agr_#{submission.id}_completed")

    expect(event.keys).to match_array(example.keys)
    expect(event['submission'].keys).to match_array(example['submission'].keys)
    expect(event['signers'].first.keys).to match_array(example['signers'].first.keys)
    expect(event).to include('schema' => 1, 'type' => 'submission.completed', 'student' => { 'sis_id' => 'S0001001' })
    expect(event['submission']).to include('form_key' => 'FRM-105-M', 'form_version' => '5.0',
                                           'id' => submission.id, 'archived_at' => nil)
    expect(event['signers'].first).to include('role' => 'Parent', 'person_id' => 'P0001')
    expect(event['id']).to match(/\Aagr_\d+_[a-z_0-9]+\z/)
  end

  it 'reports the FRM-105 court order as none or exists, never its text' do
    none, exists = Array.new(2) { sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first }
    complete!(none.submitters.first, '3. Court orders' => 'There is no court order that limits either')
    complete!(exists.submitters.first,
              '3. Court orders' => 'There is a court order (custody, parenting-time, protective')

    expect(described_class.build('submission.completed', none, event_id: 'agr_1_completed')['items'])
      .to eq('court_order' => 'none')
    event = described_class.build('submission.completed', exists, event_id: 'agr_2_completed')
    expect(event['items']).to eq('court_order' => 'exists')
    expect(event.to_json).not_to include('custody')
  end

  it 'reports FRM-108 child_copies, and nothing for other forms or other event types' do
    submission = sis_submissions(sis_request(form_key: 'FRM-108', version: '5.0', age: 10)).first
    complete!(submission.submitters.first, '9. Copies of SIS email to my child (optional)' => 'Yes')

    expect(described_class.build('submission.completed', submission, event_id: 'agr_1_completed')['items'])
      .to eq('child_copies' => true)
    expect(described_class.build('submission.expired', submission, event_id: 'agr_1_expired')['items']).to eq({})

    other = sis_submissions(sis_request(form_key: 'FRM-103-M', version: '4.0')).first
    expect(described_class.build('submission.completed', other, event_id: 'agr_2_completed')['items']).to eq({})
  end

  it 'says whether StevensED countersigned automatically or by an official' do
    submission = sis_submissions(sis_request(form_key: 'FRM-103-M', version: '4.0')).first
    office = submission.submitters.max_by(&:id)

    expect(described_class.build('submitter.completed', submission, event_id: 'agr_1_x')['submission'])
      .not_to have_key('countersigned')

    office.update!(completed_at: Time.current)
    expect(described_class.build('submitter.completed', submission, event_id: 'agr_1_x')
             .dig('submission', 'countersigned')).to eq('official')

    office.update!(metadata: office.metadata.merge(described_class::COUNTERSIGNED_KEY => 'automatic'))
    expect(described_class.build('submitter.completed', submission, event_id: 'agr_1_x')
             .dig('submission', 'countersigned')).to eq('automatic')
  end

  it 'stores each event once and queues its delivery; only for SIS submissions' do
    submission = sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first

    2.times { described_class.enqueue_expired(submission) }

    expect(StevensedSisEvent.pluck(:id)).to eq(["agr_#{submission.id}_expired"])
    expect(StevensedSisEvent.first.payload['type']).to eq('submission.expired')
    expect(StevensedSisEventJob.jobs.size).to eq(2)

    plain = create(:submission, template: court_order_form, created_by_user: staff)
    create(:submitter, submission: plain, account:, uuid: court_order_form.submitters.first['uuid'])
    expect(described_class.enqueue_expired(plain)).to be_nil
    expect(StevensedSisEvent.count).to eq(1)
  end

  it 'stores the event without sending it when the URL is unset' do
    submission = sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first

    with_env(described_class::URL_ENV => '') { described_class.enqueue_expired(submission) }

    expect(StevensedSisEvent.count).to eq(1)
    expect(StevensedSisEventJob.jobs).to be_empty
  end

  it 'raises, and keeps the stored event, when the delivery cannot be queued' do
    submission = sis_submissions(sis_request(form_key: 'FRM-105-M', version: '5.0')).first
    allow(StevensedSisEventJob).to receive(:perform_async).and_raise(RedisClient::CannotConnectError)

    expect { described_class.enqueue_expired(submission) }.to raise_error(RedisClient::CannotConnectError)
    expect(StevensedSisEvent.count).to eq(1)
  end
end
