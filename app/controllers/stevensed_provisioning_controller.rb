# frozen_string_literal: true

# StevensED: POST /stevensed/identity/provisioning, one person's Agreements access pushed by auth.stevensed.org
# (Stevensed::Provisioning, identity's docs/contracts/rbac-provisioning-v1.json). Answers 200 when the state is
# applied or ignored, 400 for a body or signature it refuses (identity does not retry), and 503 until
# STEVENSED_PROVISIONING_SECRET is set.
class StevensedProvisioningController < ActionController::API
  def create
    return render json: { error: 'not_configured' }, status: :service_unavailable if Stevensed::Provisioning.secret.nil?

    body = request.raw_post.to_s
    Stevensed::Provisioning.verify!(request.headers[Stevensed::Provisioning::TIMESTAMP_HEADER],
                                    request.headers[Stevensed::Provisioning::SIGNATURE_HEADER], body)
    state = Stevensed::Provisioning.parse!(body)

    render json: { result: Stevensed::Provisioning.apply(state) }
  rescue Stevensed::Provisioning::Invalid => e
    render json: { error: e.message }, status: :bad_request
  end
end
