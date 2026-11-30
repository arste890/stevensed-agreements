# frozen_string_literal: true

# StevensED: every sign-in starts without the auth.stevensed.org marker; the SSO callback sets it again after its own
# sign-in (Stevensed::Sso.mark_session!). A password sign-in therefore never carries it.
Warden::Manager.after_authentication do |_user, auth, _opts|
  auth.env['rack.session']&.delete(Stevensed::Sso::SESSION_KEY)
end
