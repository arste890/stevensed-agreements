# frozen_string_literal: true

module Stevensed
  # StevensED: what follows a change that is already saved. When the job queue cannot be reached, the change still
  # stands, so the request answers success: an email goes out at once instead, and anything else is logged.
  module QueueOutage
    module_function

    def tolerate(what)
      yield
    rescue RedisClient::Error => e
      Rails.logger.error("StevensED: #{what} not queued: #{e.class}")

      nil
    end

    def email(message)
      message.deliver_later!
    rescue RedisClient::Error
      begin
        message.deliver_now
      rescue StandardError => e
        Rails.logger.error("StevensED: #{message.subject} not sent: #{e.class}")
      end
    end
  end
end
