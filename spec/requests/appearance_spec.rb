# frozen_string_literal: true

describe 'Appearance setting' do
  let(:account) { create(:account) }
  let(:user) { create(:user, account:) }

  def html_theme
    response.body[/<html data-theme="([^"]*)"/, 1]
  end

  def stored_appearance
    user.user_configs.find_by(key: UserConfig::APPEARANCE_KEY)&.value
  end

  before { sign_in(user) }

  it 'follows the device setting by default' do
    get settings_profile_index_path

    expect(html_theme).to eq('')
    expect(response.body).to include('value="system" checked="checked"')
  end

  it 'saves Dark and renders the dark theme on staff pages' do
    patch update_appearance_settings_profile_index_path, params: { appearance: 'dark' }

    expect(response).to redirect_to(settings_profile_index_path)
    expect(stored_appearance).to eq('dark')

    get settings_profile_index_path

    expect(html_theme).to eq('docuseal-dark')
    expect(response.body).to include('value="dark" checked="checked"')
  end

  it 'saves Light and renders the light theme, which overrides a dark device setting' do
    patch update_appearance_settings_profile_index_path, params: { appearance: 'light' }

    get settings_profile_index_path

    expect(stored_appearance).to eq('light')
    expect(html_theme).to eq('docuseal')
  end

  it 'removes the stored choice when System is chosen again' do
    patch update_appearance_settings_profile_index_path, params: { appearance: 'dark' }
    patch update_appearance_settings_profile_index_path, params: { appearance: 'system' }

    expect(stored_appearance).to be_nil

    get settings_profile_index_path

    expect(html_theme).to eq('')
  end

  it 'treats an unknown value as System' do
    patch update_appearance_settings_profile_index_path, params: { appearance: 'sepia' }

    expect(stored_appearance).to be_nil
  end

  it 'keeps the choice to the user who made it' do
    patch update_appearance_settings_profile_index_path, params: { appearance: 'dark' }

    other = create(:user, account:)
    sign_in(other)
    get settings_profile_index_path

    expect(html_theme).to eq('')
  end

  it 'does not apply a staff choice to signing pages, which follow the device' do
    patch update_appearance_settings_profile_index_path, params: { appearance: 'dark' }

    template = create(:template, account:, author: user)
    submission = create(:submission, template:, created_by_user: user)
    submitter = create(:submitter, submission:, uuid: template.submitters.first['uuid'], account_id: account.id)

    get submit_form_path(slug: submitter.slug)

    expect(response.body[/<html[^>]*>/]).not_to include('data-theme')
  end
end
