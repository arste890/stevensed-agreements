# frozen_string_literal: true

class TrackStevensedSisInvitations < ActiveRecord::Migration[8.1]
  def change
    # One invitation per signer. A null state is a pre-migration or non-SIS record.
    add_column :submitters, :sis_invitation_state, :string
    add_column :submitters, :sis_invitation_sent_at, :datetime
    add_column :submitters, :sis_invitation_check_at, :datetime
    add_index :submitters, %i[sis_invitation_state sis_invitation_check_at], name: 'index_submitters_sis_invitations'
  end
end
