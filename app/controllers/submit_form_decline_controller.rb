# frozen_string_literal: true

class SubmitFormDeclineController < ApplicationController
  include StevensedEmbeddable # StevensED: may be shown in an iframe on allowed origins

  skip_before_action :authenticate_user!
  skip_authorization_check

  before_action :load_submitter

  def create
    return redirect_to submit_form_path(@submitter.slug) if declining_disabled? ||
                                                            @submitter.declined_at? ||
                                                            @submitter.completed_at? ||
                                                            @submitter.submission.archived_at? ||
                                                            @submitter.submission.expired? ||
                                                            @submitter.submission.template&.archived_at? ||
                                                            @submitter.viewer? ||
                                                            !Submitters::AuthorizedForForm.call(@submitter,
                                                                                                current_user,
                                                                                                request,
                                                                                                with_order: true)

    ApplicationRecord.transaction do
      Stevensed::Sis.lock_for_signature!(@submitter) # StevensED

      @submitter.update!(declined_at: Time.current, values: @submitter.preferences['default_values'] || {})

      SubmissionEvents.create_with_tracking_data(@submitter, 'decline_form', request, { reason: params[:reason] })

      Stevensed::SisEvents.store_declined(@submitter) # StevensED: stored with the change, sent below
    end

    user = @submitter.submission.created_by_user || @submitter.template.author

    if Users.send_emails?(user) &&
       user.user_configs.find_by(key: UserConfig::RECEIVE_DECLINED_EMAIL)&.value != false
      Stevensed::QueueOutage.email(SubmitterMailer.declined_email(@submitter, user)) # StevensED
    end

    Stevensed::QueueOutage.tolerate('decline webhook') { WebhookUrls.enqueue_events(@submitter, 'form.declined') }

    Stevensed::IdentityEvents.enqueue_declined(@submitter) # StevensED: event for auth.stevensed.org

    Stevensed::SisEvents.enqueue_declined(@submitter) # StevensED: event for the SIS

    redirect_to submit_form_path(@submitter.slug)
  rescue Submitters::SubmitValues::ValidationError # StevensED: signed or withdrawn a moment ago, which the page says
    redirect_to submit_form_path(@submitter.slug)
  end

  private

  def declining_disabled?
    @submitter.account.account_configs.find_by(key: AccountConfig::ALLOW_TO_DECLINE_KEY)&.value == false
  end

  def load_submitter
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])
  end
end
