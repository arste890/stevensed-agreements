# frozen_string_literal: true

describe 'Record panel page thumbnails' do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account:, role: User::ADMIN_ROLE) }
  let(:template) { create(:template, account:, author: admin, only_field_types: %w[text]) }
  let(:submission) { create(:submission, :with_submitters, template:, created_by_user: admin) }
  let(:document) { template.documents.first }

  before { FileUtils.rm_rf(Stevensed::PageThumbs::CACHE_DIR) }

  it 'serves a 240 px WebP thumbnail of a page preview' do
    get stevensed_page_thumb_path(document.signed_key, 0)

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('image/webp')

    image = Vips::Image.new_from_buffer(response.body, '')
    expect(image.width).to eq(Stevensed::PageThumbs::WIDTH)
    expect(response.body.bytesize).to be < document.preview_images.first.blob.byte_size
  end

  it 'renders a page missing from the cache on request and keeps it' do
    preview = Stevensed::PageThumbs.preview_for(document, 0)
    expect(Stevensed::PageThumbs.cached?(preview.blob)).to be(false)

    get stevensed_page_thumb_path(document.signed_key, 0)

    expect(response).to have_http_status(:ok)
    expect(Stevensed::PageThumbs.cached?(preview.blob)).to be(true)
  end

  it 'refuses a key that does not verify' do
    get stevensed_page_thumb_path('not-a-key', 0)

    expect(response).to have_http_status(:not_found)
  end

  it 'shows sized, lazy thumbnails in the record panel' do
    sign_in(admin)

    get submission_path(submission)

    thumb = %r{<img src="/stevensed/page_thumb/[^"]+/0" width="240" height="\d+" loading="lazy" decoding="async"}

    expect(response.body).to match(thumb)
  end

  it 'shows a placeholder with the page number under each thumbnail until it loads' do
    sign_in(admin)

    get submission_path(submission)

    expect(response.body).to include('<span class="se-pages__paper" aria-hidden="true">1</span>')
    expect(response.body).to match(/<script nonce="[^"]+">\s*document\.currentScript\?\.parentElement/)
  end
end
