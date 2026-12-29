# frozen_string_literal: true

# StevensED: staff record that a newer signed version of the same form replaced a record (Stevensed::Records).
class SubmissionsReplacementController < ApplicationController
  load_and_authorize_resource :submission

  def create
    authorize!(:destroy, @submission)

    newer = Stevensed::Records.newer_versions(@submission).find { |s| s.id.to_s == params[:newer_id].to_s }

    unless newer
      return redirect_to submission_path(@submission), alert: I18n.t('stevensed.records.replacement_not_found')
    end

    Stevensed::Records.supersede_by_staff!(@submission, newer:, user: current_user)

    redirect_to submission_path(@submission), notice: I18n.t('stevensed.records.replacement_saved')
  end
end
