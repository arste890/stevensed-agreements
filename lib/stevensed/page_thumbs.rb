# frozen_string_literal: true

module Stevensed
  # Small page thumbnails for the record panel on the envelope page. The full page previews (about 2,800 px wide PNGs)
  # stay as they are for the document view, pdf.js and printing; the panel shows a WebP copy 240 px wide (about 2.5x its
  # CSS size), made with libvips from the stored preview and cached on disk by the preview blob's key.
  #
  # Thumbnails are made ahead of time: StevensedPageThumbsJob runs after a document's page previews are created
  # (Templates::ProcessDocument), and warm_all! covers existing records. The controller renders a single missing page
  # on demand (a fraction of a second) as a fallback.
  #
  # Where the cache lives: in the container the app's data volume (WORKDIR, /data/docuseal, the same volume that holds
  # disk attachments), so thumbnails survive a new container; elsewhere tmp/cache. STEVENSED_THUMBS_DIR overrides both.
  # The files are a cache: removing them only costs a re-render. A failed write is not an error.
  module PageThumbs
    WIDTH = 240
    QUALITY = 72
    THREADS = 3
    CACHE_DIR = Pathname.new(
      ENV['STEVENSED_THUMBS_DIR'].presence ||
        (ENV['WORKDIR'].present? ? File.join(ENV['WORKDIR'], 'stevensed_page_thumbs') : nil) ||
        Rails.root.join('tmp/cache/stevensed_page_thumbs')
    )
    SUFFIX = "-#{WIDTH}.webp".freeze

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

    def cache_path(blob)
      CACHE_DIR.join("#{blob.key}#{SUFFIX}")
    end

    def cached?(blob)
      File.exist?(cache_path(blob))
    end

    # WebP bytes of the thumbnail for a preview image blob.
    def webp(blob)
      path = cache_path(blob)

      return File.binread(path) if File.exist?(path)

      data = render(blob.download)
      store(path, data)

      data
    end

    def render(bytes)
      image = Vips::Image.thumbnail_buffer(bytes, WIDTH, height: WIDTH * 10, size: :down)
      image = image.flatten(background: 255) if image.has_alpha?

      image.write_to_buffer('.webp', Q: QUALITY, strip: true)
    end

    def store(path, data)
      FileUtils.mkdir_p(CACHE_DIR)
      tmp = "#{path}.#{SecureRandom.hex(4)}"
      File.binwrite(tmp, data)
      File.rename(tmp, path)
    rescue SystemCallError => e
      Rails.logger.warn("Stevensed::PageThumbs: thumbnail not cached (#{e.class})")
    end

    # Queues StevensedPageThumbsJob for a document attachment once the surrounding transaction (if any) commits, so the
    # job finds the new previews. Never raises: thumbnails must not fail document processing.
    def enqueue(attachment)
      id = attachment.id

      ActiveRecord.after_all_transactions_commit do
        StevensedPageThumbsJob.perform_async('attachment_id' => id)
      rescue StandardError => e
        Rails.logger.warn("Stevensed::PageThumbs: thumbnails not queued for attachment #{id} (#{e.class})")
      end
    rescue StandardError => e
      Rails.logger.warn("Stevensed::PageThumbs: thumbnails not queued (#{e.class})")
    end

    # Renders the missing thumbnails of a document attachment, a few pages at a time. Pages already cached are skipped.
    # Returns the number of thumbnails made. A page that fails is logged and skipped.
    def warm!(attachment, threads: THREADS)
      blobs = attachment.preview_images_attachments.preload(:blob).map(&:blob)
      missing = blobs.reject { |blob| cached?(blob) }

      return 0 if missing.empty?

      pool = Concurrent::FixedThreadPool.new([threads, missing.size].min)

      futures = missing.map do |blob|
        Concurrent::Promises.future_on(pool, blob) do |b|
          store(cache_path(b), render(b.download))
          true
        rescue StandardError => e
          Rails.logger.warn("Stevensed::PageThumbs: page #{b.filename} of attachment #{attachment.id} " \
                            "not rendered (#{e.class}: #{e.message})")
          false
        end
      end

      futures.map(&:value!).count(true)
    ensure
      pool&.shutdown
      pool&.wait_for_termination(60)
    end

    # Warms the thumbnails of every document that has page previews (template documents and documents stored on
    # envelopes) and removes cached thumbnails whose preview no longer exists. With dry_run (the default) it only counts.
    def warm_all!(dry_run: true, threads: THREADS)
      with_previews = ActiveStorage::Attachment.where(name: 'preview_images', record_type: 'ActiveStorage::Attachment')
      scope = ActiveStorage::Attachment.where(name: 'documents', record_type: %w[Template Submission])
                                       .where(id: with_previews.select(:record_id))

      result = { 'documents' => 0, 'pages' => 0, 'missing' => 0, 'orphans' => orphan_paths.size }

      scope.preload(preview_images_attachments: :blob).find_each do |attachment|
        blobs = attachment.preview_images_attachments.map(&:blob)

        result['documents'] += 1
        result['pages'] += blobs.size
        result['missing'] += blobs.count { |blob| !cached?(blob) }
      end

      return result if dry_run

      result['rendered'] = 0
      scope.find_each { |attachment| result['rendered'] += warm!(attachment, threads:) }
      result['removed'] = orphan_paths.each { |path| FileUtils.rm_f(path) }.size

      result
    end

    # Cached thumbnails whose preview blob no longer exists (a regenerated or deleted document).
    def orphan_paths
      paths = Dir.glob(CACHE_DIR.join("*#{SUFFIX}").to_s)

      return [] if paths.empty?

      keys = paths.index_by { |path| File.basename(path, SUFFIX) }
      existing = keys.keys.each_slice(1000).flat_map { |slice| ActiveStorage::Blob.where(key: slice).pluck(:key) }

      keys.except(*existing).values
    end
  end
end
