# frozen_string_literal: true

# StevensED: a SIS signing request already answered (Stevensed::SisRequests). Holds the request_id, the SHA-256 of
# the raw body, and the answer that was given, so a repeat gets the same answer.
class StevensedSisRequest < ApplicationRecord
  validates :request_id, :body_sha256, presence: true

  # The ID has no row to lock until creation commits. Both operations take this lock before reading the
  # answer, including while planning the forms. Never infer absence from an uncommitted write.
  def self.with_request_lock(request_id, lookup: false)
    transaction do
      connection_pool.with_connection do |conn|
        if conn.adapter_name == 'PostgreSQL'
          key = Digest::SHA256.digest("stevensed-sis-request:#{request_id}").unpack1('q>')
          sql = sanitize_sql_array(['SELECT pg_try_advisory_xact_lock(?)', key])
          next unless uncached { conn.select_value(sql) }
        elsif lookup
          next
        end

        yield
      end
    end
  end

  def self.credential_tag(request_id)
    secret = Stevensed::Sis.secret
    Stevensed::Sis.signature(secret, "sis-request-owner:#{request_id}") if secret
  end

  # A receipt without forms closes an unanswered ID to a delayed creation.
  def retired?
    response['status'] == 'retired'
  end

  def matches?(digest)
    credential_tag.present? &&
      ActiveSupport::SecurityUtils.secure_compare(credential_tag, self.class.credential_tag(request_id).to_s) &&
      ActiveSupport::SecurityUtils.secure_compare(body_sha256, digest)
  end

  # Allow only the task identifiers needed to record the send, even if creation later returns more details.
  def task_forms
    Stevensed::SisInvitations.with_status(response).fetch('forms').map do |form|
      signers = form.fetch('submitters').map do |signer|
        signer.slice('submitter_id', 'role', 'person_id', 'invitation', 'sent_at')
      end
      form.slice('form_key', 'form_version', 'submission_id', 'document_id').merge('submitters' => signers)
    end
  end
end
