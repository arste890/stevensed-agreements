# frozen_string_literal: true

describe 'Litigation hold on a record' do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account:, role: User::ADMIN_ROLE) }
  let(:template) { create(:template, account:, author: admin, only_field_types: %w[text]) }
  let(:submission) { create(:submission, :with_submitters, template:, created_by_user: admin) }

  it 'lets an admin place and release a hold, and logs both' do
    sign_in(admin)

    post submission_litigation_hold_path(submission), params: { hold_note: 'Matter 2027-01' }

    expect(response).to redirect_to(submission_path(submission))
    expect(Stevensed::Retention.hold(submission.reload)).to include('note' => 'Matter 2027-01')

    delete submission_litigation_hold_path(submission)

    expect(Stevensed::Retention.held?(submission.reload)).to be(false)
    expect(submission.submission_events.pluck(:event_type)).to include('stevensed_hold_placed',
                                                                       'stevensed_hold_released')
  end

  it 'shows an admin the place-hold form' do
    sign_in(admin)

    get new_submission_litigation_hold_path(submission)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include(I18n.t('stevensed.retention.hold_note'), 'name="hold_note"')
    expect(response.body).to include(Stevensed::Records.reference(submission), I18n.t('stevensed.back_to_envelope'))
  end

  it 'shows the hold in the record panel of a completed record' do
    submission.update!(completed_at: Time.current)
    submission.submitters.each { |submitter| submitter.update!(completed_at: Time.current) }
    Stevensed::Retention.place_hold!(submission, user: admin, note: 'Matter 2027-01')
    sign_in(admin)

    get submission_path(submission)

    expect(response.body).to include('se-hold--on', 'Matter 2027-01', I18n.t('stevensed.retention.release_hold'))
  end

  it 'refuses a user who is not an admin' do
    editor = create(:user, account:, role: 'editor')
    sign_in(editor)

    post submission_litigation_hold_path(submission), params: { hold_note: 'x' }

    expect(Stevensed::Retention.held?(submission.reload)).to be(false)

    get new_submission_litigation_hold_path(submission)

    expect(response.body).not_to include('name="hold_note"')
  end
end
