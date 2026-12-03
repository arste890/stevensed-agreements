# frozen_string_literal: true

# StevensED: one row per SIS signing request (POST /stevensed/sis/requests), so a repeated request_id returns the
# first answer and a reused request_id with a different body is refused. It holds the body's SHA-256 and the answer
# (submission and submitter IDs), never the body itself.
class CreateStevensedSisRequests < ActiveRecord::Migration[8.1]
  def change
    create_table :stevensed_sis_requests do |t|
      t.string :request_id, null: false
      t.string :body_sha256, null: false
      t.jsonb :response, null: false, default: {}
      t.timestamps
    end

    add_index :stevensed_sis_requests, :request_id, unique: true
  end
end
