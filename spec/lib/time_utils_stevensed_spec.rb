# frozen_string_literal: true

describe TimeUtils do
  it 'shows date-only fields in the StevensED style, whatever format the field stored' do
    expect(described_class.format_date_string('2026-11-26', 'MM/DD/YYYY', 'en-US')).to eq('November 26, 2026')
    expect(described_class.format_date_string('2026-11-26', nil, 'en-US')).to eq('November 26, 2026')
    expect(described_class.format_date_string('2026-03-05', 'DD/MM/YYYY', 'en-GB')).to eq('5 March 2026')
  end

  it 'keeps formats with a time or without a day' do
    expect(described_class.stevensed_format('MM/DD/YYYY HH:mm')).to eq('MM/DD/YYYY HH:mm')
    expect(described_class.stevensed_format('MMMM YYYY')).to eq('MMMM YYYY')
  end

  it "keeps a field pattern's AM or PM as written" do
    value = Time.utc(2026, 11, 30, 22, 5).iso8601

    expect(described_class.format_date_string(value, 'MM/DD/YYYY hh:mm A', 'en-US', timezone: 'UTC'))
      .to eq('11/30/2026 10:05 PM')
    expect(described_class.format_date_string(value, 'MM/DD/YYYY h:mm a', 'en-US', timezone: 'UTC'))
      .to eq('11/30/2026 10:05 pm')
  end

  it 'uses the StevensED long date in the English locales (Chicago style in the US, British order in en-GB)' do
    %i[en en-US].each do |locale|
      expect(I18n.l(Date.new(2026, 11, 26), format: :long, locale:)).to eq('November 26, 2026')
      expect(I18n.l(Time.utc(2026, 11, 30, 22, 5), format: :long, locale:)).to eq('November 30, 2026, 10:05 p.m.')
      expect(I18n.l(Time.utc(2026, 11, 29, 9, 5), format: :short, locale:)).to eq('Nov. 29, 9:05 a.m.')
      expect(I18n.l(Date.new(2026, 9, 3), format: :short, locale:)).to eq('Sept. 3')
      expect(I18n.l(Date.new(2026, 6, 3), format: :short, locale:)).to eq('June 3')
    end

    expect(I18n.l(Date.new(2026, 11, 26), format: :long, locale: :'en-GB')).to eq('26 November 2026')
  end
end
