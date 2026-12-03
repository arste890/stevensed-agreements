# frozen_string_literal: true

# StevensED: an event for the SIS (Stevensed::SisEvents) and its delivery state. Served by GET /stevensed/sis/events
# for 400 days.
class StevensedSisEvent < ApplicationRecord
  RETENTION = 400.days

  validates :id, :event_type, :payload, presence: true
end
