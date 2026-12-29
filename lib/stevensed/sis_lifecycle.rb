# frozen_string_literal: true

module Stevensed
  # The form row serializes staff actions with signing and withdrawal. A restore
  # starts a new cycle even if the form is archived again in the same second.
  module SisLifecycle
    CYCLE = 'stevensed_sis_cycle'
    WITHDRAWN = 'stevensed_sis_withdrawn'
    Refused = Class.new(StandardError)

    module_function

    def cycle(submission)
      submission.preferences.to_h[CYCLE].to_i
    end

    def mark_withdrawn!(submission)
      return if submission.preferences.to_h[WITHDRAWN]

      submission.update!(preferences: submission.preferences.to_h.merge(WITHDRAWN => true))
    end

    def prepare_restore!(submission)
      prefs = submission.preferences.to_h
      kind = prefs.dig(Records::ARCHIVE_KEY, 'kind')
      if prefs[WITHDRAWN] || %w[sis policy-sync superseded].include?(kind)
        raise Refused, 'This form was withdrawn or replaced. Send a new form from the SIS.'
      end

      if submission.template&.archived_at? && !submission.completed_at? && !submission.submitters.any?(&:completed_at?)
        raise Refused, 'The template is archived. Send a new form from the SIS.'
      end

      submission.preferences = prefs.except(Records::ARCHIVE_KEY).merge(CYCLE => cycle(submission) + 1)
    end

    # Callers assign attributes inside the lock. Keep saved_changes available
    # for API webhooks and scheduling. A repeated archive keeps its first date.
    def update!(submission)
      restored = submission.transaction do
        sis = Sis.sis_submission?(submission)
        submission.lock! if sis
        prior = submission.archived_at
        yield sis
        submission.archived_at = prior if sis && prior && submission.archived_at?
        prepare_restore!(submission) if sis && prior && !submission.archived_at?
        submission.save!
        next unless sis && submission.saved_change_to_archived_at?

        if submission.archived_at?
          SisEvents.store_archived(submission)
          next
        end

        SisEvents.store('submission.restored', submission, "agr_#{submission.id}_restored_#{cycle(submission)}")
      end
      SisEvents.deliver_later(restored) if restored
      submission
    end

    # A template would cascade through its submissions without the per-form
    # signature and hold checks or the SIS removal event. Serialize with creation.
    def remove_template!(template)
      template.with_lock do
        signers = Submitter.where(submission_id: template.submissions.select(:id))
        if signers.where('metadata LIKE ?', "%\"#{Sis::SIS_KEY}\":true%").exists?
          raise Refused, 'This template has SIS forms. Keep it archived to preserve the forms and their signatures.'
        end

        template.destroy!
      end
    end

    # Interactive removal only. The scheduled retention process has its own
    # rules and disposal record. Never include the answers or signer details.
    def remove!(submission)
      return submission.destroy! unless Sis.sis_submission?(submission)

      event = submission.with_lock do
        if Retention.held?(submission) || submission.completed_at? || submission.submitters.any?(&:completed_at?)
          raise Refused, 'A form with a signature or a hold cannot be removed.'
        end

        id = "agr_#{submission.id}_removed"
        payload = { 'schema' => SisEvents::SCHEMA_VERSION, 'type' => 'submission.removed', 'id' => id,
                    'created_at' => Time.current.utc.iso8601, 'submission' => { 'id' => submission.id },
                    'request_id' => SisEvents.meta(submission, Sis::REQUEST_ID_KEY).to_s }
        stored = SisEvents.create_event(id, payload)
        submission.destroy!
        stored
      end
      SisEvents.deliver_later(event)
    end
  end
end
