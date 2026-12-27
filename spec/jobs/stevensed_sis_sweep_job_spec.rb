# frozen_string_literal: true

RSpec.describe StevensedSisSweepJob do
  before { described_class.instance_variable_set(:@last_beat, nil) }

  it 'is queued by the heartbeat of the Sidekiq that runs inside the web server, once every five minutes' do
    config = Sidekiq::Config.new
    Sidekiq.instance_variable_get(:@config_blocks).each { |block| block.call(config) }
    beat = config[:lifecycle_events][:beat].sole
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(1000.0)

    2.times { beat.call }
    expect(described_class.jobs.size).to eq(1)

    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(1301.0)
    beat.call
    expect(described_class.jobs.size).to eq(2)
  end

  it 'leaves a finished form that did not come from the SIS alone', sidekiq: :fake do
    author = create(:user)
    template = create(:template, account: author.account, author:)
    form = create(:submission, template:, created_by_user: author)
    signer = create(:submitter, submission: form, uuid: template.submitters.first['uuid'],
                                completed_at: 10.minutes.ago)

    described_class.new.perform
    expect(ProcessSubmitterCompletionJob.jobs).to be_empty

    signer.update!(metadata: { 'stevensed_sis' => true })
    2.times { described_class.new.perform } # one per web server process
    expect(ProcessSubmitterCompletionJob.jobs.size).to eq(1)

    travel 61.minutes
    described_class.new.perform
    expect(ProcessSubmitterCompletionJob.jobs.size).to eq(2)
  end

  it 'tries again at the next heartbeat when the queue is down' do
    allow(described_class).to receive(:perform_async).and_raise(RedisClient::CannotConnectError)
    expect { described_class.beat }.to raise_error(RedisClient::CannotConnectError)

    allow(described_class).to receive(:perform_async).and_call_original
    expect { described_class.beat }.to change { described_class.jobs.size }.by(1)
  end
end
