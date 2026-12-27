# frozen_string_literal: true

# After a return to an earlier version, the event log can hold a type that this version does not know.
describe 'An event type recorded by a later version' do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:submission) do
    create(:submission, :with_submitters, template: create(:template, account:, author:), created_by_user: author)
  end

  before do
    create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY, account:,
                              value: GenerateCertificate.call.transform_values(&:to_pem))
    signer = submission.submitters.first
    signer.update!(completed_at: Time.current)
    event = SubmissionEvent.create!(submitter: signer, event_type: 'view_form', data: {})
    SubmissionEvent.where(id: event.id).update_all("event_type = 'stevensed_later_step'")
  end

  it 'is listed in the event log and the audit log' do
    sign_in(author)
    get submission_events_path(submission)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include('<b>Other event:</b> later step')

    audit = Submissions::GenerateAuditTrail.call(submission.reload)
    text = Pdfium::Document.open_bytes(audit.download) do |doc|
      Array.new(doc.page_count) { |i| doc.get_page(i).then { |page| page.text.tap { page.close } } }
    end
    expect(text.join(' ')).to include('Other event: later step')
  end
end
