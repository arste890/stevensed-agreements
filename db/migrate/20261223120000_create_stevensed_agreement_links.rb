# frozen_string_literal: true

# StevensED: which auth.stevensed.org account a signed form belongs to (Stevensed::AgreementLinks). It sits beside the
# signed record, which is never changed, and goes away with it when the record is disposed of (on_delete: :cascade).
class CreateStevensedAgreementLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :stevensed_agreement_links do |t|
      t.references :submitter, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.string :issuer, null: false
      t.string :subject, null: false
      t.string :email, null: false
      t.timestamps

      t.index %i[issuer subject]
    end
  end
end
