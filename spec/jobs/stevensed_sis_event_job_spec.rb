# frozen_string_literal: true

RSpec.describe StevensedSisEventJob do
  let(:url) { 'https://sis.test/api/integrations/agreements/events' }
  let(:payload) { sis_example('event-submission-completed.json') }
  let!(:event) { StevensedSisEvent.create!(id: payload['id'], event_type: payload['type'], payload:) }
  let(:args) { { 'event_id' => event.id } }

  around do |example|
    with_env(Stevensed::SisEvents::URL_ENV => url, Stevensed::SisEvents::SECRET_ENV => 'test-events-secret') do
      freeze_time { example.run }
    end
  end

  it 'posts the stored body signed over "<timestamp>.<body>" and marks it delivered' do
    stub_request(:post, url).to_return(status: 200)

    described_class.new.perform(args)

    expect(WebMock).to(have_requested(:post, url).with do |req|
      ts = req.headers['X-Stevensed-Timestamp']

      req.body == JSON.generate(payload) && ts == Time.current.to_i.to_s &&
        req.headers['X-Stevensed-Event-Id'] == event.id &&
        req.headers['X-Stevensed-Signature'] ==
          Stevensed::Sis.signature('test-events-secret', Stevensed::Sis.event_message(ts, req.body))
    end)
    expect(event.reload).to have_attributes(delivered_at: Time.current, attempts: 1, last_status: '200')

    described_class.new.perform(args)
    expect(WebMock).to have_requested(:post, url).once
  end

  it 'reproduces the contract vector body byte for byte' do
    v = sis_vector('event POST to the SIS')

    expect(JSON.generate(payload)).to eq(v['body'])
  end

  [400, 401, 408, 413, 422, 429, 500, 503].each do |status|
    it "retries HTTP #{status}" do
      stub_request(:post, url).to_return(status:)

      expect { described_class.new.perform(args) }.to raise_error(described_class::DeliveryFailed)
      expect(event.reload).to have_attributes(delivered_at: nil, attempts: 1, last_status: status.to_s)
    end
  end

  it 'retries a timeout or a refused connection' do
    stub_request(:post, url).to_timeout

    expect { described_class.new.perform(args) }.to raise_error(described_class::DeliveryFailed)
    expect(event.reload.last_status).to start_with('Faraday::')
  end

  it 'sends an earlier undelivered event of the same submission first, and only of that submission' do
    prefix = event.id[/\Aagr_\d+_/]
    earlier = StevensedSisEvent.create!(id: "#{prefix}submitter_1_completed", event_type: 'submitter.completed',
                                        payload: { 'id' => 'first' }, created_at: 1.minute.ago)
    other = StevensedSisEvent.create!(id: 'agr_999999_expired', event_type: 'submission.expired',
                                      payload: { 'id' => 'other' }, created_at: 1.minute.ago)
    bodies = []
    stub_request(:post, url).to_return { |req| bodies << JSON.parse(req.body)['id'] and { status: 200 } }

    described_class.new.perform(args)

    expect(bodies).to eq(['first', payload['id']])
    expect(earlier.reload.delivered_at).to be_present
    expect(other.reload.delivered_at).to be_nil
  end

  it 'retries for about 72 hours' do
    total = (0...described_class.get_sidekiq_options['retry']).sum do |count|
      described_class.sidekiq_retry_in_block.call(count, StandardError.new)
    end

    expect(total).to be_between(72.hours.to_i, 73.hours.to_i)
  end

  it 'logs a dead letter when the retries run out' do
    allow(Rails.logger).to receive(:error)

    described_class.sidekiq_retries_exhausted_block.call({ 'args' => [args] }, described_class::DeliveryFailed.new)

    expect(Rails.logger).to have_received(:error).with(a_string_including('DEAD LETTER', event.id))
    expect(event.reload.last_status).to eq('dead_letter')
  end

  it 'sends nothing when the URL is unset' do
    with_env(Stevensed::SisEvents::URL_ENV => '') { described_class.new.perform(args) }

    expect(WebMock).not_to have_requested(:post, url)
    expect(event.reload.attempts).to eq(0)
  end
end
