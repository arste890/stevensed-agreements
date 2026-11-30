# frozen_string_literal: true

describe Stevensed::OptionAreaRepair do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }
  let(:template) { create(:template, account:, author:, submitter_count: 2, only_field_types: %w[text]) }
  let(:roles) { template.submitters.pluck('uuid') }
  let(:options) { [{ 'uuid' => 'o1', 'value' => 'Yes' }, { 'uuid' => 'o2', 'value' => 'No' }] }

  def choice(name, role, areas: 2, opts: options)
    { 'uuid' => SecureRandom.uuid, 'name' => name, 'type' => 'radio', 'submitter_uuid' => role, 'options' => opts,
      'areas' => Array.new(areas) { |i| { 'attachment_uuid' => 'a', 'page' => 0, 'y' => 0.1 * (i + 1) } } }
  end

  before do
    extra = [choice('Parent choice', roles.first), choice('Staff choice', roles.last),
             choice('Odd choice', roles.first, areas: 3)]
    template.update!(fields: template.fields + extra)
  end

  it 'reports without changing anything on a dry run' do
    report = described_class.call(dry_run: true)

    expect(report.templates).to eq([template.id])
    expect(report.template_fields).to eq(2)
    expect(report.skipped.join).to include('Odd choice (3 areas, 2 options)')
    expect(template.reload.fields.find { |f| f['name'] == 'Parent choice' }['areas'].pluck('option_uuid').compact)
      .to be_empty
  end

  it 'links area N to option N on templates and leaves fields of completed signers alone in envelopes' do
    submission = create(:submission, template:, created_by_user: author)
    parent = create(:submitter, submission:, uuid: roles.first, completed_at: Time.current)
    create(:submitter, submission:, uuid: roles.last)

    report = described_class.call(dry_run: false)

    fields = template.reload.fields
    expect(fields.find { |f| f['name'] == 'Parent choice' }['areas'].pluck('option_uuid')).to eq(%w[o1 o2])
    expect(fields.find { |f| f['name'] == 'Odd choice' }['areas'].pluck('option_uuid').compact).to be_empty

    envelope = submission.reload.template_fields
    expect(envelope.find { |f| f['name'] == 'Staff choice' }['areas'].pluck('option_uuid')).to eq(%w[o1 o2])
    expect(envelope.find { |f| f['name'] == 'Parent choice' }['areas'].pluck('option_uuid').compact).to be_empty
    expect(report.sealed.join).to include("envelope #{submission.id}: Parent choice")
    expect(parent.reload.completed_at).to be_present
  end

  it 'does nothing a second time' do
    described_class.call(dry_run: false)

    expect(described_class.call(dry_run: false).template_fields).to eq(0)
  end
end
