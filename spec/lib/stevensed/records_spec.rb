# frozen_string_literal: true

describe Stevensed::Records do
  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:old_template) { form_template('4.6') }
  let(:new_template) { form_template('4.7') }

  def form_template(version, key = 'FRM-108', names = ['1. Student legal name', '1. Student date of birth'])
    stevensed_form_template(account:, author: staff, external_id: "#{key}_v#{version}",
                            fields: names.map { |name| ['Parent', 'text', name] })
  end

  def signed(template, parent_email, completed_at: Time.current, student: 'Sample One', birth: nil, student_id: nil)
    values = { '1. Student legal name' => student, '1. Student date of birth' => birth }.compact
    metadata = { Stevensed::IdentityEvents::STUDENT_ID_KEY => student_id }.compact

    stevensed_envelope(template, family_email: parent_email, staff_email: staff.email,
                                 values:, metadata:, completed_at:)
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
    let(:contact) { build(:submitter).email }

    it 'keeps ordinary replacement independent of the SIS signer name check' do
      earlier = signed(old_template, contact, student_id: 'S1')
      newer = signed(new_template, contact, student_id: 'S1')
      earlier.submitters.min_by(&:id).update!(name: 'Sample One')
      newer.submitters.min_by(&:id).update!(name: 'Sample Two')

      expect(described_class.newer_versions(earlier.reload)).to be_empty
      expect(described_class.supersede_earlier!(newer.reload)).to eq([earlier])
    end

    %i[earlier newer].each do |origin|
      it "requires the signer match when only the #{origin} form came from the SIS" do
        earlier = signed(old_template, contact, student_id: 'S1')
        newer = signed(new_template, contact, student_id: 'S1')
        signer = (origin == :earlier ? earlier : newer).submitters.min_by(&:id)
        signer.update!(metadata: signer.metadata.merge(Stevensed::Sis::SIS_KEY => true))
        earlier.submitters.min_by(&:id).update!(name: 'Sample One')
        newer.submitters.min_by(&:id).update!(name: 'Sample Two')

        expect(described_class.supersede_earlier!(newer.reload)).to be_empty
        expect(earlier.reload.archived_at).to be_nil
      end
    end

    it 'keeps siblings, twins, changed names and unknown students active' do
      birth = '2017-04-01'
      older = [
        signed(old_template, contact, student: 'Sample Two', birth:),
        signed(old_template, contact, student: 'Sample Previous', birth:),
        signed(old_template, contact, birth: '2016-04-01'),
        signed(old_template, contact, student: '  ')
      ]
      newer = signed(new_template, contact, birth:)

      expect(described_class.supersede_earlier!(newer)).to be_empty
      expect(older.map { |record| record.reload.archived_at }).to all(be_nil)
    end

    it 'compares IDs when both exist and otherwise checks the entered name and available birth dates' do
      same_id = signed(old_template, contact, student_id: 'student-1', student: nil)
      other_id = signed(old_template, contact, student_id: 'student-2')
      same_name = signed(old_template, contact, student: '  SAMPLE  one  ')
      newer = signed(new_template, contact, student_id: 'student-1', birth: '2017-04-01')

      expect(described_class.supersede_earlier!(newer)).to contain_exactly(same_id, same_name)
      expect(other_id.reload.archived_at).to be_nil
    end

    it 'keeps the earlier form when the new one has no student or a different parent signed it' do
      earlier = signed(old_template, contact)
      expect(described_class.supersede_earlier!(signed(new_template, contact, student: nil))).to be_empty
      expect(described_class.supersede_earlier!(signed(new_template, build(:submitter).email))).to be_empty
      expect(earlier.reload.archived_at).to be_nil
    end

    it 'uses the standalone FRM-105 legal name field for each student' do
      sign = lambda do |template, student|
        stevensed_envelope(template, family_email: contact, staff_email: staff.email,
                                     values: { '1. Legal name' => student }, completed_at: Time.zone.local(2026, 10, 1))
      end
      old = form_template('1.0', 'FRM-105-M', ['1. Legal name'])
      earlier = sign.call(old, 'Sample One')
      sibling = sign.call(old, 'Sample Two')
      newer = sign.call(form_template('2.0', 'FRM-105-M', ['1. Legal name']), 'Sample One')

      expect(described_class.supersede_earlier!(newer)).to eq([earlier])
      expect(sibling.reload.archived_at).to be_nil
    end

    [
      ['FRM-201-M', '1. Student legal name', '1. Academic term', '1. Course'],
      ['FRM-202-M', '1. Student', '1. Academic Term', '1. Term invoice number'],
      ['FRM-303-M', '1. Student name', '1. First Term to which this release applies', '1. Performance Course']
    ].each do |form, student, term, detail|
      it "requires the same term and #{detail} for #{form}" do
        fields = [student, term, detail]
        old = form_template('1.0', form, fields)
        current = form_template('2.0', form, fields)
        sign = lambda do |template, season, item|
          values = { student => 'Sample One', term => season, detail => item }.compact
          stevensed_envelope(template, family_email: contact, staff_email: staff.email, values:)
        end

        same = sign.call(old, 'Fall 2026', 'REF-1')
        sign.call(old, 'Spring 2026', 'REF-1')
        sign.call(old, 'Fall 2026', 'REF-2')
        sign.call(old, nil, 'REF-1')
        sign.call(old, 'Fall 2026', nil)

        expect(described_class.supersede_earlier!(sign.call(current, nil, 'REF-1'))).to be_empty
        expect(described_class.supersede_earlier!(sign.call(current, 'Fall 2026', nil))).to be_empty
        expect(described_class.supersede_earlier!(sign.call(current, 'Fall 2026', 'REF-1'))).to eq([same])
      end
    end

    it 'keeps earlier school years and forms missing a year' do
      fields = ['1. Student legal name', '1. Academic year']
      old = form_template('1.0', 'FRM-106-M', fields)
      current = form_template('2.0', 'FRM-106-M', fields)
      sign = lambda do |template, year|
        values = { fields.first => 'Sample One', fields.last => year }.compact
        stevensed_envelope(template, family_email: contact, staff_email: staff.email, values:)
      end

      same = sign.call(old, '2026-2027')
      sign.call(old, '2025-26')
      sign.call(old, nil)
      expect(described_class.supersede_earlier!(sign.call(current, nil))).to be_empty
      expect(described_class.supersede_earlier!(sign.call(current, '2026-27'))).to eq([same])
    end

    %w[FRM-109 FRM-401 FRM-402 FRM-403 FRM-404].each do |form|
      it "keeps separate requests for #{form} active across versions" do
        earlier = signed(form_template('1.0', form), contact, student_id: 'sample-id')
        newer = signed(form_template('2.0', form), contact, student_id: 'sample-id')

        expect(described_class.supersede_earlier!(newer)).to be_empty
        expect(earlier.reload.archived_at).to be_nil
      end
    end

    it 'keeps an earlier FRM-403 invoice when a different invoice is signed' do
      field = '1. Invoice or statement number'
      sign = lambda do |version, invoice|
        template = form_template(version, 'FRM-403-M', ['1. Student legal name', field])
        stevensed_envelope(template, family_email: contact, staff_email: staff.email,
                                     values: { '1. Student legal name' => 'Sample One', field => invoice })
      end
      earlier = sign.call('5.0', 'INV-1')
      newer = sign.call('6.0', 'INV-2')

      expect(described_class.supersede_earlier!(newer)).to be_empty
      expect(earlier.reload.archived_at).to be_nil
    end

    it 'keeps signer-only replacement for FRM-102' do
      earlier = signed(form_template('1.0', 'FRM-102-M'), contact, student: nil)
      newer = signed(form_template('2.0', 'FRM-102-M'), contact, student: nil)

      expect(described_class.supersede_earlier!(newer)).to eq([earlier])
    end

    it 'checks the second student on a SIS FRM-104 even with matching IDs and signers' do
      fields = ['1. Student 1 legal name', '1. Student 2 legal name (if any)']
      sign = lambda do |version, second|
        template = form_template(version, 'FRM-104-M', fields)
        metadata = { Stevensed::Sis::SIS_KEY => true, Stevensed::Sis::STUDENT_ID_KEY => 'S1' }
        values = { fields.first => 'Sample One', fields.last => second }
        form = stevensed_envelope(template, family_email: contact, staff_email: staff.email, values:, metadata:)
        form.submitters.min_by(&:id).update!(name: 'Sample Parent')
        form.reload
      end
      earlier = sign.call('1.0', 'Sample Two')

      expect(described_class.supersede_earlier!(sign.call('2.0', 'Sample Three'))).to be_empty
      expect(earlier.reload.archived_at).to be_nil
      expect(described_class.supersede_earlier!(sign.call('2.0', 'Sample Two'))).to eq([earlier])
    end

    it 'requires the same set of students on FRM-104, in either order' do
      fields = ['1. Student 1 legal name', '1. Student 2 legal name (if any)']
      old = form_template('1.0', 'FRM-104-M', fields)
      current = form_template('2.0', 'FRM-104-M', fields)
      sign = lambda do |template, *students|
        stevensed_envelope(template, family_email: contact, staff_email: staff.email, values: fields.zip(students).to_h)
      end
      malformed = sign.call(old, 42, 'First')
      pair = sign.call(old, 'First', 'Second')
      single = sign.call(old, 'First')
      different = sign.call(old, 'First', 'Third')

      expect(described_class.supersede_earlier!(sign.call(current, 'First'))).to eq([single])
      smaller = sign.call(old, 'Second')
      expect(described_class.supersede_earlier!(sign.call(current, ' second ', 'FIRST'))).to eq([pair])
      expect(malformed.reload.archived_at).to be_nil
      expect(smaller.reload.archived_at).to be_nil
      expect(different.reload.archived_at).to be_nil
    end

    it 'never automatically replaces a packet or uses one as a replacement' do
      earlier = signed(old_template, contact)
      template = stevensed_template_from_map(account:, author: staff,
                                             map: 'First-Time-Enrollment-Under-13-M_354e6b3f.json',
                                             external_id: 'First-Time-Enrollment-Under-13-M@7113db4d729a')
      packet = signed(template, contact)

      expect(described_class.supersede_earlier!(packet)).to be_empty
      expect(described_class.supersede_earlier!(signed(new_template, contact))).to eq([earlier])
      expect(packet.reload.archived_at).to be_nil
    end

    it 'archives the same family\'s earlier version, links it and records an event' do
      earlier = signed(old_template, 'family@example.org', completed_at: 2.days.ago)
      other_family = signed(old_template, 'other@example.org', completed_at: 2.days.ago)
      newer = signed(new_template, 'Family@Example.org')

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
