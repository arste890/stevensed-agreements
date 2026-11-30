# frozen_string_literal: true

describe Submissions::EnsureResultGenerated do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:template) { create(:template, account:, author:, submitter_count: 1, attachment_count: 1) }
  let(:submission) { create(:submission, :with_submitters, template:, created_by_user: author) }
  let(:submitter) { submission.submitters.first }

  before { submitter.update!(completed_at: Time.current) }

  def attach_sealed_document
    ActiveStorage::Attachment.create!(
      name: 'documents', record: submitter,
      blob: ActiveStorage::Blob.create_and_upload!(io: StringIO.new('%PDF-1.7 sealed'), filename: 'signed.pdf')
    )
  end

  it 'does not regenerate an imported signer, even without documents or a marker' do
    submitter.update!(metadata: { 'imported_from_docuseal_cloud_id' => 123 })
    allow(Submissions::GenerateResultAttachments).to receive(:call)

    expect(described_class.call(submitter)).to be_empty
    expect(Submissions::GenerateResultAttachments).not_to have_received(:call)
    expect(LockEvent.exists?(key: "result_attachments:#{submitter.id}", event_name: :complete)).to be(true)
  end

  it 'returns the sealed original of a completed signer that has no marker' do
    original = attach_sealed_document
    allow(Submissions::GenerateResultAttachments).to receive(:call)

    expect(described_class.call(submitter).map(&:id)).to eq([original.id])
    expect(Submissions::GenerateResultAttachments).not_to have_received(:call)
    expect(submitter.documents.reload.size).to eq(1)
  end

  it 'still generates the documents of a signer who has none' do
    allow(Submissions::GenerateResultAttachments).to receive(:call).and_return([])

    described_class.call(submitter)

    expect(Submissions::GenerateResultAttachments).to have_received(:call).with(submitter)
  end
end
