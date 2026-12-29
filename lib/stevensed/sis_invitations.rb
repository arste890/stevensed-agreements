# frozen_string_literal: true

module Stevensed
  # Only SIS invitations use this state. A queued job is a wake-up, never evidence of a send.
  module SisInvitations
    COOLDOWN = 5.minutes

    module_function

    # Called inside request creation, before any work can reach the queue. Ordinary
    # submission creation fills in sent_at early. Here it means the first accepted email.
    def prepare!(signer, delivery)
      email = delivery == 'email'
      signer.update!(sent_at: nil, sis_invitation_state: email ? 'owed' : 'none',
                     sis_invitation_check_at: email ? COOLDOWN.from_now : nil)
    end

    # Read the current status for each stored ID on creation, repeat, and lookup.
    # A missing signer or an older row is never proof that an invitation was sent.
    def with_status(answer)
      forms = answer.fetch('forms')
      ids = forms.flat_map { |form| form.fetch('submitters').pluck('submitter_id') }
      states = Submitter.where(id: ids).pluck(:id, :sis_invitation_state, :sis_invitation_sent_at)
                        .to_h { |id, state, at| [id, [state, at]] }

      answer.merge('forms' => forms.map do |form|
        form.merge('submitters' => form.fetch('submitters').map do |signer|
          state, at = states[signer['submitter_id']]
          signer.merge('invitation' => state || 'uncertain', 'sent_at' => at&.utc&.iso8601)
        end)
      end)
    end

    def ready?(signer)
      return false unless Sis.sis_submitter?(signer)
      return false if signer.completed_at? || signer.declined_at? || signer.email.blank?
      return false if signer.submission.archived_at? || signer.submission.completed_at? ||
                      signer.submission.expired? || signer.template&.archived_at?

      return false if Sis.staff_role?(Consents.role_name(signer)) && SisCountersign.due?(signer.submission)

      Submitters.current_submitter_order?(signer)
    end

    # Only a staff member who saw the warning for this attempt can retry it.
    def request!(signer, confirmed_attempt: nil)
      enqueue = signer.submission.with_lock do
        signer.lock!
        next false unless ready?(signer)

        if confirmed_attempt.present?
          next false unless uncertain?(signer) && confirmed_attempt == signer.updated_at.utc.iso8601(6)
        else
          next false unless signer.sis_invitation_state.in?(%w[none sent])
          next false if signer.sis_invitation_sent_at && signer.sis_invitation_sent_at > COOLDOWN.ago
        end

        mark_owed(signer)
        signer.save!
      end
      queue(signer.id) if enqueue
      signer.reload
    end

    def uncertain?(signer)
      Sis.sis_submitter?(signer) && [nil, 'uncertain'].include?(signer.sis_invitation_state)
    end

    def mark_owed(signer)
      signer.assign_attributes(preferences: signer.preferences.to_h.merge('send_email' => true),
                               sis_invitation_state: 'owed', sis_invitation_check_at: COOLDOWN.from_now)
    end

    # Save the corrected address and its invitation together under the form lock.
    def correct_address(signer)
      return false unless Sis.sis_submitter?(signer) && signer.will_save_change_to_email? && signer.email.present?

      signer.slug = SecureRandom.base58(14) unless signer.will_save_change_to_slug?
      signer.sent_at = signer.sis_invitation_sent_at = nil
      mark_owed(signer)
      signer.sis_invitation_check_at = Time.current
      true
    end

    def queue_correction(signer)
      return "The invitation will go to the new address when it is this signer's turn." unless ready?(signer)

      if queue(signer.id)
        'The invitation is queued for the new address now.'
      else
        'The invitation is saved for the new address. We will try again within five minutes.'
      end
    end

    def notice(signer)
      case signer.sis_invitation_state
      when 'owed' then 'The invitation is waiting to be sent.'
      when 'sent' then "The last invitation was sent at #{signer.sis_invitation_sent_at.utc.iso8601}."
      when 'none' then 'This signer cannot be invited yet.'
      else 'We could not confirm delivery. Choose Send again next to this signer to retry.'
      end
    end

    def queue(id)
      QueueOutage.tolerate('SIS invitation') { SendSubmitterInvitationEmailJob.perform_async('submitter_id' => id) }
    end

    # Advance each check even when waiting on an earlier role, so a long queue
    # of second signers cannot starve later requests. No age limit on an owed send.
    def sweep(limit:)
      due = Submitter.joins(:submission).where(sis_invitation_state: 'owed', sis_invitation_check_at: ..Time.current,
                                               completed_at: nil, declined_at: nil,
                                               submissions: { completed_at: nil, archived_at: nil })
      due.order(:sis_invitation_check_at, :id).limit(limit).each do |signer|
        enqueue = signer.with_lock do
          next unless signer.sis_invitation_state == 'owed' && signer.sis_invitation_check_at <= Time.current

          signer.update!(sis_invitation_check_at: COOLDOWN.from_now)
          ready?(signer)
        end
        queue(signer.id) if enqueue
      rescue StandardError => e
        Rails.logger.error("SIS invitation recovery failed for signer #{signer.id}: #{e.class}")
      end
    end

    def deliver(signer)
      return unless signer.sis_invitation_state == 'owed' && ready?(signer)

      # Commit the claim before contacting the mail server. A second worker,
      # including a retry after a process exit, must leave an uncertain attempt alone.
      claimed_at = signer.with_lock do
        next unless signer.sis_invitation_state == 'owed' && ready?(signer)

        signer.update!(sis_invitation_state: 'uncertain', sis_invitation_check_at: Time.current)
        signer.reload.sis_invitation_check_at
      end
      return unless claimed_at

      # An address correction or a new attempt may have won the form lock.
      refusal = nil
      first = signer.submission.with_lock do
        signer.reload
        next unless signer.sis_invitation_state == 'uncertain' && signer.sis_invitation_check_at == claimed_at

        if ready?(signer)
          SisDelivery.transmit(signer) { |error| refusal = error }
          next record_delivery(signer) unless refusal
        end

        mark_owed(signer)
        signer.save!
        false
      end
      raise refusal if refusal # Commit the retry before Sidekiq sees the failure.

      Reminders.schedule(signer) if first
    end

    def record_delivery(signer)
      accepted = Time.current
      first = signer.sent_at.nil?
      SubmissionEvent.create!(submitter: signer, event_type: 'send_email')
      signer.update!(sent_at: signer.sent_at || accepted, sis_invitation_state: 'sent',
                     sis_invitation_sent_at: accepted, sis_invitation_check_at: nil)
      first
    end
  end
end
