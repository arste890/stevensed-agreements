# frozen_string_literal: true

# StevensED: one row per day the list of SIS forms waiting for a StevensED official was emailed
# (Stevensed::OfficialDigest), so at most one email is sent a day. It holds counts and submission IDs only.
class CreateStevensedOfficialDigests < ActiveRecord::Migration[8.1]
  def change
    create_table :stevensed_official_digests do |t|
      t.date :sent_on, null: false
      t.datetime :sent_at, null: false
      t.jsonb :counts, null: false, default: {}
      t.jsonb :submission_ids, null: false, default: []
      t.timestamps
    end

    add_index :stevensed_official_digests, :sent_on, unique: true
  end
end
