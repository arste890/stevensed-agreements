# frozen_string_literal: true

require 'net/smtp'

module Stevensed
  # Track only this invitation. Mail interceptors can replace its delivery method
  # right before sending, so observe the actual SMTP session selected by Mail.
  module SisDelivery
    module Message
      attr_accessor :delivery_stage

      def delivery_method(...)
        super.tap do |transport|
          if transport.is_a?(Mail::SMTP) && !transport.is_a?(Transport)
            transport.extend(Transport)
            transport.invitation = self
            self.delivery_stage = :connecting
          end
        end
      end
    end

    module Transport
      attr_accessor :invitation

      private

      def build_smtp_session
        super.extend(Session).tap { |session| session.invitation = invitation }
      end
    end

    module Session
      attr_accessor :invitation

      # Net::SMTP yields only after the server accepts DATA. A lost connection
      # before that point cannot have delivered a copy. QUIT can fail after acceptance.
      def data(message)
        response = super() do |writer|
          invitation.delivery_stage = :sending
          writer.write(message)
        end
        invitation.delivery_stage = :accepted
        response
      end
    end

    module_function

    def transmit(signer)
      mail = signer.viewer? ? SubmitterMailer.invitation_view_email(signer) : SubmitterMailer.invitation_email(signer)
      Submitters::ValidateSending.call(signer, mail)
      message = mail.message.extend(Message)
      mail.deliver_now! || raise('Invitation delivery stopped')
    rescue StandardError => e
      # A lost connection during QUIT cannot undo the server's positive reply to DATA.
      return if message&.delivery_stage == :accepted && (e.is_a?(EOFError) || e.is_a?(Errno::ECONNRESET))

      raise if message && !refused?(message.delivery_stage, e)

      yield e
    end

    def refused?(stage, error)
      return false if stage == :accepted
      return true if stage == :connecting
      return true if error.is_a?(Net::SMTPError) && !error.is_a?(Net::SMTPUnknownError)

      stage.nil? && [SocketError, Net::OpenTimeout, Errno::ECONNREFUSED, Errno::EHOSTUNREACH,
                     Errno::ENETUNREACH].any? { |type| error.is_a?(type) }
    end
  end
end
