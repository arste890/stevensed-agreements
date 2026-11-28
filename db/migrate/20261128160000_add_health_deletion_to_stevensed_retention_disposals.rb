# frozen_string_literal: true

# StevensED: under INF-002 §3.7(d) (January 2027), FRM-105 is not disposed of whole. Its health and emergency
# information is deleted and the signed document and audit log are regenerated without it; the signature record is
# kept. The row records the action, how many entries were deleted, and the fingerprints of the documents before.
class AddHealthDeletionToStevensedRetentionDisposals < ActiveRecord::Migration[8.1]
  def change
    change_table :stevensed_retention_disposals, bulk: true do |t|
      t.string :action, null: false, default: 'health_information_deleted'
      t.integer :fields_deleted, null: false, default: 0
      t.jsonb :original_pdf_sha256, null: false, default: []
      t.string :original_audit_sha256
    end
  end
end
