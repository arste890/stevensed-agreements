# frozen_string_literal: true

# StevensED: the signed-in person's own agreements, waiting and signed. Everything here is found through the verified
# auth.stevensed.org account behind the session (Stevensed::AgreementLinks), never through the address on the user
# record, which staff can edit, and never through staff permissions.
class MyAgreementsController < ApplicationController
  RETURN_KEY = 'stevensed_to_agreements'

  # Records staff archived as mistakes or duplicates stay hidden; a replaced version is still the signer's own copy.
  SUPERSEDED = 'superseded'

  skip_authorization_check

  before_action :load_identity
  before_action :load_submitter, only: %i[show download]

  def index
    return ask_to_sign_in unless @identity

    Stevensed::AgreementLinks.link!(@identity, current_account)

    @waiting = Stevensed::AgreementLinks.waiting(@identity, current_account,
                                                 staff: current_user.role != User::CLIENT_ROLE)
    @signed = Stevensed::AgreementLinks.signed(@identity, current_account)
                                       .preload(submission: %i[template submitters]).order(completed_at: :desc)
                                       .select { |s| listed?(s.submission) }
    @consents = StevensedEsignConsent.where(submitter_id: @signed.map(&:id)).index_by(&:submitter_id)
  end

  # Shows one signed PDF in the browser.
  def show
    documents = Submitters.select_attachments_for_download(last_signer)
    document = params[:document] ? documents.find { |d| d.uuid == params[:document] } : documents.first

    return head :not_found unless document

    redirect_to ActiveStorage::Blob.proxy_path(document.blob, expires_at: Submitters::FILES_TTL.from_now.to_i,
                                                              filename: document.filename.to_s)
  end

  # The same files a signer gets on the page shown after signing.
  def download
    kind = Stevensed::Downloads.resolve(@submitter.submission, params[:kind])
    urls = kind ? Stevensed::Downloads.urls(last_signer, kind) : []

    return head :not_found if urls.empty?

    render json: urls
  end

  private

  def load_identity
    @identity = Stevensed::AgreementLinks.identity(Stevensed::Sso.session_for(session, current_user))
  end

  # The sign-in callback comes back to this page, for staff too.
  def ask_to_sign_in
    session[RETURN_KEY] = true

    render :sign_in
  end

  def load_submitter
    return redirect_to my_agreements_path unless @identity

    @submitter = Stevensed::AgreementLinks.signed(@identity, current_account).find_by(id: params[:id])

    head :not_found unless @submitter && listed?(@submitter.submission)
  end

  def last_signer
    @last_signer ||= @submitter.submission.submitters.completed.order(:completed_at).last.tap do |signer|
      Submissions::EnsureResultGenerated.call(signer)
    end
  end

  def listed?(submission)
    submission.archived_at.nil? || Stevensed::Records.archive_info(submission)&.dig('kind') == SUPERSEDED
  end
end
