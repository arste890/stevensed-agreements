# frozen_string_literal: true

# Published identity event fixtures (integration map T2, December 3, 2026). For every vendored Policy Library map, the
# envelope.completed event Agreements actually builds is kept in spec/fixtures/stevensed/identity-events, normalized
# (fixed ids, times and hashes), with signature test vectors for both channels. stevensed-identity vendors these files
# and runs each event through its own handler, so a change to what Agreements sends fails a test on both sides.
#
# After an intended change: STEVENSED_WRITE_EVENT_FIXTURES=1 bundle exec rspec <this file>, review the diff, and refresh
# identity's copy (test/fixtures/agreements-events/refresh.sh in stevensed-identity).
describe Stevensed::IdentityEvents do
  maps = Rails.root.glob('spec/fixtures/stevensed/policy-library/*.json').map { |p| p.basename.to_s }.sort

  let(:account) { create(:account) }
  let(:dir) { Rails.root.join('spec/fixtures/stevensed/identity-events') }
  let(:fixed_at) { '2026-12-02T18:00:00Z' }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:family_email) { 'pat@family.test' }

  around do |example|
    with_env(described_class::URL_ENV => 'https://idp.test/api/v1/agreements/events',
             described_class::SECRET_ENV => 'contract-test-secret-not-a-real-key-0002') { example.run }
  end

  def write?
    ENV['STEVENSED_WRITE_EVENT_FIXTURES'].present?
  end

  # Everything that varies between runs is replaced; everything Agreements decides is kept.
  def normalized(event, number)
    envelope = event['envelope'].merge('id' => number, 'template_id' => 1, 'document_id' => format('%032X', number),
                                       'pdf_sha256' => ['0' * 64], 'created_at' => fixed_at, 'completed_at' => fixed_at)
    event.merge('id' => "agr_#{number}_completed", 'created_at' => fixed_at, 'envelope' => envelope,
                'signers' => event['signers'].map { |s| s.merge('completed_at' => fixed_at) })
  end

  def pretty(object)
    "#{JSON.pretty_generate(object)}\n"
  end

  def expect_fixture(path, content)
    if write?
      path.dirname.mkpath
      path.write(content)
    end
    expect(path).to exist, "#{path.basename} is missing: run with STEVENSED_WRITE_EVENT_FIXTURES=1"
    expect(path.read).to eq(content), "#{path.basename} differs from what Agreements now builds: " \
                                      'run with STEVENSED_WRITE_EVENT_FIXTURES=1, review, refresh identity'
  end

  maps.each_with_index do |map, i|
    it "publishes the event for #{map}" do
      metadata = { described_class::STUDENT_ID_KEY => 'u_contract', described_class::HOUSEHOLD_ID_KEY => 'h_contract' }
      event = normalized(completed_event(map, metadata:), 9001 + i)

      expect_fixture(dir.join(map), pretty(event))
    end
  end

  it 'publishes signature test vectors for both channels' do
    secret = described_class.secret
    first = dir.glob('FRM-108_v*.json').first
    body = JSON.generate(JSON.parse(first.read))
    ts = '1796000000'
    path = '/stevensed/identity/events?since=1796000000&limit=100'
    vectors = {
      '_note' => 'Test vectors with a test secret, never used anywhere else.',
      'secret' => secret,
      'event' => { 'timestamp' => ts, 'body' => body, 'signature' => described_class.signature(ts, body) },
      'request' => { 'timestamp' => ts, 'method' => 'GET', 'path' => path, 'body' => '',
                     'signature' => described_class.signature(ts, "GET.#{path}.") }
    }

    expect_fixture(dir.join('signature-vectors.json'), pretty(vectors))

    headers = { described_class::TIMESTAMP_HEADER => ts,
                described_class::SIGNATURE_HEADER => vectors['request']['signature'] }
    request = instance_double(ActionDispatch::Request, request_method: 'GET', fullpath: path, raw_post: '', headers:)
    expect(described_class.verify_request(request, now: Time.zone.at(1_796_000_000))).to be(true)
  end
end
