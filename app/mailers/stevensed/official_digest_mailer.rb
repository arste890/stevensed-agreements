# frozen_string_literal: true

module Stevensed
  # StevensED: the daily list of SIS forms waiting for a StevensED official (Stevensed::OfficialDigest). It carries
  # form names and codes, student IDs, the day each wait began, and links; never names, email addresses, dates of
  # birth, or field values.
  class OfficialDigestMailer < ApplicationMailer
    KIND_LABELS = {
      'verification' => 'Verify the parent’s identity, then sign',
      'countersign' => 'Fill in the StevensED section, then sign',
      'other' => 'Check the family’s answers, then sign'
    }.freeze

    # The day in Utah: a date stays true when the email is read later, and "3 days" would not.
    def self.date(time)
      I18n.l(time.in_time_zone(TIME_ZONE).to_date, format: '%B %-d', locale: :en)
    end

    def digest_email(to, items)
      items = items.sort_by(&:waiting_since)
      @items = items.group_by(&:kind) # the group with the longest wait comes first
      @title = "You have #{items.size} #{'form'.pluralize(items.size)} to sign"
      families = items.uniq(&:student_id).one? ? 'The family has' : 'Families have'
      @intro = "#{families} signed #{items.one? ? 'this form' : 'these forms'}."
      @preheader = "#{items.first.title} has been waiting since #{self.class.date(items.first.waiting_since)}."

      mail(to:, subject: "StevensED Agreements: #{@title.delete_prefix('You have ')}")
    end
  end
end
