# frozen_string_literal: true

# StevensED: a SIS signing request already answered (Stevensed::SisRequests). Holds the request_id, the SHA-256 of
# the raw body, and the answer that was given, so a repeat gets the same answer.
class StevensedSisRequest < ApplicationRecord
  validates :request_id, :body_sha256, presence: true
end
