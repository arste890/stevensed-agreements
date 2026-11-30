# frozen_string_literal: true

class SubmissionsDashboardController < ApplicationController
  load_and_authorize_resource :submission, parent: false

  def index
    @submissions = @submissions.left_joins(:template)

    # StevensED: a record stays active when PolicySync archives its template as a superseded version; only the
    # record's own archived_at (superseded by a newer signature, or archived by staff with a reason) hides it.
    @submissions = @submissions.where(archived_at: nil)
                               .preload(:template_accesses, :created_by_user)

    @submissions = Submissions.search(current_user, @submissions, params[:q], search_template: true)
    @submissions = Submissions::Filter.call(@submissions, current_user, params.except(:status))

    # StevensED: the status tabs show their counts, as on the template page.
    @base_submissions = @submissions

    @submissions = Submissions::Filter.filter_by_status(@submissions, params)

    @submissions =
      if params[:status] == 'completed' || params[:completed_at_from].present? || params[:completed_at_to].present?
        @submissions.order(completed_at: :desc)
      else
        @submissions.order(id: :desc)
      end

    @pagy, @submissions = pagy_auto(@submissions.select_for_list.preload(submitters: :start_form_submission_events))

    template_scope = @submissions.all?(&:template_submitters) ? Template.select_for_list : nil

    ActiveRecord::Associations::Preloader.new(records: @submissions,
                                              associations: :template,
                                              scope: template_scope).call

    ActiveRecord::Associations::Preloader.new(records: @submissions.filter_map(&:template),
                                              associations: :author).call

    render_infinite_scroll(@pagy, @submissions) if turbo_infinite_scroll?
  end

  private

  def render_infinite_scroll(pagy, submissions)
    render turbo_stream: [
      turbo_stream.before('infinite_scroll', partial: 'templates/submission', collection: submissions,
                                             locals: { with_template: true }),
      turbo_stream.replace('infinite_scroll', partial: 'shared/infinite_scroll', locals: { pagy: })
    ]
  end
end
