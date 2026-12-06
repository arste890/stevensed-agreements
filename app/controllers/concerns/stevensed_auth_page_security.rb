# frozen_string_literal: true

# StevensED: a strict Content-Security-Policy for the sign-in and other authentication pages, sent on every response
# (GET, HEAD and the POST responses that render a page, such as a failed sign-in or the two-factor step), and a
# refusal to be framed anywhere (frame-ancestors 'none', X-Frame-Options DENY).
#
# The policy matches what these pages load: scripts, styles, fonts and images from this host, inline styles from
# the StevensED style partial, and forms that post to this host. form-action also names the identity provider,
# because the single sign-on form posts here and is then redirected there.
module StevensedAuthPageSecurity
  extend ActiveSupport::Concern

  included do
    before_action :set_stevensed_auth_page_csp
    after_action { response.headers['X-Frame-Options'] = 'DENY' }
  end

  private

  def set_stevensed_auth_page_csp
    request.content_security_policy = ActionDispatch::ContentSecurityPolicy.new do |policy|
      policy.default_src :self
      policy.script_src :self
      policy.style_src :self, :unsafe_inline
      policy.img_src :self, :data
      policy.font_src :self, :data
      policy.connect_src :self
      policy.manifest_src :self
      policy.media_src :none
      policy.object_src :none
      policy.frame_src :none
      policy.worker_src :none
      policy.base_uri :self
      policy.form_action(:self, *Stevensed::Sso.sign_in_origins)
      policy.frame_ancestors :none
    end
  end
end
