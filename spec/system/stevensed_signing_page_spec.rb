# frozen_string_literal: true

RSpec.describe 'StevensED signing page in a browser' do
  let(:account) { create(:account) }
  let(:author) { create(:user, account:) }

  it 'signs out inside a frame and shows the form there' do
    stevensed_form_template(account:, author:, external_id: 'FRM-201-M_v6.0', roles: ['Payer 1', 'StevensED'],
                            fields: [['Payer 1', 'text', '3. Payer name']])
    submission = sis_submissions(sis_request(form_key: 'FRM-201-M', version: '6.0', roles: ['Payer 1'])).first
    sign_in(create(:user, account:, role: User::CLIENT_ROLE, email: 'sam.sample@example.org'))

    visit '/s/not-a-real-link'
    execute_script("document.body.innerHTML = '<iframe name=\"sis\" width=\"900\" height=\"700\" " \
                   "src=\"/s/#{submission.submitters.min_by(&:id).slug}\"></iframe>'")

    within_frame('sis') do
      click_button 'Sign out and open the form'
      expect(page).to have_no_text('This form was sent to')
      expect(page).to have_css('submission-form, .se-gate')
    end
  end

  it 'lets an ordinary form finish the invite step without an SIS consent record' do
    template = create(:template, account:, author:, submitter_count: 2, only_field_types: %w[text])
    first, second = template.submitters
    template.update!(submitters: [first, second.merge('invite_by_uuid' => first['uuid'])],
                     fields: template.fields.select { |f| f['submitter_uuid'] == first['uuid'] }.first(1))
    submission = create(:submission, template:, created_by_user: author,
                                     template_submitters: template.submitters)
    submitter = create(:submitter, submission:, account:, uuid: first['uuid'], email: 'first@example.org')

    visit submit_form_path(submitter.slug)
    find('#expand_form_button').click if page.has_css?('#expand_form_button', wait: 2)
    fill_in template.fields.first['name'], with: 'Text'
    find('#submit_form_button').click
    fill_in 'submission[submitters][][email]', with: 'second@example.org'
    click_button 'Complete'

    expect(page).to have_no_field('submission[submitters][][email]')
    expect(submitter.reload.completed_at).to be_present
    expect(submission.submitters.reload.pluck(:uuid)).to include(second['uuid'])
  end
end
