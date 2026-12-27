# frozen_string_literal: true

# StevensED: finds what was saved and never queued (the job queue was down, or a process stopped between the two): SIS
# events that were never sent, and automatic countersignatures whose completion never finished. Sidekiq's heartbeat
# queues it every five minutes (config/initializers/sidekiq.rb), so it runs again as soon as the queue is back.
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
    window = LOOK_BACK.ago..EVERY.ago

    # An event with an attempt is Sidekiq's to retry (StevensedSisEventJob).
    StevensedSisEvent.where(delivered_at: nil, attempts: 0, created_at: window).order(:created_at).limit(LIMIT)
                     .each { |event| Stevensed::SisEvents.deliver_later(event) }

    Submitter.where('metadata LIKE ?', "%\"#{Stevensed::SisEvents::COUNTERSIGNED_KEY}\":\"automatic\"%")
             .where(completed_at: window).preload(:submission)
             .find_each { |office| Stevensed::SisCountersign.resume(office.submission) }
  end
end
