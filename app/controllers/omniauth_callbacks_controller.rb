# frozen_string_literal: true

# StevensED: single sign-on callback for OpenID Connect (provider "stevensed") and SAML.
class OmniauthCallbacksController < ApplicationController
  include StevensedAuthPageSecurity # StevensED: strict CSP, never framed

  skip_before_action :authenticate_user!
  skip_before_action :verify_authenticity_token, only: %i[callback]
  skip_authorization_check

  def callback
    user = Stevensed::Sso.find_or_create_user(request.env['omniauth.auth'])

    sign_in(:user, user)

    # StevensED: record that this session came through auth.stevensed.org (staff countersigning relies on it).
    Stevensed::Sso.mark_session!(session, user, request.env['omniauth.auth'])

    # StevensED: keep the ID token so sign-out can end the auth.stevensed.org session (RP-initiated logout).
    id_token = request.env['omniauth.auth']&.credentials&.id_token
    # Encrypted, the session has to fit a 4 KB cookie, so the marker counts and some room is left for later pages.
    marker_size = session[Stevensed::Sso::SESSION_KEY].to_json.bytesize
    # A token too large to keep also clears the last one, which may belong to another account.
    session[:stevensed_id_token] = (id_token if id_token.to_s.bytesize + marker_size < 1800)

    # StevensED: forms signed earlier from an emailed link join the account that owns the address.
    identity = Stevensed::AgreementLinks.identity(Stevensed::Sso.session_for(session, user))
    Stevensed::AgreementLinks.link!(identity, user.account) if identity

    to_agreements = session.delete(MyAgreementsController::RETURN_KEY) || user.role == User::CLIENT_ROLE
    redirect_to to_agreements ? my_agreements_path : root_path
  rescue Stevensed::Sso::StudentRefused
    end_refused_session
    # A page that stays, because messages on the sign-in page close after two seconds.
    render :student_refused, layout: 'plain', status: :forbidden
  rescue Stevensed::Sso::Error => e
    end_refused_session
    redirect_to new_user_session_path(local: 1), alert: e.message
  end

  def failure
    redirect_to new_user_session_path(local: 1), alert: I18n.t('stevensed.sso_failed')
  end

  private

  # A refusal also ends an earlier session of the same account, which would otherwise keep its access.
  def end_refused_session
    return unless Stevensed::Sso.same_account?(current_user, request.env['omniauth.auth'])

    sign_out(:user)
    reset_session # The SSO marker and ID token go too.
  end
end
