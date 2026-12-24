# frozen_string_literal: true

# Stevensed.today is the school's date (America/Denver), which Consents and PolicySync use as their default "today".
# These cases pin the year boundary and both sides of daylight saving time.
describe Stevensed do
  describe '.today' do
    it 'uses America/Denver' do
      expect(described_class::TIME_ZONE).to eq('America/Denver')
      expect(Stevensed::PolicySync::TIME_ZONE).to eq(described_class::TIME_ZONE)
    end

    it 'is still December 31 in Utah at 06:59 UTC on January 1 (MST)' do
      travel_to(Time.utc(2027, 1, 1, 6, 59)) { expect(described_class.today).to eq(Date.new(2026, 12, 31)) }
      travel_to(Time.utc(2027, 1, 1, 7, 0)) { expect(described_class.today).to eq(Date.new(2027, 1, 1)) }
    end

    it 'turns over at 06:00 UTC in summer (MDT)' do
      travel_to(Time.utc(2026, 7, 4, 5, 59)) { expect(described_class.today).to eq(Date.new(2026, 7, 3)) }
      travel_to(Time.utc(2026, 7, 4, 6, 0)) { expect(described_class.today).to eq(Date.new(2026, 7, 4)) }
    end

    it 'is what the old inline expression gave' do
      travel_to(Time.utc(2026, 12, 3, 23, 30)) do
        expect(described_class.today).to eq(Time.current.in_time_zone('America/Denver').to_date)
      end
    end

    it 'is the default today for Consents.age_in_years, evaluated on each call' do
      dob = Date.new(2013, 12, 4)
      travel_to(Time.utc(2026, 12, 4, 6, 59)) { expect(Stevensed::Consents.age_in_years(dob)).to eq(12) }
      travel_to(Time.utc(2026, 12, 4, 7, 0)) { expect(Stevensed::Consents.age_in_years(dob)).to eq(13) }
    end
  end
end
