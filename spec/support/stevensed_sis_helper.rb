# frozen_string_literal: true

# StevensED: SIS signing channel specs (contracts/sis-agreements/v1). Builds submissions the way
# POST /stevensed/sis/requests does, from the contract's example requests.
module StevensedSisHelper
  def sis_contract
    Rails.root.join(Stevensed::Sis::CONTRACT_PATH)
  end

  def sis_vector(name)
    vectors = JSON.parse(sis_contract.join('hmac-vectors.json').read)

    vectors['vectors'].find { |v| v['name'] == name }.merge('secret' => vectors['secret'])
  end

  def sis_example(name)
    JSON.parse(sis_contract.join('examples', name).read)
  end

  # Creates the submissions for a request body (a Hash) and returns them in the request's order.
  def sis_submissions(body)
    plans, refusal = Stevensed::SisRequests.plan(body)
    raise "refused: #{refusal.code} #{refusal.message}" if refusal

    Stevensed::SisRequests.create!(body, plans, raw_body: body.to_json).last.map(&:reload)
  end

  def sis_request(form_key:, version:, roles: %w[Parent], age: 14,
                  request_id: "sisreq_#{SecureRandom.alphanumeric(16)}", **form)
    { 'request_id' => request_id,
      'student' => { 'sis_id' => 'S0001001', 'name' => 'Test Student', 'birth_date' => nil, 'age' => age },
      'household_id' => 'H000123', 'step' => 'annual-renewal', 'delivery' => 'embed',
      'forms' => [{ 'form_key' => form_key, 'version' => version,
                    'signers' => roles.map.with_index do |role, i|
                      { 'role' => role, 'person_id' => "P000#{i + 1}", 'name' => "Signer #{i + 1}",
                        'email' => "signer#{i + 1}@example.org" }
                    end }.merge(form.stringify_keys)] }
  end

  # Every push to the job queue fails, as when Redis is down.
  def queue_down
    client = instance_double(Sidekiq::Client)
    allow(client).to receive(:push).and_raise(RedisClient::CannotConnectError)
    allow(client).to receive(:push_bulk).and_raise(RedisClient::CannotConnectError)
    allow(Sidekiq::Client).to receive(:new).and_return(client)
    yield
  ensure
    allow(Sidekiq::Client).to receive(:new).and_call_original
  end

  def sis_signed_headers(method, path, body = '', key:, at: Time.current)
    ts = at.to_i.to_s

    { 'X-StevensED-Timestamp' => ts, 'Content-Type' => 'application/json',
      'X-StevensED-Signature' => Stevensed::Sis.signature(key, Stevensed::Sis.request_message(ts, method, path, body)) }
  end
end

RSpec.configure do |config|
  config.include StevensedSisHelper
end
