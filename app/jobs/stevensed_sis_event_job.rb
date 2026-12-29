# frozen_string_literal: true

# StevensED: delivers one stored event to the SIS (Stevensed::SisEvents). Every answer other than 2xx, including
# 400, 401, 413, and 422, and every network error raises, so Sidekiq retries on RETRY_DELAYS, about 72 hours in all.
# When the retries run out the event is logged as a dead letter; it stays in stevensed_sis_events, and the SIS's
# reconcile (GET /stevensed/sis/events) still serves it. When the URL or the secret is unset nothing is sent.
class StevensedSisEventJob
  include Sidekiq::Job

  DeliveryFailed = Class.new(StandardError)
  TIMEOUT = 15
  # Seconds before each retry: quickly at first, then every six hours; a little over 72 hours in all.
  RETRY_DELAYS = [30, 60, 120, 300, 600, 1_200, 1_800, 3_600, 7_200, 14_400, 14_400,
                  *Array.new(10, 21_600)].freeze

  sidekiq_options queue: :webhooks, retry: RETRY_DELAYS.size

  sidekiq_retry_in { |count, _exception| RETRY_DELAYS.fetch(count, RETRY_DELAYS.last) }

  sidekiq_retries_exhausted do |job, exception|
    event_id = job['args'].first.to_h['event_id']

    StevensedSisEvent.where(id: event_id).update_all(last_status: 'dead_letter')
    Rails.logger.error("StevensED SIS event DEAD LETTER #{event_id}: not delivered after 72 hours " \
                       "(#{exception&.message}); it stays available at GET /stevensed/sis/events")
  end

  def perform(params = {})
    event = StevensedSisEvent.find_by(id: params['event_id'])

    return if event.nil? || event.delivered_at?
    return unless Stevensed::SisEvents.configured?

    # An earlier event of the same submission goes first when it can, so a completion does not arrive before the
    # signatures it follows. One the SIS keeps refusing does not hold this one back.
    earlier_events(event).each { |earlier| deliver(earlier) }

    deliver(event)

    raise DeliveryFailed, "HTTP #{event.last_status}" unless event.delivered_at?
  end

  private

  def earlier_events(event)
    prefix = StevensedSisEvent.sanitize_sql_like(event.id[/\Aagr_\d+_/])

    StevensedSisEvent.where('id LIKE ?', "#{prefix}%").where(delivered_at: nil, created_at: ...event.created_at)
                     .order(:created_at, :id)
  end

  def deliver(event)
    status = post(JSON.generate(event.payload), event.id)

    event.update!(attempts: event.attempts + 1, last_status: status.to_s,
                  delivered_at: status.is_a?(Integer) && status.between?(200, 299) ? Time.current : nil)
  end

  def post(body, event_id)
    response = Faraday.post(Stevensed::SisEvents.url) do |req|
      req.headers.merge!(Stevensed::SisEvents.headers_for(body, event_id:))
      req.body = body
      req.options.timeout = TIMEOUT
      req.options.open_timeout = TIMEOUT
    end

    response.status
  rescue Faraday::Error => e
    e.class.name
  end
end
