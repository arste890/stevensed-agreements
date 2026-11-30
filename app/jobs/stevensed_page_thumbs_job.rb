# frozen_string_literal: true

# StevensED: renders the record panel thumbnails of one document (Stevensed::PageThumbs) after its page previews are
# created, so the first view of an envelope does not wait for them. Pages already cached are skipped. Errors are logged,
# never raised: a missing thumbnail is rendered on demand by StevensedPageThumbsController.
class StevensedPageThumbsJob
  include Sidekiq::Job

  sidekiq_options queue: :images, retry: 0

  def perform(params = {})
    attachment = ActiveStorage::Attachment.find_by(id: params['attachment_id'])

    return unless attachment

    Stevensed::PageThumbs.warm!(attachment)
  rescue StandardError => e
    Rails.logger.warn("StevensedPageThumbsJob: attachment #{params['attachment_id']} (#{e.class}: #{e.message})")

    nil
  end
end
