# frozen_string_literal: true

class SendSubmitterInvitationEmailJob
  include Sidekiq::Job

  def perform(params = {})
    submitter = Submitter.find(params['submitter_id'])

    return if closed?(submitter)
    return if submitter.submission.source == 'invite' && !Accounts.can_send_emails?(submitter.account, on_events: true)

    unless Accounts.can_send_invitation_emails?(submitter.account)
      Rollbar.warning("Skip email: #{submitter.account.id}") if defined?(Rollbar)

      return
    end

    reminder = params['reminder'] == true

    return if reminder && (submitter.viewer? || submitter.email.blank?)

    if Stevensed::Sis.sis_submitter?(submitter)
      return Stevensed::SisInvitations.deliver(submitter) unless reminder
      return unless submitter.sis_invitation_state == 'sent'
    end

    mail =
      if submitter.viewer?
        SubmitterMailer.invitation_view_email(submitter)
      else
        SubmitterMailer.invitation_email(submitter, reminder:)
      end

    Submitters::ValidateSending.call(submitter, mail)

    mail.deliver_now!

    SubmissionEvent.create!(submitter:, event_type: reminder ? 'send_reminder_email' : 'send_email')

    first_send = submitter.sent_at.nil?

    submitter.sent_at ||= Time.current
    submitter.save!

    Stevensed::Reminders.schedule(submitter) if first_send && !reminder
  end

  private

  def closed?(submitter)
    submitter.completed_at? || submitter.declined_at? || submitter.submission.archived_at? ||
      submitter.submission.expired? || submitter.template&.archived_at?
  end
end
