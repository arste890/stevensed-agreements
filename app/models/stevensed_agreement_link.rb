# frozen_string_literal: true

# StevensED: a signed form that belongs to one auth.stevensed.org account (see Stevensed::AgreementLinks).
class StevensedAgreementLink < ApplicationRecord
  belongs_to :submitter

  validates :issuer, :subject, :email, presence: true
end
