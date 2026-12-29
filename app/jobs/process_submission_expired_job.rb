# frozen_string_literal: true

class ProcessSubmissionExpiredJob
  include Sidekiq::Job

  def perform(params = {})
    submission = Submission.find_by(id: params['submission_id'])

    return unless submission

    unless Stevensed::Sis.sis_submission?(submission)
      expire(submission, params['expire_at'])
      return
    end

    # A scheduled job and a sweep can arrive together. Check the date and
    # event again under the same lock used for signing and withdrawal.
    submission.with_lock do
      next unless submission.expired?
      next if StevensedSisEvent.exists?(id: "agr_#{submission.id}_expired")

      expire(submission, params['expire_at'])
    end
  end

  private

  def expire(submission, expected)
    return if submission.archived_at?
    return if submission.template&.archived_at?
    return if submission.submitters.where.not(declined_at: nil).exists?
    return if submission.completed_at?
    return if Stevensed::Sis.family_signed?(submission) # StevensED: only StevensED's own signature is left
    return if expected && submission.expire_at&.to_i != expected

    WebhookUrls.enqueue_events(submission, 'submission.expired')

    Stevensed::SisEvents.enqueue_expired(submission) # StevensED: event for the SIS
  end
end
