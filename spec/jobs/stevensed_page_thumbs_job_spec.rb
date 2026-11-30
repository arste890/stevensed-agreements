# frozen_string_literal: true

RSpec.describe StevensedPageThumbsJob do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:template) { create(:template, account:, author:, only_field_types: %w[text]) }
  let(:document) { template.documents.first }
  let(:cached) { -> { Dir.glob(Stevensed::PageThumbs::CACHE_DIR.join('*.webp').to_s).size } }

  before { FileUtils.rm_rf(Stevensed::PageThumbs::CACHE_DIR) }

  it 'is queued when the page previews of a document are created' do
    template

    expect(described_class.jobs.pluck('args').flatten).to include('attachment_id' => document.id)
  end

  it 'renders the thumbnail of every page preview and skips pages already cached' do
    pages = document.preview_images_attachments.count
    allow(Stevensed::PageThumbs).to receive(:render).and_call_original

    described_class.new.perform('attachment_id' => document.id)

    expect(cached.call).to eq(pages)
    expect(Stevensed::PageThumbs).to have_received(:render).exactly(pages).times

    described_class.new.perform('attachment_id' => document.id)

    expect(Stevensed::PageThumbs).to have_received(:render).exactly(pages).times
  end

  it 'logs a failed render instead of raising' do
    allow(Stevensed::PageThumbs).to receive(:render).and_raise(Vips::Error, 'broken')
    allow(Rails.logger).to receive(:warn)

    expect { described_class.new.perform('attachment_id' => document.id) }.not_to raise_error

    expect(cached.call).to eq(0)
    expect(Rails.logger).to have_received(:warn).with(/not rendered \(Vips::Error/).at_least(:once)
  end

  it 'does nothing for a document that no longer exists' do
    expect { described_class.new.perform('attachment_id' => 0) }.not_to raise_error
  end

  it 'never fails document processing when the job cannot be queued' do
    allow(described_class).to receive(:perform_async).and_raise(RedisClient::CannotConnectError)

    expect { template }.not_to raise_error
    expect(document.preview_images_attachments).to be_present
  end
end
