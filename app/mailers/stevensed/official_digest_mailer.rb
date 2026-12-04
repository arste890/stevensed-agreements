# frozen_string_literal: true

module Stevensed
  # StevensED: the daily list of SIS forms waiting for a StevensED official (Stevensed::OfficialDigest). It carries
  # counts, form codes, SIS student IDs, waiting times, and links; never names, email addresses, dates of birth, or
  # field values.
  class OfficialDigestMailer < ApplicationMailer
    KIND_LABELS = {
      'verification' => 'Parent verification (FRM-108 section 11, FRM-301-U13 section 8)',
      'countersign' => 'Countersignature not completed automatically (FRM-103, FRM-104, FRM-201, FRM-202)',
      'other' => 'Other forms waiting for the StevensED signature'
    }.freeze

    def digest_email(to, items, counts, now: Time.current)
      @items = items.group_by(&:kind)
      @counts = counts
      @now = now
      @total = items.size

      mail(to:, subject: "StevensED Agreements: #{@total} #{@total == 1 ? 'form waits' : 'forms wait'} " \
                         'for a StevensED official')
    end
  end
end
