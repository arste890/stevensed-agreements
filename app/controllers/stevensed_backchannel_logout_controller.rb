# frozen_string_literal: true

# StevensED: POST /auth/backchannel-logout, OpenID Connect Back-Channel Logout from auth.stevensed.org
# (Stevensed::BackchannelLogout). Answers 200 for a valid token, whether or not a user matched; 400 for a token it
# refuses (identity does not retry); 503 when identity's keys cannot be fetched or OIDC is not configured (retried).
class StevensedBackchannelLogoutController < ActionController::API
  def create
    response.headers['Cache-Control'] = 'no-store'

    return render json: { error: 'not_configured' }, status: :service_unavailable unless configured?

    claims = Stevensed::BackchannelLogout.verify!(params[:logout_token].to_s)
    Stevensed::BackchannelLogout.end_sessions!(claims)

    head :ok
  rescue Stevensed::BackchannelLogout::KeysUnavailable => e
    Rails.logger.warn("StevensED back-channel logout: identity keys unavailable (#{e.message})")

    render json: { error: 'keys_unavailable' }, status: :service_unavailable
  rescue Stevensed::BackchannelLogout::Invalid => e
    Rails.logger.info("StevensED back-channel logout refused: #{e.message}")

    render json: { error: 'invalid_request' }, status: :bad_request
  end

  private

  def configured?
    Stevensed::BackchannelLogout.configured?
  end
end
