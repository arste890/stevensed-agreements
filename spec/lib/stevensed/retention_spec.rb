# frozen_string_literal: true

describe Stevensed::Retention do
  let(:account) { create(:account, timezone: 'America/Denver') }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:frm105_fields) do
    [['Parent', 'text', '1. Legal name'],
     ['Parent', 'text', '4. Row 1 — Name'],
     ['Parent', 'text', '5. Full name — Emergency contact 1'],
     ['Parent', 'text', '6. Allergies (food, medication, insect, latex, other)'],
     ['Parent', 'text', '8. Medication name']]
  end
  let(:frm105_values) do
    { '1. Legal name' => 'Sam Student', '4. Row 1 — Name' => 'Aunt Jo',
      '5. Full name — Emergency contact 1' => 'Grandpa Lee',
      '6. Allergies (food, medication, insect, latex, other)' => 'Peanuts', '8. Medication name' => 'EpiPen' }
  end
  let(:frm105) do
    stevensed_form_template(account:, author: staff, external_id: 'FRM-105-M_v4.1', fields: frm105_fields,
                            roles: %w[Parent])
  end

  def signed_frm105(completed_at)
    stevensed_envelope(frm105, family_email: 'pat@family.test', staff_email: staff.email, completed_at:,
                               values: frm105_values)
  end

  def stored_values(submission)
    submission.reload.submitters.flat_map { |s| s.values.values }
  end

  describe 'period' do
    it 'ends 3 years after 31 December of the year in which the academic year the form covers ends' do
      submission = signed_frm105(Time.zone.parse('2026-10-01 12:00'))

      expect(described_class.frm105_period_end(submission)).to eq(Date.new(2030, 12, 31))
    end

    it 'counts a form completed from January to May in the academic year ending that summer' do
      expect(described_class.academic_year_end_year(Date.new(2027, 3, 1))).to eq(2027)
    end

    it 'counts a form completed from June onwards in the next academic year, so deletion is never early' do
      expect(described_class.academic_year_end_year(Date.new(2027, 6, 1))).to eq(2028)
    end
  end

  describe 'health and emergency fields' do
    it 'covers sections 5 to 8 of the Minor Student version and 2 to 5 of the Adult Student version' do
      expect(described_class.health_field?('6. Allergies', :minor, envelope: false)).to be(true)
      expect(described_class.health_field?('4. Row 1 — Name', :minor, envelope: false)).to be(false)
      expect(described_class.health_field?('3. Allergies', :adult, envelope: false)).to be(true)
      expect(described_class.health_field?('1. Legal name', :adult, envelope: false)).to be(false)
      expect(described_class.health_field?('105 7. I authorize', :minor, envelope: true)).to be(true)
      expect(described_class.health_field?('103 6. Payment', :minor, envelope: true)).to be(false)
    end
  end

  describe 'sweep' do
    it 'only reports by default' do
      submission = signed_frm105(Time.zone.parse('2026-10-01 12:00'))

      result = described_class.sweep(today: Date.new(2031, 1, 1))

      expect(result['due']).to eq([{ 'submission_id' => submission.id, 'period_ended_on' => '2030-12-31' }])
      expect(stored_values(submission)).to include('Peanuts')
    end

    it 'leaves a record whose period has not ended' do
      submission = signed_frm105(Time.zone.parse('2026-10-01 12:00'))

      result = described_class.sweep(apply: true, today: Date.new(2030, 12, 31))

      expect(result['counts']['deleted']).to eq(0)
      expect(stored_values(submission)).to include('Peanuts')
    end

    it 'deletes only the health and emergency information, keeps the signed record, and records the deletion' do
      submission = signed_frm105(Time.zone.parse('2026-10-01 12:00'))
      allow(Submissions::GenerateResultAttachments).to receive(:call)
      allow(Submissions::GenerateAuditTrail).to receive(:call)

      result = described_class.sweep(apply: true, today: Date.new(2031, 1, 1))

      expect(result['counts']['deleted']).to eq(1)
      expect(Submission.exists?(submission.id)).to be(true)
      expect(stored_values(submission)).to contain_exactly('Sam Student', 'Aunt Jo')
      expect(Submissions::GenerateResultAttachments).to have_received(:call).once
      expect(Submissions::GenerateAuditTrail).to have_received(:call).once

      record = StevensedRetentionDisposal.find_by!(submission_id: submission.id)
      expect(record).to have_attributes(action: 'health_information_deleted', fields_deleted: 3,
                                        form_key: 'FRM-105-M', form_version: '4.1',
                                        completed_on: Date.new(2026, 10, 1), period_ended_on: Date.new(2030, 12, 31))
      expect(record.attributes.to_json).not_to include('Sam Student', 'Peanuts', 'pat@family.test')
      expect(submission.submission_events.pluck(:event_type)).to include('stevensed_health_deleted')

      expect(described_class.sweep(apply: true, today: Date.new(2031, 1, 1))['counts'].values.sum).to eq(0)
    end

    it 'deletes the FRM-105 entries inside a combined envelope and leaves the other forms' do
      envelope = stevensed_form_template(account:, author: staff, external_id: 'First-Time-Enrollment-M@abc123',
                                         fields: [['Parent', 'text', '103 1. Student name'],
                                                  ['Parent', 'text', '105 6. Allergies']], roles: %w[Parent])
      submission = stevensed_envelope(envelope, family_email: 'pat@family.test', staff_email: staff.email,
                                                completed_at: Time.zone.parse('2026-10-01 12:00'),
                                                values: { '103 1. Student name' => 'Sam Student',
                                                          '105 6. Allergies' => 'Peanuts' })
      allow(Submissions::GenerateResultAttachments).to receive(:call)
      allow(Submissions::GenerateAuditTrail).to receive(:call)

      described_class.sweep(apply: true, today: Date.new(2031, 1, 1))

      expect(stored_values(submission)).to eq(['Sam Student'])
    end

    it 'never deletes anything from a record on a litigation hold' do
      submission = signed_frm105(Time.zone.parse('2026-10-01 12:00'))
      described_class.place_hold!(submission, user: staff, note: 'Matter 2030-04')

      result = described_class.sweep(apply: true, today: Date.new(2031, 1, 1))

      expect(result['held'].pluck('submission_id')).to eq([submission.id])
      expect(stored_values(submission)).to include('Peanuts')
      expect { described_class.delete_health_information!(submission.reload, period_end: Date.new(2030, 12, 31)) }
        .to raise_error(ArgumentError)
    end

    it 'deletes the health information once the hold is released' do
      submission = signed_frm105(Time.zone.parse('2026-10-01 12:00'))
      described_class.place_hold!(submission, user: staff, note: 'Matter 2030-04')
      described_class.release_hold!(submission.reload, user: staff)
      allow(Submissions::GenerateResultAttachments).to receive(:call)
      allow(Submissions::GenerateAuditTrail).to receive(:call)

      expect(submission.submission_events.pluck(:event_type)).to include('stevensed_hold_placed',
                                                                         'stevensed_hold_released')

      described_class.sweep(apply: true, today: Date.new(2031, 1, 1))

      expect(stored_values(submission)).not_to include('Peanuts')
    end

    it 'leaves an unfinished record alone' do
      submission = signed_frm105(Time.zone.parse('2026-10-01 12:00'))
      submission.submitters.first.update!(completed_at: nil)

      result = described_class.sweep(apply: true, today: Date.new(2031, 1, 1))

      expect(result['counts'].values.sum).to eq(0)
    end

    it 'never touches other forms' do
      other = stevensed_form_template(account:, author: staff, external_id: 'FRM-103-M_v7.1',
                                      fields: [['Parent', 'text', '6. Something']], roles: %w[Parent])
      submission = stevensed_envelope(other, family_email: 'pat@family.test', staff_email: staff.email,
                                             completed_at: Time.zone.parse('2020-10-01 12:00'),
                                             values: { '6. Something' => 'kept' })

      result = described_class.sweep(apply: true, today: Date.new(2031, 1, 1))

      expect(result['counts'].values.sum).to eq(0)
      expect(stored_values(submission)).to eq(['kept'])
    end
  end

  describe 'regeneration' do
    before do
      create(:encrypted_config, key: EncryptedConfig::ESIGN_CERTS_KEY,
                                value: GenerateCertificate.call.transform_values(&:to_pem))
    end

    it 'produces a new signed document and audit log without the deleted entries' do
      submission = signed_frm105(Time.zone.parse('2026-10-01 12:00'))
      submitter = submission.submitters.first
      Submissions::EnsureResultGenerated.call(submitter)
      Submissions::EnsureAuditGenerated.call(submission)
      before = described_class.document_fingerprints(submission.reload)

      described_class.delete_health_information!(submission, period_end: Date.new(2030, 12, 31))

      record = StevensedRetentionDisposal.find_by!(submission_id: submission.id)
      expect(record.original_pdf_sha256).to eq(before)
      expect(record.pdf_sha256).to be_present
      expect(record.pdf_sha256).not_to eq(before)
      expect(submission.reload.audit_trail).to be_attached
      expect(record.original_audit_sha256).to be_present
    end
  end
end
