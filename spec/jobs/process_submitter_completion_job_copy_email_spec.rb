# frozen_string_literal: true

# StevensED: the signing page cannot be printed, so every signer must receive the completed document with its
# audit log (UETA §8(c), Utah Code §46-4-108; ESIGN §101(c)).
RSpec.describe ProcessSubmitterCompletionJob do
  let(:account) { create(:account) }
  let(:user) { create(:user, account:) }
  let(:template) { create(:template, account:, author: user) }
  let(:submission) { create(:submission, template:, created_by_user: user) }
  let(:submitter) do
    create(:submitter, submission:, account:, uuid: template.submitters.first['uuid'], email: 'parent@family.test',
                       completed_at: Time.current)
  end
  let(:configs) { AccountConfigs.find_or_initialize_for_key(account, AccountConfig::SUBMITTER_DOCUMENTS_COPY_EMAIL_KEY) }

  def copy_recipients
    recipients = []

    allow(SubmitterMailer).to receive(:documents_copy_email).and_wrap_original do |original, *args, **kwargs|
      recipients << kwargs[:to]
      original.call(*args, **kwargs)
    end

    described_class.new.send(:enqueue_copy_emails, submitter, configs)

    recipients
  end

  it 'keeps the copy email on when the template turns it off' do
    template.update!(preferences: template.preferences.merge('documents_copy_email_enabled' => false))

    expect(described_class.new.send(:documents_copy_email_enabled?, submitter, configs)).to be(true)
  end

  it 'keeps the copy email on when the account turns it off' do
    configs.update!(value: { 'enabled' => false })

    expect(described_class.new.send(:documents_copy_email_enabled?, submitter, configs)).to be(true)
  end

  it 'sends the copy to a signer whose invitation emails are turned off' do
    submitter.update!(preferences: submitter.preferences.merge('send_email' => false))

    expect(copy_recipients.join).to include('parent@family.test')
  end

  describe 'attachments' do
    before do
      submitter.documents.attach(io: StringIO.new('%PDF-1.4 document'), filename: 'agreement.pdf')
      submission.audit_trail.attach(io: StringIO.new('%PDF-1.4 audit log'), filename: 'audit-log.pdf')
      allow_any_instance_of(SubmitterMailer).to receive(:select_completed_documents)
        .and_return(submitter.documents.to_a)
    end

    it 'attaches the document and the audit log even when the template and account turn them off' do
      template.update!(preferences: template.preferences.merge('documents_copy_email_attach_documents' => false,
                                                               'documents_copy_email_attach_audit' => false))
      configs.update!(value: { 'attach_documents' => false, 'attach_audit_log' => false })

      mail = SubmitterMailer.documents_copy_email(submitter).deliver_now

      expect(mail.attachments.map { |a| a.body.decoded }).to contain_exactly('%PDF-1.4 document', '%PDF-1.4 audit log')
    end
  end
end
