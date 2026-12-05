# frozen_string_literal: true

describe Stevensed::SafeRedirect do
  describe '.local_path' do
    it 'accepts a relative path on this host, with its query and fragment' do
      expect(described_class.local_path('/templates')).to eq('/templates')
      expect(described_class.local_path('/submissions/12?tab=events#log')).to eq('/submissions/12?tab=events#log')
      expect(described_class.local_path('/search?q=a+b')).to eq('/search?q=a+b')
      expect(described_class.local_path('/settings/profile/%7Eold')).to eq('/settings/profile/%7Eold')
    end

    it 'refuses absolute URLs' do
      ['https://evil.example', 'http://evil.example/sign_in', 'HTTPS://evil.example', 'javascript:alert(1)',
       'data:text/html,hi', 'https://agreements.stevensed.org/templates', 'evil.example', 'templates'].each do |value|
        expect(described_class.local_path(value)).to be_nil, "accepted #{value.inspect}"
      end
    end

    it 'refuses protocol-relative URLs' do
      ['//evil.example', '//evil.example/path', '///evil.example', '//@evil.example'].each do |value|
        expect(described_class.local_path(value)).to be_nil, "accepted #{value.inspect}"
      end
    end

    it 'refuses backslash tricks' do
      ['/\\evil.example', '\\\\evil.example', '\\/evil.example', '/\\/evil.example',
       '/templates\\..\\x'].each do |value|
        expect(described_class.local_path(value)).to be_nil, "accepted #{value.inspect}"
      end
    end

    it 'refuses an encoded "//" or backslash, including double encoding' do
      ['/%2Fevil.example', '/%2F%2Fevil.example', '%2F%2Fevil.example', '/%5Cevil.example', '/%5cevil.example',
       '/%252Fevil.example', '/%25252Fevil.example', '/%2525252525Fevil.example', '%2f%2fevil.example'].each do |value|
        expect(described_class.local_path(value)).to be_nil, "accepted #{value.inspect}"
      end
    end

    it 'refuses whitespace and control characters that browsers strip' do
      ["/\t/evil.example", "/\n/evil.example", "/\r/evil.example", ' /templates', "/templates\u0000",
       '/%09/evil.example', '/%0a/evil.example', '/search?q=a%20b'].each do |value|
        expect(described_class.local_path(value)).to be_nil, "accepted #{value.inspect}"
      end
    end

    it 'refuses empty, overlong and non-string values' do
      expect(described_class.local_path(nil)).to be_nil
      expect(described_class.local_path('')).to be_nil
      expect(described_class.local_path(['/templates'])).to be_nil
      expect(described_class.local_path({ 'a' => '/templates' })).to be_nil
      expect(described_class.local_path("/#{'a' * 2048}")).to be_nil
      expect(described_class.local_path("/\xFF".dup.force_encoding('UTF-8'))).to be_nil
    end
  end
end
