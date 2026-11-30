# frozen_string_literal: true

# Serves the small page thumbnails of the record panel (Stevensed::PageThumbs). The signed key is the same one the
# full page previews use, so access is unchanged. A page whose preview is not generated yet falls back to the full
# preview route, which generates it.
class StevensedPageThumbsController < ActionController::API
  include ActiveStorage::SetCurrent

  def show
    attachment = find_attachment

    return head :not_found unless attachment

    preview = Stevensed::PageThumbs.preview_for(attachment, params[:page])

    unless preview
      return redirect_to preview_document_page_path(params[:signed_key],
                                                    "#{params[:page].to_i}#{Templates::ProcessDocument::PREVIEW_FORMAT}")
    end

    response.headers['Cache-Control'] = 'private, max-age=86400'
    response.headers['X-Content-Type-Options'] = 'nosniff'

    send_data Stevensed::PageThumbs.webp(preview.blob), type: 'image/webp', disposition: 'inline'
  end

  private

  def find_attachment
    data = ApplicationRecord.signed_id_verifier.verified(params[:signed_key].to_s, purpose: :attachment)

    return unless data.is_a?(Array) && data.compact_blank.size == 2

    ActiveStorage::Attachment.find_by(id: data.first, uuid: data.last)
  end
end
