# frozen_string_literal: true

# StevensED: a counter that ends every session and remember-me cookie of a user when it goes up (back-channel logout
# from auth.stevensed.org, or loss of access through provisioning). Zero leaves existing sessions untouched.
class AddStevensedSessionVersionToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :stevensed_session_version, :integer, default: 0, null: false
  end
end
