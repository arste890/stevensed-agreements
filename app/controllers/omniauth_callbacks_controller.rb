# frozen_string_literal: true

# StevensED: single sign-on callback for OpenID Connect (provider "stevensed") and SAML.
class OmniauthCallbacksController < ApplicationController
  include StevensedAuthPageSecurity # StevensED: strict CSP, never framed

  skip_before_action :authenticate_user!
  skip_before_action :verify_authenticity_token, only: %i[callback]
  skip_authorization_check

  def callback
    user = Stevensed::Sso.find_or_create_user(request.env['omniauth.auth'])

    # StevensED: no remember-me cookie for a single sign-on session, and none left from an earlier password sign-in
    # in this browser, so identity's back-channel logout ends the session here.
    user.stevensed_skip_remember = true
    cookies.delete('remember_user_token', Rails.configuration.session_options.slice(:path, :domain, :secure)
                                                                           .merge(user.rememberable_options))
    sign_in(:user, user)

    # StevensED: record that this session came through auth.stevensed.org (staff countersigning relies on it).
    Stevensed::Sso.mark_session!(session, user, request.env['omniauth.auth'])

    # StevensED: keep the ID token so sign-out can end the auth.stevensed.org session (RP-initiated logout).
    id_token = request.env['omniauth.auth']&.credentials&.id_token
    session[:stevensed_id_token] = id_token if id_token.present? && id_token.bytesize < 2500

    redirect_to user.role == User::CLIENT_ROLE ? my_agreements_path : root_path
  rescue Stevensed::Sso::Error => e
    redirect_to new_user_session_path(local: 1), alert: e.message
  end

  def failure
    redirect_to new_user_session_path(local: 1), alert: I18n.t('stevensed.sso_failed')
  end
end
