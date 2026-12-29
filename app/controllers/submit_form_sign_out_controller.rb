# frozen_string_literal: true

# StevensED: signs out whoever is signed in here and opens the same form, also inside the SIS page. The address comes
# from the form itself, never from the request. The person's StevensED sign-in, which the SIS page around this one
# uses, is left alone (SessionsController#destroy ends that one too).
class SubmitFormSignOutController < ApplicationController
  include StevensedEmbeddable

  skip_before_action :authenticate_user!
  skip_authorization_check

  def create
    submitter = Submitter.find_by!(slug: params[:submit_form_slug])

    sign_out
    reset_session

    redirect_to submit_form_path(submitter.slug), status: :see_other
  end
end
