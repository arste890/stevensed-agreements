# frozen_string_literal: true

module Stevensed
  # StevensED: decides whether a redirect target supplied by the browser (for example params[:redir] after sign-in)
  # may be followed. Only a relative path on this host is accepted: it starts with a single "/", and neither it nor
  # its percent-decoded form starts with "//" or "/\" or holds a backslash, whitespace or a control character
  # (browsers read "\" as "/" and drop tabs and line breaks, so "/\evil.example" and "/\t/evil.example" both leave
  # the host). Anything else returns nil, and the caller uses its default. This does not rely on Rails' open
  # redirect protection.
  module SafeRedirect
    MAX_LENGTH = 2048
    UNSAFE_CHARACTERS = /[\\\s[:cntrl:]]/
    DECODE_ROUNDS = 3

    module_function

    def local_path(value)
      return unless value.is_a?(String)
      return if value.empty? || value.bytesize > MAX_LENGTH

      return unless fully_decoded_path_safe?(value)

      uri = URI.parse(value)
      return if uri.scheme || uri.host || uri.userinfo || uri.port

      value
    rescue URI::InvalidURIError, ArgumentError, Encoding::CompatibilityError
      nil
    end

    # Checks the value and each percent-decoded form of it. A value still encoded after DECODE_ROUNDS is refused.
    def fully_decoded_path_safe?(value)
      candidate = value

      (DECODE_ROUNDS + 1).times do
        return false unless candidate.valid_encoding? && single_slash_path?(candidate)

        decoded = percent_decode(candidate)
        return true if decoded == candidate

        candidate = decoded
      end

      false
    end

    # Decodes %XX sequences only; "+" stays "+", as it does in a URL path.
    def percent_decode(path)
      path.b.gsub(/%(\h\h)/) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8)
    end

    def single_slash_path?(path)
      path.start_with?('/') && !path.start_with?('//') && !path.match?(UNSAFE_CHARACTERS)
    end
  end
end
