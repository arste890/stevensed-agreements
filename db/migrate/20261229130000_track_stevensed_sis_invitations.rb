# frozen_string_literal: true

class TrackStevensedSisInvitations < ActiveRecord::Migration[8.1]
  def change
    # Event IDs distinguish signers even when the address changes twice in one second.
    add_column :submitter_versions, :sis_last_event_id, :bigint

    # One invitation per signer. A null state is a pre-migration or non-SIS record.
    add_column :submitters, :sis_invitation_state, :string
    add_column :submitters, :sis_invitation_sent_at, :datetime
    add_column :submitters, :sis_invitation_check_at, :datetime
    add_column :submitters, :sis_invitation_failures, :integer, default: 0, null: false
    add_column :submitters, :sis_invitation_retry_at, :datetime
    add_index :submitters, %i[sis_invitation_state sis_invitation_check_at], name: 'index_submitters_sis_invitations'
  end
end
