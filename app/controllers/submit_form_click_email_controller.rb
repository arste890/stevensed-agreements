# frozen_string_literal: true

class SubmitFormClickEmailController < ActionController::API
  def create
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])

    if params[:t].present? && params[:t] == SubmissionEvents.build_tracking_param(@submitter, 'click_email')
      Stevensed::Sis.with_current_link(@submitter) do
        SubmissionEvents.create_with_tracking_data(@submitter, 'click_email', request)
      end
    end

    render json: {}
  rescue Submitters::SubmitValues::ValidationError
    head :forbidden
  end
end
