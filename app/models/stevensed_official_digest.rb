# frozen_string_literal: true

# StevensED: a day on which the list of SIS forms waiting for a StevensED official was emailed
# (Stevensed::OfficialDigest). Counts and submission IDs only.
class StevensedOfficialDigest < ApplicationRecord
  validates :sent_on, :sent_at, presence: true
end
