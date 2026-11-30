# frozen_string_literal: true

describe Stevensed::PageThumbs do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:template) { create(:template, account:, author:, only_field_types: %w[text]) }
  let(:document) { template.documents.first }

  before { FileUtils.rm_rf(described_class::CACHE_DIR) }

  it 'counts missing thumbnails on a dry run without rendering' do
    pages = document.preview_images_attachments.count
    allow(described_class).to receive(:render)

    result = described_class.warm_all!(dry_run: true)

    expect(result).to include('documents' => 1, 'pages' => pages, 'missing' => pages, 'orphans' => 0)
    expect(described_class).not_to have_received(:render)
  end

  it 'warms every document and removes thumbnails whose preview is gone' do
    pages = document.preview_images_attachments.count
    orphan = described_class::CACHE_DIR.join("gone#{described_class::SUFFIX}")
    FileUtils.mkdir_p(described_class::CACHE_DIR)
    File.binwrite(orphan, 'x')

    result = described_class.warm_all!(dry_run: false)

    expect(result).to include('rendered' => pages, 'removed' => 1)
    expect(File.exist?(orphan)).to be(false)
    expect(described_class.warm_all!(dry_run: true)['missing']).to eq(0)
  end
end
