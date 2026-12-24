# frozen_string_literal: true

# StevensED fork settings. Upstream: DocuSeal (https://github.com/docusealco/docuseal), AGPLv3 with
# Section 7(b) additional terms. The original DocuSeal attribution is retained on the Legal notices page.
module Stevensed
  PRODUCT_NAME = ENV.fetch('PRODUCT_NAME', 'StevensED Agreements')
  ORGANIZATION = 'StevensED'
  OFFICE = ENV.fetch('STEVENSED_OFFICE', 'Office of Legal Operations and Institutional Compliance')
  WEBSITE_URL = 'https://stevensed.org'
  PRIVACY_URL = 'https://stevensed.org/privacy'
  TERMS_URL = 'https://stevensed.org/terms'
  CONTACT_EMAIL = ENV.fetch('STEVENSED_CONTACT_EMAIL', 'legal@stevensed.org')
  # Paper copies are requested from the Office of the Registrar, as the e-sign consent (FRM-102 v5.0) says.
  PAPER_COPY_EMAIL = ENV.fetch('STEVENSED_PAPER_COPY_EMAIL', 'admin@stevensed.org')
  LEGAL_ENTITY = 'StevensED LLC'
  PKI_URL = ENV.fetch('STEVENSED_PKI_URL', 'https://pki.stevensed.org/')
  SOURCE_URL = ENV.fetch('SOURCE_URL', 'https://github.com/arste890/stevensed-agreements')
  UPSTREAM_URL = 'https://github.com/docusealco/docuseal'
  LOGO_PATH = '/stevensed/logo-lockup.svg'
  EMAIL_LOGO_PATH = '/stevensed/logo-email.png'
  SHOW_UPSTREAM_LINKS = false

  # The suite's identity service (auth.stevensed.org): sign-in, the suite Apps menu (/suite-menu.js), and the
  # person's account and security page.
  IDENTITY_ISSUER = ENV.fetch('OIDC_ISSUER', 'https://auth.stevensed.org').chomp('/')
  SIGN_REASON = "Signed with #{PRODUCT_NAME}".freeze
  # The school's time zone: "today" for consents, ages, and policy versions is the date here.
  # app/javascript/submission_form/date_step.vue hard-codes the same zone for the browser.
  TIME_ZONE = 'America/Denver'

  module_function

  # Today's date in the school's time zone.
  def today
    Time.current.in_time_zone(TIME_ZONE).to_date
  end

  # StevensED date style (Chicago Manual of Style, US): November 26, 2026, and November 26, 2026, 12:12 p.m. MST
  # with the time. en-GB keeps the British order (26 November 2026). %P prints the locale's time.am or time.pm
  # ("a.m." or "p.m.", config/locales/stevensed.yml).
  DATE_FORMAT = '%B %-d, %Y'
  TIME_FORMAT = '%-I:%M %P'
  TIME_SECONDS_FORMAT = '%-I:%M:%S %P'
  DATE_FORMAT_GB = '%-d %B %Y'

  def date_format
    I18n.locale.to_s == 'en-GB' ? DATE_FORMAT_GB : DATE_FORMAT
  end

  def format_date(date)
    I18n.l(date.to_date, format: date_format)
  end

  def format_datetime(time, timezone, seconds: false)
    time = time.in_time_zone(timezone)

    "#{format_date(time)}, #{format_time(time, timezone, seconds:)}"
  end

  # The time alone, with its zone abbreviation: 10:05 p.m. MST (10:05:11 p.m. MST with seconds).
  def format_time(time, timezone, seconds: false)
    time = time.in_time_zone(timezone)

    "#{I18n.l(time, format: seconds ? TIME_SECONDS_FORMAT : TIME_FORMAT)} #{TimeUtils.timezone_abbr(timezone, time)}"
  end

  # Letter for accounts in a US time zone, A4 otherwise. Used for the audit log and for HTML-built forms.
  def page_size(account)
    abbr = TimeUtils.timezone_abbr(account&.timezone, Time.current.beginning_of_year)

    abbr.in?(TimeUtils::US_TIMEZONES) ? :Letter : :A4
  end

  def logo_url(account = nil)
    if account.respond_to?(:logo) && account.logo.attached?
      "/account_logo/#{account.uuid}?v=#{account.logo.blob.checksum.to_s.first(8).tr('+/=', '-_.')}"
    else
      LOGO_PATH
    end
  end
end
