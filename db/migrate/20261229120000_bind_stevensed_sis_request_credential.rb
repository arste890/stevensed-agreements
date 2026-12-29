# frozen_string_literal: true

class BindStevensedSisRequestCredential < ActiveRecord::Migration[8.1]
  def change
    # No default or backfill. An older answer without proof of ownership must stay unavailable.
    add_column :stevensed_sis_requests, :credential_tag, :string
  end
end
