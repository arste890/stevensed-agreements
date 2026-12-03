# frozen_string_literal: true

class SubmissionsController < ApplicationController
  load_and_authorize_resource :template, only: %i[new create]
  load_and_authorize_resource :submission, only: %i[show destroy]

  prepend_before_action :maybe_redirect_com, only: %i[show]

  before_action only: :create do
    authorize!(:create, Submission)
  end

  FIELD_ICONS = {
    'text' => 'text_size', 'signature' => 'writing_sign', 'date' => 'calendar_event',
    'number' => 'square_number_1', 'image' => 'photo', 'initials' => 'letter_case_upper',
    'file' => 'paperclip', 'select' => 'select', 'checkbox' => 'checkbox', 'radio' => 'circle_dot',
    'stamp' => 'rubber_stamp', 'cells' => 'columns_3', 'multiple' => 'checks', 'phone' => 'phone_check',
    'payment' => 'credit_card', 'verification' => 'id', 'kba' => 'user_scan'
  }.freeze

  STATUS_BADGES = {
    'awaiting' => 'badge-info', 'sent' => 'badge-info', 'completed' => 'badge-success',
    'opened' => 'badge-warning', 'declined' => 'badge-error'
  }.freeze

  STATUS_ICONS = {
    'awaiting' => 'clock', 'sent' => 'send', 'completed' => 'circle_check',
    'opened' => 'mail_opened', 'declined' => 'x_circle'
  }.freeze

  def show
    @submission = Submissions.preload_with_pages(@submission)

    unless @submission.completed_at?
      ActiveRecord::Associations::Preloader.new(
        records: [@submission],
        associations: [{ submitters: :start_form_submission_events }]
      ).call
    end

    render :show, layout: 'plain'
  end

  def new
    authorize!(:new, Submission)

    render :new, layout: 'plain'
  end

  def create
    return redirect_to template_path(@template), alert: I18n.t('template_has_been_archived') if @template.archived_at?

    save_template_message(@template, params) if params[:save_message] == '1' && can?(:update, @template)

    [params.delete(:subject), params.delete(:body)] if params[:is_custom_message] != '1'

    submissions =
      if params[:submissions_json].present? # StevensED: bulk send from CSV or XLSX
        authorize!(:manage, :bulk_send)
        create_bulk_submissions(@template, params)
      elsif params[:emails].present?
        Submissions.create_from_emails(template: @template,
                                       user: current_user,
                                       source: :invite,
                                       mark_as_sent: params[:send_email] == '1',
                                       emails: params[:emails],
                                       params: params.merge('send_completed_email' => true))
      else
        create_submissions(@template, submissions_params, params)
      end

    raise Submissions::CreateFromSubmitters::BaseError, 'Invalid email address' if submissions.blank?

    assign_requester(submissions, params[:send_as])

    WebhookUrls.enqueue_events(submissions, 'submission.created')

    Submissions.send_signature_requests(submissions)

    SearchEntries.enqueue_reindex(submissions)

    redirect_to template_path(@template), notice: I18n.t('new_recipients_have_been_added')
  rescue Submissions::CreateFromSubmitters::BaseError => e
    render turbo_stream: turbo_stream.replace(:submitters_error, partial: 'submissions/error',
                                                                 locals: { error: e.message }),
           status: :unprocessable_content
  end

  def destroy
    notice =
      if params[:permanently].in?(['true', true])
        @submission.destroy!

        I18n.t('submission_has_been_removed')
      else
        # StevensED: staff archive with a recorded reason (Stevensed::Records), shown in the event log.
        Stevensed::Records.archive_by_staff!(@submission, user: current_user, reason: params[:archive_reason],
                                                          note: params[:archive_note])

        WebhookUrls.enqueue_events(@submission, 'submission.archived')

        Stevensed::IdentityEvents.enqueue_archived(@submission) # StevensED: event for auth.stevensed.org

        Stevensed::SisEvents.enqueue_archived(@submission, by: 'staff', reason: sis_archive_reason) # StevensED

        I18n.t('submission_has_been_archived')
      end

    if turbo_native_app? && request.format.turbo_stream?
      flash.now[:notice] = notice

      render turbo_stream: [turbo_stream.remove(@submission), turbo_stream.append_all('body', partial: 'shared/flash')]
    else
      redirect_back(fallback_location: @submission.template_id ? template_path(@submission.template) : root_path,
                    notice:)
    end
  end

  private

  # StevensED: the staff archive reason for the SIS event, as the event log words it (reason, then the note).
  def sis_archive_reason
    info = Stevensed::Records.archive_info(@submission) || {}

    [I18n.t("stevensed.records.reasons.#{info['reason']}", default: info['reason'].to_s), info['note']]
      .compact_blank.join(': ')
  end

  # StevensED: "Send as" requester chosen in the send dialog.
  def assign_requester(submissions, value)
    requester = Stevensed::Requesters.build(current_user, value)

    return unless requester

    submissions.each do |submission|
      submission.update!(preferences: submission.preferences.merge('requester' => requester))
    end
  end

  def create_submissions(template, submissions_params, params)
    normalize_message_submitter_uuids!(params)

    submissions_attrs = submissions_params[:submission].to_h.values

    submissions_attrs, _, new_fields =
      Submissions::NormalizeParamUtils.normalize_submissions_params!(submissions_attrs, template, add_fields: true)

    Submissions.create_from_submitters(template: template,
                                       user: current_user,
                                       source: :invite,
                                       submitters_order: params[:preserve_order] == '1' ? 'preserved' : 'random',
                                       submissions_attrs:,
                                       new_fields:,
                                       params: params.merge('send_completed_email' => true))
  end

  # StevensED: bulk send. Each row becomes a submission in the API's submitters format.
  def create_bulk_submissions(template, params)
    rows = JSON.parse(params[:submissions_json].to_s)
    unless rows.is_a?(Array) && rows.any?
      raise Submissions::CreateFromSubmitters::BaseError, I18n.t('stevensed.bulk_empty')
    end
    raise Submissions::CreateFromSubmitters::BaseError, I18n.t('stevensed.bulk_too_many') if rows.size > 2_000

    submissions_attrs = rows.map { |row| ActionController::Parameters.new(row).permit!.to_h.with_indifferent_access }

    submissions_attrs, _, new_fields =
      Submissions::NormalizeParamUtils.normalize_submissions_params!(submissions_attrs, template, add_fields: true)

    Submissions.create_from_submitters(template:,
                                       user: current_user,
                                       source: :invite,
                                       submitters_order: 'random',
                                       submissions_attrs:,
                                       new_fields:,
                                       params: params.merge('send_completed_email' => true))
  rescue JSON::ParserError
    raise Submissions::CreateFromSubmitters::BaseError, I18n.t('stevensed.bulk_empty')
  end

  # StevensED: "Save as default template message" stores the subject and introduction as template email parts.
  def save_template_message(template, params)
    key = Stevensed::EmailParts::INVITATION
    variant = Stevensed::EmailParts.variant_for_template(key, template, nil)
    current = Stevensed::EmailParts.effective_fields(key, account: template.account, template:, scope: :template)

    submitted = current.merge(
      { Stevensed::EmailParts.field_name('subject', variant) => params[:subject].presence,
        Stevensed::EmailParts.field_name('intro', variant) => params[:body].presence }.compact
    )

    Stevensed::EmailParts.apply_template_fields(template, key, submitted)

    template.save!
  end

  def submissions_params
    params.permit(submission: { submitters: [:uuid, :email, :phone, :name, { values: {} }] })
  end

  def normalize_message_submitter_uuids!(params)
    return if params[:request_email_per_submitter] == '1'

    uuids = params[:email_message_submitter_uuids]

    return if uuids.blank?
    return if params[:subject].blank? && params[:body].blank?

    params[:submitter_preferences] =
      Array.wrap(uuids).index_with { { 'subject' => params[:subject], 'body' => params[:body] } }

    params[:request_email_per_submitter] = '1'

    params.delete(:subject)
    params.delete(:body)

    params
  end
end
