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

  # Text that contains a record reference (SA-2026-00007), with the reference kept on one line.
  def stevensed_text_with_reference(text, reference)
    escaped = ERB::Util.html_escape(text.to_s)
    ref = ERB::Util.html_escape(reference.to_s)

    escaped.sub(ref, tag.span(reference, class: 'whitespace-nowrap')).html_safe # rubocop:disable Rails/OutputSafety
  end
end
