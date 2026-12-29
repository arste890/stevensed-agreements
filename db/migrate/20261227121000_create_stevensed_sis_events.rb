# frozen_string_literal: true

# StevensED: every event sent to the SIS (Stevensed::SisEvents), kept so the SIS's reconcile can read them for 400
# days, with its delivery state. The id is the event id ("agr_812_completed"). The payload is the event body, which
# carries references and the facts the SIS records, never form contents or PDFs.
class CreateStevensedSisEvents < ActiveRecord::Migration[8.1]
  def change
    create_table :stevensed_sis_events, id: :string do |t|
      t.string :event_type, null: false
      t.json :payload, null: false
      t.datetime :created_at, null: false
      t.datetime :delivered_at
      t.integer :attempts, null: false, default: 0
      t.string :last_status
    end

    add_index :stevensed_sis_events, %i[created_at id]
  end
end
