# frozen_string_literal: true

module Stevensed
  # StevensED: events for the SIS (contract contracts/sis-agreements/v1, README section 2, schemas/event.schema.json).
  #
  # For submissions created through POST /stevensed/sis/requests (submitters carry "stevensed_sis": true), each of
  # these is stored once in stevensed_sis_events, with the body as it was at that moment, and then delivered:
  #   submitter.completed   agr_<submission>_submitter_<submitter>_completed
  #   submission.completed  agr_<submission>_completed
  #   submitter.declined    agr_<submission>_declined_<submitter>
  #   submission.expired    agr_<submission>_expired
  #   submission.archived   agr_<submission>_archived[_<cycle>]
  #   submission.restored   agr_<submission>_restored_<cycle>
  #   submission.removed    agr_<submission>_removed (identifiers only)
  # The table is the outbox: GET /stevensed/sis/events serves it for the SIS's reconcile, and an event whose delivery
  # job could not be queued is still there. StevensedSisEventJob posts each event to STEVENSED_SIS_EVENTS_URL, signed
  # with STEVENSED_SIS_EVENTS_SECRET over "<timestamp>.<raw body>", and retries every answer other than 2xx for 72
  # hours. When the URL or the secret is unset, events are stored and not sent.
  #
  # `items` carries only the facts the SIS records: FRM-105's court order as "none" or "exists" (never its text),
  # FRM-108's child_copies choice, otherwise nothing. Never health data, never a PDF.
  module SisEvents
    URL_ENV = 'STEVENSED_SIS_EVENTS_URL'
    SECRET_ENV = 'STEVENSED_SIS_EVENTS_SECRET'
    SCHEMA_VERSION = 1
    REASON_LIMIT = 500
    # Set on the StevensED submitter's metadata when Agreements countersigned automatically.
    COUNTERSIGNED_KEY = 'stevensed_countersigned'
    COURT_ORDER_FIELD = /\A3\.\s*Court orders\z/i
    # FRM-105-M and FRM-105-A: "There is no court order that limits either ..." or "There is a court order ...".
    NO_COURT_ORDER = /\AThere is no court order\b/i
    SHA256 = /\A[0-9a-f]{64}\z/

    module_function

    def url
      ENV.fetch(URL_ENV, '').presence
    end

    def secret
      ENV.fetch(SECRET_ENV, '').presence
    end

    def configured?
      url.present? && secret.present?
    end

    # -- Enqueueing ------------------------------------------------------------------------------------------------

    def enqueue_submitter_completed(submitter)
      submission = submitter.submission

      record('submitter.completed', submission, "agr_#{submission.id}_submitter_#{submitter.id}_completed")
    end

    def enqueue_submission_completed(submission)
      record('submission.completed', submission, "agr_#{submission.id}_completed")
    end

    # A decline or an archive is stored in the transaction that makes the change, so neither exists without the other;
    # enqueue_declined and enqueue_archived then send it.
    def store_declined(submitter)
      submission = submitter.submission

      store('submitter.declined', submission, "agr_#{submission.id}_declined_#{submitter.id}", submitter:)
    end

    def enqueue_declined(submitter)
      deliver_later(store_declined(submitter))
    end

    def enqueue_expired(submission)
      record('submission.expired', submission, "agr_#{submission.id}_expired")
    end

    # A form that a newer signed version superseded stays signed for the SIS, so it sends nothing.
    def store_archived(submission)
      return if Records.archive_info(submission).to_h['kind'] == 'superseded'

      cycle = SisLifecycle.cycle(submission)
      id = "agr_#{submission.id}_archived"
      id += "_#{cycle}" if cycle.positive?
      store('submission.archived', submission, id, archived: archived_by(submission))
    end

    def enqueue_archived(submission)
      deliver_later(store_archived(submission))
    end

    # by: "sis" (the void endpoint), "policy-sync", or "staff" (archived in Agreements, on the page or by the API).
    def archived_by(submission)
      info = Records.archive_info(submission).to_h

      case info['kind']
      when 'sis' then { by: 'sis', reason: info['note'] }
      when 'policy-sync' then { by: 'policy-sync' }
      else { by: 'staff', reason: Records.archive_reason_text(info) }
      end
    end

    # PolicySync is archiving the form's template, which closes the signing page for everyone who has not signed. The
    # submission is archived too, so the SIS can ask for the version that replaced it. A form the whole family has
    # signed is left alone: staff restore the template to add the StevensED signature.
    def archive_replaced!(template)
      template.submissions.where(archived_at: nil, completed_at: nil).preload(:submitters).find_each do |submission|
        next unless Sis.sis_submission?(submission)

        # A signature takes the same lock (Sis.lock_for_signature!), so the last one counts or its signer is told.
        archived = submission.with_lock do
          next if submission.archived_at? || submission.completed_at? || Sis.family_signed?(submission)

          Records.archive!(submission, signer: submission.submitters.min_by(&:id), event_type: 'stevensed_archived',
                                       info: { 'kind' => 'policy-sync', 'reason' => 'replaced_version',
                                               'user_name' => 'StevensED Agreements' })
        end

        next unless archived

        WebhookUrls.enqueue_events(submission, 'submission.archived')
        enqueue_archived(submission)
      end
    end

    # Stores the event (once per id) and queues its delivery. An error while queueing is logged, and
    # StevensedSisSweepJob queues the stored event again.
    def record(type, submission, event_id)
      deliver_later(store(type, submission, event_id))
    end

    def store(type, submission, event_id, submitter: nil, archived: nil)
      return unless Sis.sis_submission?(submission)

      StevensedSisEvent.find_by(id: event_id) ||
        create_event(event_id, build(type, submission, event_id:, submitter:, archived:))
    end

    # The savepoint keeps a caller's transaction usable when another process stored the same event first.
    def create_event(event_id, payload)
      StevensedSisEvent.transaction(requires_new: true) do
        StevensedSisEvent.create!(id: event_id, event_type: payload['type'], payload:)
      end
    rescue ActiveRecord::RecordNotUnique
      StevensedSisEvent.find(event_id)
    end

    def deliver_later(event)
      return event if event.nil? || event.delivered_at? || !configured?

      StevensedSisEventJob.perform_async('event_id' => event.id)

      event
    rescue StandardError => e
      Rails.logger.error("StevensED SIS event #{event.id} stored but not queued: #{e.class}: #{e.message}")

      event
    end

    # -- The event -------------------------------------------------------------------------------------------------

    def build(type, submission, event_id:, submitter: nil, archived: nil, at: Time.current)
      submission = Submission.find(submission.id) # a fresh copy; the caller may still need its own
      completion = type.end_with?('.completed')

      {
        'schema' => SCHEMA_VERSION,
        'cycle' => SisLifecycle.cycle(submission).nonzero?,
        'id' => event_id,
        'type' => type,
        'created_at' => at.utc.iso8601,
        'request_id' => meta(submission, Sis::REQUEST_ID_KEY).to_s,
        'submission' => submission_json(submission),
        'student' => { 'sis_id' => meta(submission, Sis::STUDENT_ID_KEY).to_s },
        'signers' => signers(submission),
        'items' => completion ? items(submission) : {},
        'declined' => (declined(submission, submitter) if type == 'submitter.declined'),
        'archived' => (archived_json(archived) if type == 'submission.archived')
      }.compact
    end

    def meta(submission, key)
      submission.submitters.filter_map { |s| s.metadata.to_h[key].presence }.first
    end

    def submission_json(submission)
      form_key, form_version = Sis.form(submission)

      {
        'id' => submission.id,
        'form_key' => form_key,
        'form_version' => form_version,
        'template_id' => submission.template_id,
        'document_id' => Records.document_id(submission),
        'pdf_sha256' => submission.completed_at? ? pdf_hashes(submission) : [],
        'completed_at' => submission.completed_at&.utc&.iso8601,
        'archived_at' => submission.archived_at&.utc&.iso8601
      }.merge({ 'countersigned' => countersigned(submission) }.compact)
    end

    def pdf_hashes(submission)
      IdentityEvents.pdf_hashes(submission).select { |h| h.to_s.match?(SHA256) }
    end

    # "automatic" when Agreements completed the StevensED slot, "official" when a person did, otherwise left out.
    def countersigned(submission)
      office = Sis.staff_submitter(submission)

      return unless office&.completed_at?

      office.metadata.to_h[COUNTERSIGNED_KEY] == 'automatic' ? 'automatic' : 'official'
    end

    def signers(submission)
      roles = submission.template_submitters.to_a.index_by { |s| s['uuid'] }

      submission.submitters.sort_by(&:id).map do |s|
        { 'role' => roles.dig(s.uuid, 'name').to_s, 'person_id' => s.metadata.to_h[Sis::PERSON_ID_KEY],
          'submitter_id' => s.id, 'completed_at' => s.completed_at&.utc&.iso8601,
          'declined_at' => s.declined_at&.utc&.iso8601 }
      end
    end

    def declined(submission, submitter)
      return {} unless submitter

      role = submission.template_submitters.to_a.find { |s| s['uuid'] == submitter.uuid }&.dig('name')
      reason = submitter.submission_events.where(event_type: 'decline_form').order(:id).last&.data.to_h['reason']

      { 'role' => role, 'reason' => clean(reason) }.compact
    end

    def archived_json(archived)
      { 'by' => archived[:by], 'reason' => clean(archived[:reason]) }.compact
    end

    def clean(text)
      text.to_s.squish.first(REASON_LIMIT).presence
    end

    # -- Items -----------------------------------------------------------------------------------------------------

    def items(submission)
      case IdentityEvents.form_base(Sis.form(submission).first)
      when 'FRM-105' then court_order_items(submission)
      when IdentityEvents::CONSENT_FORM then child_copies_items(submission)
      else {}
      end
    end

    def court_order_items(submission)
      value = IdentityEvents.value_for(submission, COURT_ORDER_FIELD).to_s.strip

      return {} if value.blank?

      { 'court_order' => value.match?(NO_COURT_ORDER) ? 'none' : 'exists' }
    end

    def child_copies_items(submission)
      value = IdentityEvents.child_copies(IdentityEvents.value_for(submission, IdentityEvents::FRM108_FIELDS[:child_copies]))

      value.nil? ? {} : { 'child_copies' => value }
    end

    # -- Signing ---------------------------------------------------------------------------------------------------

    def headers_for(body, event_id:, key: secret, now: Time.current)
      ts = now.to_i.to_s

      { 'Content-Type' => 'application/json', Sis::TIMESTAMP_HEADER => ts,
        Sis::SIGNATURE_HEADER => Sis.signature(key, Sis.event_message(ts, body)), Sis::EVENT_ID_HEADER => event_id,
        'User-Agent' => 'StevensED Agreements' }
    end
  end
end
