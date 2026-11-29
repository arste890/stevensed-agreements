# frozen_string_literal: true

class SubmitFormDownloadController < ApplicationController
  skip_before_action :authenticate_user!
  skip_authorization_check

  FILES_TTL = 5.minutes

  def index
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])

    return redirect_to submit_form_documents_path(@submitter.slug) if @submitter.completed_at?

    return head :unprocessable_content if @submitter.declined_at? ||
                                          @submitter.submission.archived_at? ||
                                          @submitter.submission.expired? ||
                                          @submitter.submission.completed_at? ||
                                          @submitter.submission.template&.archived_at? ||
                                          # StevensED: the signer can always store and print the document before
                                          # signing (UETA §8(c), Utah Code §46-4-108), so the account switch that
                                          # turns this download off is not honoured.
                                          !Submitters::AuthorizedForForm.call(@submitter, current_user, request,
                                                                              with_order: true)

    last_completed_submitter = @submitter.submission.submitters
                                         .where.not(id: @submitter.id)
                                         .where.not(completed_at: nil)
                                         .max_by(&:completed_at)

    attachments =
      if last_completed_submitter
        Submitters.select_attachments_for_download(last_completed_submitter)
      else
        @submitter.submission.schema_documents.preload(:blob)
      end

    urls = attachments.map do |attachment|
      ActiveStorage::Blob.proxy_path(attachment.blob, expires_at: FILES_TTL.from_now.to_i)
    end

    # StevensED: evidence of exactly what the signer kept before signing (each file's SHA-256, time, IP and
    # browser), shown in the audit log. A copy altered later no longer matches its recorded fingerprint.
    files = attachments.map do |attachment|
      { name: attachment.blob.filename.to_s, sha256: Stevensed::DocumentPdf.blob_sha256(attachment.blob) }
    end

    SubmissionEvents.create_with_tracking_data(@submitter, 'stevensed_unsigned_copy_downloaded', request,
                                               { files:, signed_by_earlier_signer: last_completed_submitter.present? })

    render json: urls
  end
end
