# frozen_string_literal: true

module Stevensed
  # StevensED: the daily list of SIS forms waiting for a StevensED official (Stevensed::OfficialDigest). It carries
  # form names and codes, student IDs, waiting times, and links; never names, email addresses, dates of birth, or
  # field values.
  class OfficialDigestMailer < ApplicationMailer
    KIND_LABELS = {
      'verification' => "Verify the parent's identity, then sign",
      'countersign' => 'Fill in the StevensED section, then sign',
      'other' => 'Review, then sign'
    }.freeze

    def digest_email(to, items, now: Time.current)
      @items = items.group_by(&:kind).sort_by { |kind, _| KIND_LABELS.keys.index(kind) }
      @now = now
      forms = "#{items.size} #{'form'.pluralize(items.size)} to sign"
      @title = "You have #{forms}"
      @one = items.one?

      mail(to:, subject: "StevensED Agreements: #{forms}")
    end
  end
end
