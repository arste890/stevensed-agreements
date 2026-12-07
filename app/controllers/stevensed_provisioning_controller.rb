# frozen_string_literal: true

# StevensED: POST /stevensed/identity/provisioning, one person's Agreements access pushed by auth.stevensed.org
# (Stevensed::Provisioning, identity's docs/contracts/rbac-provisioning-v1.json). Answers 200 when the state is
# applied or ignored, 400 for a body or signature it refuses (identity does not retry), and 503 until
# STEVENSED_PROVISIONING_SECRET is set and roles come from identity (STEVENSED_ROLE_SOURCE=identity, Stevensed::Sso).
# Identity keeps a refused push in its outbox and retries it.
class StevensedProvisioningController < ActionController::API
  def create
    if Stevensed::Provisioning.secret.nil? || !Stevensed::Sso.roles_from_identity?
      return render json: { error: 'not_configured' }, status: :service_unavailable
    end

    body = request.raw_post.to_s
    Stevensed::Provisioning.verify!(request.headers[Stevensed::Provisioning::TIMESTAMP_HEADER],
                                    request.headers[Stevensed::Provisioning::SIGNATURE_HEADER], body)
    state = Stevensed::Provisioning.parse!(body)

    render json: { result: Stevensed::Provisioning.apply(state) }
  rescue Stevensed::Provisioning::Invalid => e
    render json: { error: e.message }, status: :bad_request
  end
end
