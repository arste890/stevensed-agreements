# frozen_string_literal: true

module MyAgreementsHelper
  # Form templates carry the version at the end of the name; the page shows it beside the date instead.
  def agreement_name_and_version(submission)
    name = submission.name.presence || submission.template&.name
    _, version = Stevensed::Records.form_key_and_version(submission)

    [version ? name.sub(/ v#{Regexp.escape(version.to_s)}(?: \(from [^)]*\))?\z/, '') : name, version]
  end

  def consent_state(consent, date)
    return t('stevensed.my_agreements_consent_on') if consent.in_effect?
    return t('stevensed.my_agreements_consent_off') unless consent.withdrawn_at?

    t('stevensed.my_agreements_consent_withdrawn', date: date.call(consent.withdrawn_at))
  end

  def agreement_documents(submission)
    Submitters.select_attachments_for_download(submission.submitters.select(&:completed_at?).max_by(&:completed_at))
  end
end
