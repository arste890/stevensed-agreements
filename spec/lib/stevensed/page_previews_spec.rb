# frozen_string_literal: true

describe Stevensed::PagePreviews do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:template) { create(:template, account:, author:) }

  it 'replaces each page preview with one at the preview width' do
    document = template.documents.first
    pages = document.metadata.dig('pdf', 'number_of_pages').to_i
    old_ids = document.preview_images_attachments.pluck(:id)

    expect(described_class.regenerate!(document)).to eq(pages)

    previews = document.reload.preview_images
    expect(previews.size).to eq(pages)
    expect(previews.map(&:id) & old_ids).to be_empty
    expect(previews.map { |p| p.blob.metadata['width'] }.uniq).to eq([Templates::ProcessDocument::PREVIEW_WIDTH])
  end

  it 'only counts the documents in use on a dry run' do
    template

    expect(described_class.regenerate_all!(dry_run: true)['documents']).to be >= 1
  end
end
