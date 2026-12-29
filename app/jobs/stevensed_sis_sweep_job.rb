# frozen_string_literal: true

# StevensED: finds what was saved and never queued (the job queue was down, or a process stopped between the two): SIS
# events that were never sent, signatures whose completion was never queued, and automatic countersignatures whose
# completion never finished. Sidekiq's heartbeat queues it every five minutes (config/initializers/sidekiq.rb), so it
# runs again as soon as the queue is back.
class StevensedSisSweepJob
  include Sidekiq::Job

  EVERY = 5.minutes
  LOOK_BACK = 30.days
  LIMIT = 200

  sidekiq_options queue: :default, retry: false

  def self.beat(now = Process.clock_gettime(Process::CLOCK_MONOTONIC))
    return if @last_beat && now - @last_beat < EVERY

    perform_async
    @last_beat = now
  end

  def perform
    Stevensed::SisInvitations.sweep(limit: LIMIT)
    window = LOOK_BACK.ago..EVERY.ago

    # An event with an attempt is Sidekiq's to retry (StevensedSisEventJob).
    StevensedSisEvent.where(delivered_at: nil, attempts: 0, created_at: window).order(:created_at).limit(LIMIT)
                     .each { |event| Stevensed::SisEvents.deliver_later(event) }

    lost_completions(window).each do |signer|
      next unless claim(signer)

      Submissions.maybe_update_completed_at(signer.submission)
      ProcessSubmitterCompletionJob.perform_async('submitter_id' => signer.id)
      SearchEntries.enqueue_reindex(signer)
    end

    Submitter.where('metadata LIKE ?', "%\"#{Stevensed::SisEvents::COUNTERSIGNED_KEY}\":\"automatic\"%")
             .where(completed_at: window).preload(:submission)
             .find_each { |office| Stevensed::SisCountersign.resume(office.submission) }
  end

  private

  # Every web server process sweeps, so one of them takes the signer. A claim ends after an hour, in case that process
  # stopped before it queued the job.
  def claim(signer)
    signer.with_lock do
      claimed_at = signer.preferences.to_h[Stevensed::SisCountersign::CLAIMED_KEY]&.to_time
      next if claimed_at && claimed_at > Stevensed::SisCountersign::CLAIM_FOR.ago
      next if CompletedSubmitter.exists?(submitter_id: signer.id) # its completion started after the list was read

      signer.update!(preferences: signer.preferences.to_h.merge(
        Stevensed::SisCountersign::CLAIMED_KEY => Time.current.iso8601
      ))
    end
  end

  # The completion job writes its CompletedSubmitter first and shares this job's queue, so one that is only waiting
  # has started by the time this runs. SIS_KEY is set on SIS forms only. SisCountersign.resume has the automatic ones.
  def lost_completions(window)
    Submitter.where('metadata LIKE ?', "%\"#{Stevensed::Sis::SIS_KEY}\":true%").where(completed_at: window)
             .where.not(id: CompletedSubmitter.select(:submitter_id))
             .where(submission_id: Submission.where(archived_at: nil).select(:id))
             .order(:completed_at).limit(LIMIT).preload(:submission)
             .reject { |s| s.metadata.to_h[Stevensed::SisEvents::COUNTERSIGNED_KEY] == 'automatic' }
  end
end
