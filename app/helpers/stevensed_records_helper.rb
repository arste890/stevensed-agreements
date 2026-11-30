# frozen_string_literal: true

# StevensED: presentation helpers for record facts on staff screens.
module StevensedRecordsHelper
  # A long date and time ("29 November 2026, 11:51 PM") that wraps only between the date and the time, so a narrow
  # column never leaves "PM" or "November" alone on a line.
  def stevensed_nowrap_datetime(time, format: :long)
    stevensed_nowrap_text(l(time, format:))
  end

  def stevensed_nowrap_text(text)
    text.to_s.split(', ').map { |part| part.tr(' ', "\u00a0") }.join(', ')
  end
end
