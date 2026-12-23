# frozen_string_literal: true

module Stevensed
  # StevensED: which signed forms belong to a person's auth.stevensed.org account, including forms signed from an
  # emailed link without signing in. A form is linked only when all of these hold:
  #   - the person signed in through auth.stevensed.org within FRESH, which reported the address as verified;
  #   - the signer's address on the form is that address;
  #   - the form was sent to that address (by StevensED, or to a next signer whom an earlier signer named), or the
  #     signer proved it with an emailed code. An address typed on a public link proves nothing;
  #   - the person signed for themselves, not in the StevensED role for the company;
  #   - no account holds the form yet. The first verified account keeps it.
  # A link names the account (the "sub" claim), not the address, so an address that changes hands takes no signed form
  # with it. Names are never used. An address with several recipients in it never matches.
  module AgreementLinks
    FRESH = 12.hours
    SENT_SOURCES = %w[invite bulk api].freeze
    ADDRESS_PROVEN = 'submissions.source IN (?) OR EXISTS (SELECT 1 FROM submission_events ' \
                     'WHERE submission_events.submitter_id = submitters.id ' \
                     "AND submission_events.event_type = 'email_verified')"

    Identity = Struct.new(:issuer, :subject, :email, keyword_init: true)

    module_function

    # The verified account behind this browser session (the marker from Stevensed::Sso.session_for), or nil.
    def identity(sso)
      return unless sso.is_a?(Hash) && sso['sub'].present? && sso['email'].present?
      return unless Time.zone.parse(sso['at'].to_s)&.after?(FRESH.ago)

      Identity.new(issuer: sso['issuer'], subject: sso['sub'], email: sso['email'])
    rescue ArgumentError
      nil
    end

    def addressed_to(identity, account)
      Submitter.where(account:).where('LOWER(submitters.email) = ?', identity.email)
               .joins(:submission).where(ADDRESS_PROVEN, SENT_SOURCES)
    end

    # Links the forms this account has signed and nobody holds yet. Safe to repeat.
    def link!(identity, account)
      rows = addressed_to(identity, account)
             .completed.where.not(id: StevensedAgreementLink.select(:submitter_id))
             .preload(:submission).reject { |s| company_role?(s) }
             .map { |s| { submitter_id: s.id, **identity.to_h } }

      StevensedAgreementLink.insert_all(rows, unique_by: :submitter_id) if rows.any?
    end

    # Every form linked to the account, whatever address it was signed under.
    def signed(identity, account)
      Submitter.where(account:, id: StevensedAgreementLink.where(issuer: identity.issuer, subject: identity.subject)
                                                          .select(:submitter_id))
    end

    # Forms the person can sign now: the same tests the signing page applies before it opens.
    def waiting(identity, account, staff: false)
      addressed_to(identity, account)
        .where(completed_at: nil, declined_at: nil)
        .where(submissions: { archived_at: nil, completed_at: nil })
        .preload(submission: %i[template submitters]).order(created_at: :desc)
        .reject do |s|
          s.viewer? || s.submission.expired? || s.submission.template&.archived_at? ||
            (company_role?(s) && !staff) || !Submitters::AuthorizedForForm.pass_submitters_order?(s)
        end
    end

    def company_role?(submitter)
      Consents.role_name(submitter).match?(Consents::STAFF_ROLE)
    end

    # On the page behind a form's own private link: staff who may read the record, or a family account whose address
    # is the signer's.
    def own_record?(user, ability, submitter)
      return false unless user
      return true if ability.can?(:read, submitter)

      user.role == User::CLIENT_ROLE && user.account_id == submitter.account_id && user.email == submitter.email
    end
  end
end
