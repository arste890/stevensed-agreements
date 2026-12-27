# frozen_string_literal: true

# StevensED: completes the StevensED slot of a SIS form once every family signer has signed
# (Stevensed::SisCountersign). ProcessSubmitterCompletionJob runs it in line, before it would invite the next signer,
# so the StevensED slot is not emailed an invitation it no longer needs; it is queued on its own only as a fallback.
class StevensedSisCountersignJob
  include Sidekiq::Job

  sidekiq_options queue: :default, retry: 10

  def perform(params = {})
    submission = Submission.find_by(id: params['submission_id'])

    Stevensed::SisCountersign.call_locked(submission) if submission
  end
end
