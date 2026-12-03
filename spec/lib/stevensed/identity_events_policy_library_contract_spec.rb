# frozen_string_literal: true

# The Policy Library form contract. Every current and upcoming field map that identity hears about is vendored
# unchanged in spec/fixtures/stevensed/policy-library (see SOURCE.md there). Each one must give every fact identity
# reads, and every radio option must map to a value identity knows. A Policy Library change that renames a field or an
# option fails here before its template is loaded into Agreements (integration map, December 3, 2026, F1 and T3).
describe Stevensed::IdentityEvents do
  maps = Rails.root.glob('spec/fixtures/stevensed/policy-library/*.json').map { |p| p.basename.to_s }.sort

  let(:account) { create(:account) }
  let(:staff) { create(:user, account:, role: User::ADMIN_ROLE, email: 'legal@example.org') }
  let(:family_email) { 'pat@family.test' }

  around do |example|
    with_env(described_class::URL_ENV => 'https://idp.test/api/v1/agreements/events',
             described_class::SECRET_ENV => 'test-shared-secret') { example.run }
  end

  # "FRM-301-U13_v4.0.json" is the form FRM-301-U13, version 4.0. "First-Time-Enrollment-M_4de77893.json" is a
  # packet; PolicySync names it "<family>@<12-hex digest>", so the 8-digit file digest is padded.
  def external_id_for(map)
    stem = map.delete_suffix('.json')
    return stem if stem.start_with?('FRM-')

    family, digest = stem.split('_')
    "#{family}@#{digest.ljust(12, '0')}"
  end

  def map_fields(map)
    JSON.parse(Rails.root.join('spec/fixtures/stevensed/policy-library', map).read)['fields']
  end

  def form_version_of(map)
    map[/_v(\d+\.\d+)\.json\z/, 1] || '5.0'
  end

  def text_value(name, map)
    case name
    when /Form version\z/i then form_version_of(map)
    when /email/i then family_email
    when /Academic year\z/i then '2026-27'
    else 'Sam Student'
    end
  end

  # A plausible completed envelope: every field filled, each radio with its first option.
  def sample_values(map)
    map_fields(map).each_with_object({}) do |f, values|
      next if values.key?(f['name'])

      value = case f['type']
              when 'date' then '2016-04-03'
              when 'checkbox' then true
              when 'radio' then f['options']&.first
              when 'text' then text_value(f['name'], map)
              end
      values[f['name']] = value unless value.nil?
    end
  end

  def completed_event(map, values = sample_values(map))
    template = stevensed_template_from_map(account:, author: staff, map: "policy-library/#{map}",
                                           external_id: external_id_for(map))
    submission = stevensed_envelope(template, family_email:, staff_email: staff.email, values:)
    described_class.build('envelope.completed', submission, event_id: "contract_#{map}")
  end

  def radio_options(map, pattern)
    map_fields(map).select { |f| f['type'] == 'radio' && f['name'].to_s.strip.match?(pattern) }
                   .flat_map { |f| f['options'].to_a }
  end

  it 'has the vendored maps' do
    vendored = Rails.root.glob('spec/fixtures/stevensed/policy-library/*.json').map { |p| p.basename.to_s }
    expect(vendored).to include('FRM-108_v5.0.json', 'FRM-301-U13_v4.0.json', 'FRM-301-M_v4.0.json')
  end

  maps.each do |map|
    describe map do
      it 'gives every fact identity reads' do
        event = completed_event(map)
        facts = event['facts']
        envelope = event['envelope']

        case envelope['form']
        when 'FRM-108'
          expect(facts).to include('choice' => 'consent', 'section_11_complete' => true,
                                   'student_birth_date' => '2016-04-03', 'parent_email' => family_email)
          expect(facts['student_name']).to be_present
          expect(facts['section_11']).to include('method' => be_present, 'form_version' => be_present)
          expect(envelope['form_version']).to be_present
        when 'FRM-301'
          expect(facts['choices'].values).to all(be(true))
          expect(facts['name_display']).to be_present
          expect(facts['academic_year']).to be_present
          expect(facts['student_name']).to be_present
          if map.include?('-U13_')
            expect(facts).to include('under_13' => true, 'section_8_complete' => true,
                                     'student_birth_date' => '2016-04-03')
          end
        when 'FRM-101', 'FRM-103', 'FRM-105'
          expect(facts).to include('birth_date' => '2016-04-03')
          if map.match?(/\AFRM-105-[AM]_/)
            # Integration map F9: a standalone FRM-105 names the field "1. Legal name", which STUDENT_NAME_FIELD does
            # not match. Not fixed yet; this example starts failing once it is, so the exception can be removed.
            pending 'FRM-105 student name (integration map F9)'
          end
          expect(facts['student_name']).to be_present
        else
          raise "#{map}: identity is told about it as #{envelope['form'].inspect}, which this spec does not cover"
        end
      end

      it 'maps every radio option identity reads' do
        name_options = radio_options(map, described_class::FRM301_NAME_CHOICE)
        method_options = radio_options(map, described_class::FRM301_FIELDS[:method]) +
                         radio_options(map, described_class::FRM108_FIELDS[:method])
        choice_options = radio_options(map, described_class::FRM108_FIELDS[:choice])

        name_options.each do |o|
          expect(described_class::FRM301_NAME_OPTIONS).to have_key(o.strip.downcase), "#{map}: name option #{o}"
        end
        method_options.each do |o|
          expect(described_class::METHODS).to have_key(o.strip.downcase), "#{map}: method option #{o}"
        end
        choice_options.each do |o|
          expect(described_class.choice(o)).to be_present, "#{map}: choice option #{o}"
        end
      end
    end
  end

  describe 'FRM-301 4.0 (effective January 1, 2027)' do
    def values_with(map, overrides)
      sample_values(map).reject { |name, _| name.start_with?('2.') }.merge(overrides)
    end

    it 'reads each "Name with images" option' do
      { 'No name' => 'none', 'First name only' => 'first', 'First name and last initial' => 'first_initial',
        'Full name' => 'full' }.each do |label, code|
        map = 'FRM-301-M_v4.0.json'
        event = completed_event(map, values_with(map, '2. Name with images' => label))

        expect(event['facts']['name_display']).to eq(code)
      end
    end

    it 'leaves the name out when none is chosen' do
      event = completed_event('FRM-301-M_v4.0.json', values_with('FRM-301-M_v4.0.json', {}))

      expect(event['facts']).not_to have_key('name_display')
      expect(event['facts']['choices'].values).to all(be(false))
    end

    it 'treats "All uses" as every use, (a) to (g)' do
      all_uses = map_fields('FRM-301-U13_v4.0.json').find { |f| f['name'].match?(/\A2\.\s*All uses/) }['name']
      map = 'FRM-301-U13_v4.0.json'
      event = completed_event(map, values_with(map, all_uses => true, '2. Name with images' => 'Full name'))

      expect(event['facts']['choices']).to eq(%w[a b c d e f g].index_with(true))
    end

    it 'reads only the uses ticked when "All uses" is not' do
      fields = map_fields('FRM-301-A_v4.0.json')
      b = fields.find { |f| f['name'].match?(/\A2\.\s*\(b\)/) }['name']
      event = completed_event('FRM-301-A_v4.0.json', values_with('FRM-301-A_v4.0.json', b => true))

      expect(event['facts']['choices'].select { |_, v| v }.keys).to eq(['b'])
    end

    it 'completes section 8 from "Verification method"' do
      event = completed_event('FRM-301-U13_v4.0.json')

      expect(event['facts']['section_8']).to include('method_label' => 'Identity check', 'method' => 'photo_id_match',
                                                     'form_version' => '4.0')
      expect(event['facts']['section_8_complete']).to be(true)
    end
  end
end
