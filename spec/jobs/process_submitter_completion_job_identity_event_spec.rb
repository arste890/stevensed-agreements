# frozen_string_literal: true

RSpec.describe ProcessSubmitterCompletionJob do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:frm108) do
    stevensed_form_template(account:, author: staff, external_id: 'FRM-108_v4.9', fields: StevensedIdentityHelper::FRM108_FIELDS)
  end

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
  end

  it 'undoes partial replacements and still queues all follow-ups if comparison fails' do
    contact = build(:submitter).email
    earlier = stevensed_envelope(frm108, family_email: contact, staff_email: staff.email)
    newer = stevensed_envelope(frm108, family_email: contact, staff_email: staff.email)
    last = newer.submitters.max_by(&:id)
    job = described_class.new
    allow(Stevensed::Records).to receive(:supersede_earlier!) do
      earlier.update!(archived_at: Time.current)
      raise 'Sample comparison failure'
    end
    # This spec exercises the transaction and follow-ups after rendering finishes.
    allow(Submissions::EnsureResultGenerated).to receive(:call)
    allow(Submissions::EnsureCombinedGenerated).to receive(:call)
    allow(Submissions::EnsureAuditGenerated).to receive(:call)
    allow(Rails.logger).to receive(:warn)
    allow(Stevensed::IdentityEvents).to receive(:enqueue_completed)
    allow(job).to receive(:enqueue_completed_emails)
    allow(job).to receive(:enqueue_completed_webhooks)

    Submission.transaction { job.perform('submitter_id' => last.id, 'is_last' => true) }

    expect(earlier.reload.archived_at).to be_nil
    expect(newer.reload.archived_at).to be_nil
    expect(Rails.logger).to have_received(:warn).with('Form comparison failed. Earlier records remain active.')
    expect(Stevensed::IdentityEvents).to have_received(:enqueue_completed).with(newer)
    expect(job).to have_received(:enqueue_completed_emails).with(last)
    expect(job).to have_received(:enqueue_completed_webhooks).with(last, is_last: true)
  end

  it 'queues the identity event once the last signer completes, and not before' do
    submission = stevensed_envelope(frm108, family_email: 'pat@family.test', staff_email: staff.email)
    parent, countersigner = submission.submitters.sort_by(&:id)
    countersigner.update!(completed_at: nil)
    submission.update!(completed_at: nil)

    with_env(Stevensed::IdentityEvents::URL_ENV => 'https://idp.test/x',
             Stevensed::IdentityEvents::SECRET_ENV => 's') do
      expect do
        described_class.new.perform('submitter_id' => parent.id)
      end.not_to change(StevensedIdentityEventJob.jobs, :size)

      countersigner.update!(completed_at: Time.current)
      Submissions.maybe_update_completed_at(submission.reload)

      expect { described_class.new.perform('submitter_id' => countersigner.id) }
        .to change(StevensedIdentityEventJob.jobs, :size).by(1)
    end
  end
end
