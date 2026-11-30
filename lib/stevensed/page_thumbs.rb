# frozen_string_literal: true

module Stevensed
  # Small page thumbnails for the record panel on the envelope page. The full page previews (about 2,800 px wide PNGs)
  # stay as they are for the document view, pdf.js and printing; the panel shows a WebP copy 240 px wide (about 2.5x its
  # CSS size), made with libvips from the stored preview and cached on disk by the preview blob's key. The cache lives in
  # the container's tmp/cache (writable by the app user, emptied with each new container); a failed write is not an error.
  module PageThumbs
    WIDTH = 240
    QUALITY = 72
    CACHE_DIR = Rails.root.join('tmp/cache/stevensed_page_thumbs')

    module_function

    # Width and height attributes for the thumbnail of a preview image (its aspect ratio at WIDTH).
    def dimensions(preview)
      width = preview&.metadata&.dig('width').to_f
      height = preview&.metadata&.dig('height').to_f

      return [WIDTH, (WIDTH * 11 / 8.5).round] unless width.positive? && height.positive?

      [WIDTH, (WIDTH * height / width).round]
    end

    # The preview image of a page of a document attachment, or nil when it has not been generated yet.
    def preview_for(attachment, page)
      attachment.preview_images.joins(:blob)
                .find_by(blob: { filename: ["#{page.to_i}.png", "#{page.to_i}.jpg"] })
    end

    # WebP bytes of the thumbnail for a preview image blob.
    def webp(blob)
      path = CACHE_DIR.join("#{blob.key}-#{WIDTH}.webp")

      return File.binread(path) if File.exist?(path)

      data = render(blob.download)

      begin
        FileUtils.mkdir_p(CACHE_DIR)
        tmp = "#{path}.#{SecureRandom.hex(4)}"
        File.binwrite(tmp, data)
        File.rename(tmp, path)
      rescue SystemCallError => e
        Rails.logger.warn("Stevensed::PageThumbs: thumbnail not cached (#{e.class})")
      end

      data
    end

    def render(bytes)
      image = Vips::Image.thumbnail_buffer(bytes, WIDTH, height: WIDTH * 10, size: :down)
      image = image.flatten(background: 255) if image.has_alpha?

      image.write_to_buffer('.webp', Q: QUALITY, strip: true)
    end
  end
end
