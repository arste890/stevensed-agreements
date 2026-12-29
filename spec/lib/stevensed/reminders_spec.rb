# frozen_string_literal: true

describe Stevensed::Reminders, sidekiq: :fake do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:template) { create(:template, account:, author:, attachment_count: 0) }
  let(:submission) { create(:submission, :with_submitters, template:, created_by_user: author) }
  let(:signer) { submission.submitters.first }
  let(:job) { SendSubmitterInvitationEmailJob.new }

  before do
    allow(Accounts).to receive(:can_send_emails?).and_return(true)
    allow(described_class).to receive(:durations).and_return([1.day])
  end

  it 'sends the initial consent invitation without scheduling a reminder' do
    signer.update!(metadata: { 'stevensed_consent_for' => 123 })

    expect { job.perform('submitter_id' => signer.id) }.to change { ActionMailer::Base.deliveries.size }.by(1)
    expect(SendSubmitterInvitationEmailJob.jobs).to be_empty
  end

  it 'skips a previously queued reminder for a standalone consent form' do
    template.update!(external_id: 'FRM-102-M_v4.1')

    expect { job.perform('submitter_id' => signer.id, 'reminder' => true) }
      .not_to(change { ActionMailer::Base.deliveries.size })
  end

  it 'still schedules and sends a reminder for an ordinary request' do
    described_class.schedule(signer)
    args = SendSubmitterInvitationEmailJob.jobs.sole.fetch('args').first

    expect(args).to include('submitter_id' => signer.id, 'reminder' => true)
    expect { job.perform(args) }.to change { ActionMailer::Base.deliveries.size }.by(1)
  end
end
