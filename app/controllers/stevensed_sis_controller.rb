# frozen_string_literal: true

# StevensED: requests from the SIS, signed with STEVENSED_SIS_SECRET (Stevensed::Sis.verify_request). Contract:
# contracts/sis-agreements/v1, README section 1.
#
#   POST /stevensed/sis/requests                 one submission per form (Stevensed::SisRequests); 201, or 200 with
#                                                "repeated": true for the same request_id and body
#   POST /stevensed/sis/requests/lookup          read-only check by request_id and SHA-256 of the original body
#   POST /stevensed/sis/submitters/:id/embed     { embed_url, expires_at } for one family signer
#   POST /stevensed/sis/submitters/:id/email     returns { submitter_id, invitation, sent_at }
#   POST /stevensed/sis/submissions/:id/void     { reason }: archives the submission; { submission_id, archived_at }
#   POST /stevensed/sis/submissions/:id/withdraw-access  closes remaining links after a change in access
#   GET  /stevensed/sis/events?since=&limit=     stored events after `since`, oldest first (the SIS's reconcile)
#
# Only submitters and submissions created through POST /stevensed/sis/requests can be reached. Errors are
# { "error": "<code>", "message": "..." }: 401 stale_timestamp or bad_signature, 503 not_configured when
# STEVENSED_SIS_SECRET is unset, 400 invalid_request for a body that does not match the schema, 409 request_conflict,
# 422 with the codes of Stevensed::SisRequests, 404 not_found, 422 not_signable, and 422 already_signed for voiding a form
# that a family signer has signed.
class StevensedSisController < ActionController::API
  EMBED_LIFETIME = 5.minutes
  EVENTS_LIMIT = 100
  VOID_REASON_LIMIT = 500
  # An event stored in the current second may be followed by another in it, so the reconcile sees events this old.
  SETTLE = 5.seconds

  before_action :verify_signature

  def create_request
    body = parsed_body

    return error('invalid_request', 'the body is not JSON', :bad_request) if body.nil?

    problem = Stevensed::SisRequests.shape_problem(body)

    return error('invalid_request', problem, :bad_request) if problem

    result = StevensedSisRequest.with_request_lock(body['request_id']) do
      next if answered_before?(body)

      plans, refusal = Stevensed::SisRequests.plan(body)
      if refusal
        refusal_error(refusal)
        next
      end

      Stevensed::SisRequests.create!(body, plans, raw_body: request.raw_post)
    end

    return if performed?
    return request_pending unless result

    answer, submissions = result
    Stevensed::SisRequests.after_commit!(body, submissions)

    render json: Stevensed::SisInvitations.with_status(answer), status: :created
  rescue ActiveRecord::RecordNotUnique
    request_pending unless answered_before?(body)
  rescue Submissions::CreateFromSubmitters::BaseError, Submitters::NormalizeValues::BaseError => e
    error('invalid_request', e.message, :unprocessable_content)
  end

  def lookup_request
    response.set_header('Cache-Control', 'no-store')
    body = parsed_body
    return error('invalid_request', 'provide request_id and body_sha256', :bad_request) unless valid_lookup?(body)

    id = body.fetch('request_id')
    StevensedSisRequest.with_request_lock(id, lookup: true) do
      stored = StevensedSisRequest.find_by(request_id: id)

      if stored.nil?
        render json: body.merge('status' => 'absent')
      elsif !stored.matches?(body.fetch('body_sha256'))
        request_conflict
      elsif stored.retired?
        render json: body.merge('status' => 'retired')
      else
        render json: body.merge('status' => 'found', 'forms' => stored.task_forms)
      end
    end
    request_pending unless performed?
  end

  # A lookup alone cannot rule out a creation still in transit. Close only an
  # unanswered ID. If creation won the lock, the SIS must recover its answer.
  def retire_request
    response.set_header('Cache-Control', 'no-store')
    body = parsed_body
    return error('invalid_request', 'provide request_id and body_sha256', :bad_request) unless valid_lookup?(body)

    id = body.fetch('request_id')
    digest = body.fetch('body_sha256')
    StevensedSisRequest.with_request_lock(id, lookup: true) do
      stored = StevensedSisRequest.find_or_create_by!(request_id: id) do |row|
        row.credential_tag = StevensedSisRequest.credential_tag(id)
        row.body_sha256 = digest
        row.response = { 'status' => 'retired' }
      end
      next request_conflict unless stored.retired? && stored.matches?(digest)

      render json: body.merge('status' => 'retired')
    end
    request_pending unless performed?
  rescue ActiveRecord::RecordNotUnique
    request_pending
  end

  def embed
    submitter = family_submitter

    return unless submitter

    url = Rails.application.routes.url_helpers.submit_form_url(slug: submitter.slug, **Docuseal.default_url_options)

    render json: { embed_url: url, expires_at: (Time.current + EMBED_LIFETIME).utc.iso8601 }
  end

  def email
    submitter = family_submitter

    return unless submitter

    return error('not_signable', 'this signer cannot sign now', :unprocessable_content) unless
      Stevensed::SisInvitations.ready?(submitter)

    Stevensed::SisInvitations.request!(submitter)
    state = submitter.sis_invitation_state || 'uncertain'
    status = { 'sent' => :ok, 'owed' => :accepted }.fetch(state, :conflict)

    render json: { submitter_id: submitter.id, invitation: state,
                   sent_at: submitter.sis_invitation_sent_at&.utc&.iso8601 }, status:
  end

  def void
    archive_submission(parsed_body.to_h['reason'].to_s.delete('<>').squish.first(VOID_REASON_LIMIT).presence)
  end

  # A change in who may sign can also close the remaining links on a partly signed form.
  # A reason supplied to the ordinary void endpoint can never authorize this operation.
  def withdraw_access
    body = parsed_body
    unless body.is_a?(Hash) && body.size == 2 && body['request_id'].is_a?(String) &&
           body['request_id'].match?(Stevensed::SisRequests::REQUEST_ID) &&
           %w[payer restriction registration].include?(body['cause'])
      return error('invalid_request', 'a request ID and access change are required', :bad_request)
    end

    reason = body['cause'] == 'registration' ? 'Registration changed or was declined' : 'Signing access changed'
    archive_submission(reason, access_request: body['request_id'])
  end

  # Events created after `since` (Unix seconds), oldest first. A page never ends partway through a second: when the
  # limit falls inside one, the rest of that second's events come too, so next_since (the last event's second) never
  # skips or repeats an event.
  def events
    since = params[:since].to_s.match?(/\A\d{1,12}\z/) ? params[:since].to_i : 0
    limit = params[:limit].present? ? params[:limit].to_i.clamp(1, EVENTS_LIMIT) : EVENTS_LIMIT
    settled = Time.zone.at(SETTLE.ago.to_i)
    scope = StevensedSisEvent.where(created_at: Time.zone.at(since + 1)...settled).order(:created_at, :id)

    page = scope.limit(limit).to_a

    if page.size == limit
      last_second = page.last.created_at.to_i
      page += scope.where(created_at: page.last.created_at...Time.zone.at(last_second + 1))
                   .where.not(id: page.map(&:id)).to_a
    end

    next_since = page.last&.created_at&.to_i || since

    render json: { events: page.map(&:payload), more: scope.exists?(['created_at >= ?', Time.zone.at(next_since + 1)]),
                   next_since: }
  end

  private

  def archive_submission(reason, access_request: nil)
    submission = Submission.find_by(id: params[:id])

    return error('not_found', 'no such submission', :not_found) unless submission && sis_submission?(submission)

    # The lock keeps a void and a signature, or the automatic countersignature, from both taking effect
    # (Stevensed::Sis.lock_for_signature!).
    voided = submission.with_lock do
      if access_request && Stevensed::SisEvents.meta(submission, Stevensed::Sis::REQUEST_ID_KEY) != access_request
        return request_conflict
      end

      if submission.archived_at?
        Stevensed::SisLifecycle.mark_withdrawn!(submission)
        Stevensed::SisEvents.store_archived(submission) # in case an earlier try did not
        next
      end

      family = submission.submitters.reject { |signer| staff_signer?(signer) }
      if access_request
        unless !submission.completed_at? && family.any?(&:completed_at?) &&
               family.any? { |signer| !signer.completed_at? && !signer.declined_at? }
          return error('not_partial', 'no remaining family signature on a partly signed form', :unprocessable_content)
        end
      elsif family.any?(&:completed_at?)
        return error('already_signed', 'someone has already signed this form', :unprocessable_content)
      end

      Stevensed::Records.archive!(submission, signer: submission.submitters.min_by(&:id),
                                              event_type: 'stevensed_archived',
                                              info: { 'kind' => 'sis', 'reason' => 'withdrawn', 'note' => reason,
                                                      'user_name' => 'StevensED SIS' })
    end

    if voided
      Stevensed::QueueOutage.tolerate('void webhook') { WebhookUrls.enqueue_events(submission, 'submission.archived') }
    end

    Stevensed::SisEvents.enqueue_archived(submission)

    render json: { submission_id: submission.id, archived_at: submission.archived_at.utc.iso8601,
                   request_id: access_request }.compact
  end

  def valid_lookup?(body)
    body.is_a?(Hash) && body.size == 2 &&
      body['request_id'].is_a?(String) && body['request_id'].match?(Stevensed::SisRequests::REQUEST_ID) &&
      body['body_sha256'].is_a?(String) && body['body_sha256'].match?(/\A[a-f0-9]{64}\z/)
  end

  def request_pending
    error('request_pending', 'the request could not be checked yet', :service_unavailable)
  end

  def request_conflict
    error('request_conflict', 'the request does not match the stored request', :conflict)
  end

  def verify_signature
    case Stevensed::Sis.verify_request(request)
    when :ok then nil
    when :unconfigured then error('not_configured', 'the SIS channel is not configured', :service_unavailable)
    when :stale_timestamp then error('stale_timestamp', 'the timestamp is more than 300 seconds off', :unauthorized)
    else error('bad_signature', 'the signature does not match', :unauthorized)
    end
  end

  def parsed_body
    raw = request.raw_post.to_s

    raw.blank? ? {} : JSON.parse(raw)
  rescue JSON::ParserError
    nil
  end

  # Renders the stored answer (200, repeated) or a 409, and returns true, when the request_id was answered before.
  def answered_before?(body)
    stored = StevensedSisRequest.find_by(request_id: body['request_id'])

    return false unless stored

    if !stored.retired? && stored.matches?(Stevensed::SisRequests.body_sha256(request.raw_post))
      render json: Stevensed::SisInvitations.with_status(stored.response).merge('repeated' => true)
    else
      request_conflict
    end

    true
  end

  def refusal_error(refusal)
    render json: { error: refusal.code, message: refusal.message, form_index: refusal.form_index,
                   form_key: refusal.form_key }, status: :unprocessable_content
  end

  # A family signer created through POST /stevensed/sis/requests that can still sign.
  def family_submitter
    submitter = Submitter.find_by(id: params[:id])

    unless submitter && Stevensed::Sis.sis_submitter?(submitter)
      error('not_found', 'no such submitter', :not_found)

      return
    end

    unless signable?(submitter)
      error('not_signable', 'this signer cannot sign now', :unprocessable_content)

      return
    end

    submitter
  end

  # The StevensED slot is signed in Agreements (by Agreements or an official), never through the SIS.
  def signable?(submitter)
    !staff_signer?(submitter) &&
      !submitter.completed_at? && !submitter.declined_at? &&
      !submitter.submission.archived_at? && !submitter.submission.expired? && !submitter.template&.archived_at?
  end

  def staff_signer?(submitter)
    Stevensed::Sis.staff_role?(Stevensed::Consents.role_name(submitter))
  end

  def sis_submission?(submission)
    Stevensed::Sis.sis_submission?(submission)
  end

  def error(code, message, status)
    render json: { error: code, message: }, status:
  end
end
