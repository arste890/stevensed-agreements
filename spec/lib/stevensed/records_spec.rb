# frozen_string_literal: true

describe Stevensed::Records do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:old_template) { form_template('4.6') }
  let(:new_template) { form_template('4.7') }

  def form_template(version)
    template = create(:template, account:, author: staff, only_field_types: %w[text])
    template.update!(external_id: "FRM-108_v#{version}", name: "FRM-108 v#{version}",
                     submitters: [{ 'name' => 'Parent', 'uuid' => SecureRandom.uuid },
                                  { 'name' => 'StevensED', 'uuid' => SecureRandom.uuid }])
    template
  end

  def signed(template, parent_email, completed_at: Time.current, name: 'Parent')
    submission = create(:submission, template:, created_by_user: staff, completed_at:)
    create(:submitter, submission:, account:, uuid: template.submitters.first['uuid'], email: parent_email,
                       name:, completed_at:)
    create(:submitter, submission:, account:, uuid: template.submitters.second['uuid'], email: staff.email,
                       name: 'StevensED Admin', completed_at:)
    submission
  end

  def for_student(submission, student_id)
    submission.submitters.each do |s|
      s.update!(metadata: s.metadata.to_h.merge('stevensed_student_id' => student_id))
    end
    submission.reload
  end

  describe '.document_id' do
    it 'is the upper-case MD5 of the slug, as the audit trail and identity have it' do
      submission = signed(new_template, 'parent@example.org')
      submission.update!(slug: 'abc123')
      expect(described_class.document_id(submission)).to eq('E99A18C428CB38D5F260853678922E03')
      expect(described_class.document_id(submission)).to eq(Digest::MD5.hexdigest(submission.slug).upcase)
    end
  end

  describe '.supersede_earlier!' do
    it 'archives the same family\'s earlier version, links it and records an event' do
      earlier = for_student(signed(old_template, 'family@example.org', completed_at: 2.days.ago), 'S1')
      other_family = signed(old_template, 'other@example.org', completed_at: 2.days.ago)
      newer = for_student(signed(new_template, 'Family@Example.org'), 'S1')

      expect(described_class.supersede_earlier!(newer)).to eq([earlier])

      earlier.reload

      expect(earlier.archived_at).to be_present
      expect(described_class.archive_info(earlier)).to include('kind' => 'superseded',
                                                               'superseded_by_submission_id' => newer.id)
      event = earlier.submission_events.find_by!(event_type: 'stevensed_superseded')
      expect(event.submitter.email).to eq('family@example.org')
      expect(described_class.event_text(event, 'Parent')).to include("envelope #{newer.id}", 'version 4.7')
      expect(other_family.reload.archived_at).to be_nil
      expect(newer.reload.archived_at).to be_nil
    end

    it 'never links records through a staff countersigner' do
      earlier = signed(old_template, 'family@example.org', completed_at: 2.days.ago)
      newer = signed(new_template, 'someone-else@example.org')

      expect(described_class.supersede_earlier!(newer)).to be_empty
      expect(earlier.reload.archived_at).to be_nil
    end

    it 'never links families through the StevensED address when no account user has it' do
      earlier = signed(old_template, 'family@example.org', completed_at: 2.days.ago)
      newer = signed(new_template, 'someone-else@example.org')
      [earlier, newer].each { |s| s.submitters.max_by(&:id).update!(email: 'office@example.org') }

      expect(described_class.supersede_earlier!(newer.reload)).to be_empty
    end

    it 'keeps the earlier SIS form of a second child whose parent signs a newer version for the first' do
      earlier = signed(old_template, 'family@example.org', completed_at: 2.days.ago)
      newer = signed(new_template, 'family@example.org')
      { earlier => 'S1', newer => 'S2' }.each do |submission, student|
        submission.submitters.each do |s|
          s.update!(metadata: { 'stevensed_sis' => true, 'stevensed_student_id' => student })
        end
      end

      expect(described_class.supersede_earlier!(newer.reload)).to be_empty
    end

    it 'leaves a family form for staff when either form does not say which student it is for' do
      earlier = signed(old_template, 'family@example.org', completed_at: 2.days.ago)
      newer = for_student(signed(new_template, 'family@example.org'), 'S2')
      expect(described_class.supersede_earlier!(newer)).to be_empty

      for_student(earlier, 'S2')
      for_student(newer, nil)
      expect(described_class.supersede_earlier!(newer)).to be_empty
      expect(earlier.reload.archived_at).to be_nil
    end

    it 'supersedes the signer\'s own FRM-102 whichever student it was signed for' do
      [old_template, new_template].each { |t| t.update!(external_id: t.external_id.sub('FRM-108', 'FRM-102-M')) }
      earlier = for_student(signed(old_template, 'family@example.org', completed_at: 2.days.ago), 'S1')

      expect(described_class.supersede_earlier!(signed(new_template, 'family@example.org'))).to eq([earlier])
    end

    it 'supersedes an adult student\'s own form only when the same student signed both as the student' do
      [old_template, new_template].each do |t|
        roles = t.submitters.map { |s| s['name'] == 'Parent' ? s.merge('name' => 'Student') : s }
        t.update!(external_id: t.external_id.sub('FRM-108', 'FRM-103-A'), submitters: roles)
      end
      earlier = signed(old_template, 'student@example.org', completed_at: 2.days.ago)
      newer = signed(new_template, 'student@example.org')
      signer = newer.submitters.min_by(&:id)

      signer.update!(name: 'Someone Else')
      expect(described_class.supersede_earlier!(newer.reload)).to be_empty

      signer.update!(name: 'parent')
      newer.update!(template_submitters: new_template.submitters.map { |s| s.merge('name' => 'Payer 1') })
      expect(described_class.supersede_earlier!(newer.reload)).to be_empty

      newer.update!(template_submitters: new_template.submitters)
      expect(described_class.supersede_earlier!(newer.reload)).to eq([earlier])
    end

    # Two people who share one address, on the signer's own consents and on a two-parent registration.
    %w[FRM-102-M FRM-102-A FRM-103-M].each do |form|
      it "never replaces another person's #{form} signed with the same address" do
        [old_template, new_template].each { |t| t.update!(external_id: t.external_id.sub('FRM-108', form)) }
        earlier = for_student(signed(old_template, 'home@example.org', completed_at: 2.days.ago, name: 'Pat Lee'), 'S1')
        newer = for_student(signed(new_template, 'home@example.org', name: 'Kim Lee'), 'S1')

        expect(described_class.supersede_earlier!(newer)).to be_empty
        expect(earlier.reload.archived_at).to be_nil
        expect(described_class.newer_versions(earlier)).to be_empty

        newer.submitters.min_by(&:id).update!(name: ' pat  LEE ')
        expect(described_class.supersede_earlier!(newer.reload)).to eq([earlier])
      end
    end

    it 'tells two people with one address and one name apart by the person IDs the SIS sent' do
      earlier = for_student(signed(old_template, 'home@example.org', completed_at: 2.days.ago, name: 'Pat Lee'), 'S1')
      newer = for_student(signed(new_template, 'home@example.org', name: 'Pat Lee'), 'S1')
      { earlier => 'P1', newer => 'P2' }.each do |submission, person|
        signer = submission.submitters.min_by(&:id)
        signer.update!(metadata: signer.metadata.merge('stevensed_person_id' => person))
      end

      expect(described_class.supersede_earlier!(newer)).to be_empty
      expect(described_class.newer_versions(earlier)).to be_empty
    end

    it 'still knows a family that has its own account here' do
      create(:user, account:, role: User::CLIENT_ROLE, email: 'family@example.org')
      earlier = for_student(signed(old_template, 'family@example.org', completed_at: 2.days.ago), 'S1')
      newer = for_student(signed(new_template, 'family@example.org'), 'S1')

      expect(described_class.supersede_earlier!(newer)).to eq([earlier])
    end

    it 'still supersedes a form that is about no student' do
      [old_template, new_template].each { |t| t.update!(external_id: t.external_id.sub('FRM-108', 'FRM-601')) }
      earlier = signed(old_template, 'staff.member@example.org', completed_at: 2.days.ago)
      newer = signed(new_template, 'staff.member@example.org')

      expect(described_class.supersede_earlier!(newer)).to eq([earlier])
    end

    it 'leaves a newer version alone when an older one is completed later' do
      newer = signed(new_template, 'family@example.org', completed_at: 2.days.ago)
      older_signed_later = signed(old_template, 'family@example.org')

      expect(described_class.supersede_earlier!(older_signed_later)).to be_empty
      expect(newer.reload.archived_at).to be_nil
    end
  end

  describe '.archive_by_staff! and .unarchive!' do
    it 'keeps the reason and the user with the record and logs both steps' do
      record = signed(old_template, 'family@example.org')

      described_class.archive_by_staff!(record, user: staff, reason: 'duplicate', note: 'Sent twice')

      expect(record.reload.archived_at).to be_present
      expect(described_class.archive_info(record)).to include('kind' => 'staff', 'reason' => 'duplicate',
                                                              'note' => 'Sent twice')
      event = record.submission_events.find_by!(event_type: 'stevensed_archived')
      expect(described_class.event_text(event, nil)).to include('Duplicate: Sent twice')

      described_class.unarchive!(record, user: staff)

      expect(record.reload.archived_at).to be_nil
      expect(described_class.archive_info(record)).to be_nil
      expect(record.submission_events.exists?(event_type: 'stevensed_unarchived')).to be(true)
    end
  end
end
