# frozen_string_literal: true

module Stevensed
  # StevensED: moves encrypted columns to the keys from ENCRYPTION_SECRET (config/environments/production.rb).
  # reencrypt! rewrites every encrypted row with the current keys; verify reads every row back and checks that each
  # API token still matches the SHA-256 the app looks tokens up by. Both return counts only, never values.
  module EncryptionRotation
    MODELS = {
      'EncryptedConfig' => %i[value],
      'EncryptedUserConfig' => %i[value],
      'AccessToken' => %i[token],
      'WebhookUrl' => %i[url secret hmac_secret]
    }.freeze

    module_function

    def reencrypt!
      MODELS.to_h do |name, _|
        model = name.constantize
        count = 0

        model.find_each do |record|
          record.encrypt
          count += 1
        end

        [name, count]
      end
    end

    def verify
      result = MODELS.to_h do |name, attributes|
        ok = 0
        failed = []

        name.constantize.find_each do |record|
          attributes.each { |attribute| record.public_send(attribute) }
          ok += 1
        rescue ActiveRecord::Encryption::Errors::Decryption
          failed << record.id
        end

        [name, { 'ok' => ok, 'failed' => failed }]
      end

      result.merge('access_token_lookup' => token_lookup)
    end

    def token_lookup
      tokens = AccessToken.all.to_a
      found = tokens.count { |t| AccessToken.find_by(sha256: Digest::SHA256.hexdigest(t.token))&.id == t.id }

      { 'tokens' => tokens.size, 'found_by_value' => found }
    rescue ActiveRecord::Encryption::Errors::Decryption
      { 'tokens' => tokens.size, 'found_by_value' => 0, 'error' => 'decryption' }
    end
  end
end
