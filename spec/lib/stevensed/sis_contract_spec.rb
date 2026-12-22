# frozen_string_literal: true

# StevensED: the SIS and Agreements contract (contracts/sis-agreements/v1) is committed byte-identical in both
# repositories. These checks keep this copy whole and keep Agreements' signing in step with the test vectors.
describe Stevensed::Sis do
  let(:root) { Rails.root.join(Stevensed::Sis::CONTRACT_PATH) }
  let(:vectors) { JSON.parse(root.join('hmac-vectors.json').read) }

  def vector(name)
    vectors['vectors'].find { |v| v['name'] == name } || raise("no vector #{name}")
  end

  it 'matches SHA256SUMS, and SHA256SUMS lists every file in the folder' do
    sums = root.join('SHA256SUMS').read.lines.map { |line| line.chomp.split(/\s+/, 2) }

    sums.each do |sum, path|
      expect(Digest::SHA256.file(root.join(path)).hexdigest).to eq(sum), "#{path} differs from SHA256SUMS"
    end

    files = Dir.glob('**/*', base: root).select { |p| root.join(p).file? } - ['SHA256SUMS']
    expect(sums.map(&:last)).to match_array(files)
  end

  it 'reproduces every vector, in both schemes' do
    secret = vectors['secret']

    expect(vectors['vectors'].pluck('scheme').uniq).to contain_exactly('ts.METHOD.path.body', 'ts.body')

    vectors['vectors'].each do |v|
      signed =
        if v['scheme'] == 'ts.body'
          described_class.event_message(v['timestamp'], v['body'])
        else
          described_class.request_message(v['timestamp'], v['method'], v['path'], v['body'])
        end

      expect(signed).to eq(v['signed']), v['name']
      expect(described_class.signature(secret, signed)).to eq(v['header']), v['name']
    end
  end

  describe '.verify_request' do
    def request_for(vector, headers)
      env = Rack::MockRequest.env_for(vector['path'], method: vector['method'], input: vector['body'],
                                                      'CONTENT_TYPE' => 'application/json')
      headers.each { |k, v| env["HTTP_#{k.upcase.tr('-', '_')}"] = v }

      ActionDispatch::Request.new(env)
    end

    let(:now) { Time.zone.at(vector('request POST')['timestamp'].to_i) }

    it 'accepts both request vectors, including a GET with a query string' do
      ['request POST', 'events GET with query'].each do |name|
        v = vector(name)
        req = request_for(v, 'X-StevensED-Timestamp' => v['timestamp'], 'X-StevensED-Signature' => v['header'])

        expect(described_class.verify_request(req, key: vectors['secret'], now:)).to eq(:ok), name
      end
    end

    it 'tells a stale timestamp from a bad signature, and an unset secret from both' do
      v = vector('request POST')
      req = request_for(v, 'X-StevensED-Timestamp' => v['timestamp'], 'X-StevensED-Signature' => v['header'])

      expect(described_class.verify_request(req, key: vectors['secret'], now: now + 301)).to eq(:stale_timestamp)
      expect(described_class.verify_request(req, key: vectors['secret'], now: now - 300)).to eq(:ok)
      expect(described_class.verify_request(req, key: 'another secret', now:)).to eq(:bad_signature)
      expect(described_class.verify_request(req, key: nil, now:)).to eq(:unconfigured)

      tampered = request_for(v.merge('body' => v['body'].sub('Test Parent', 'Someone Else')),
                             'X-StevensED-Timestamp' => v['timestamp'], 'X-StevensED-Signature' => v['header'])
      expect(described_class.verify_request(tampered, key: vectors['secret'], now:)).to eq(:bad_signature)
    end
  end
end
