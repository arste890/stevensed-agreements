# frozen_string_literal: true

describe 'My agreements' do
  let!(:account) { create(:account) }
  let!(:author) { create(:user, account:, role: User::ADMIN_ROLE, email: 'office@example.org') }

  def template_for(external_id: nil, name: 'Photo Release', roles: %w[Signer])
    template = create(:template, account:, author:, only_field_types: %w[text])
    submitters = roles.map { |role| { 'name' => role, 'uuid' => SecureRandom.uuid } }
    fields = submitters.map do |s|
      template.fields.first.merge('uuid' => SecureRandom.uuid, 'submitter_uuid' => s['uuid'])
    end
    template.update!(external_id:, name:, submitters:, fields:)
    template
  end

  def form_for(email, signed: true, role: nil, source: 'invite', template: template_for, **attrs)
    submission = create(:submission, template:, created_by_user: author, source:)
    uuid = template.submitters.find { |s| role.nil? || s['name'] == role }['uuid']
    submitter = create(:submitter, submission:, uuid:, email:, name: 'Pat Parent',
                                   completed_at: signed ? 2.days.ago : nil, **attrs)
    return submitter unless signed

    submission.update!(completed_at: 2.days.ago) if template.submitters.one?
    submitter.documents.attach(io: StringIO.new('%PDF-1.4 signed'), filename: 'agreement.pdf')
    submitter
  end

  def linked_ids(sub)
    StevensedAgreementLink.where(subject: sub).pluck(:submitter_id)
  end

  def paths_for(submitter)
    [my_agreement_path(submitter.id), download_my_agreement_path(submitter.id, kind: 'documents')]
  end

  def expect_not_found(submitter)
    paths_for(submitter).each do |path|
      get path
      expect(response).to have_http_status(:not_found), path
    end
  end

  it 'lists a form signed earlier from an emailed link, and opens and downloads its PDF' do
    template = template_for(external_id: 'FRM-301_v4.0', name: 'FRM-301 Media Release v4.0')
    signed = form_for('pat@example.org', template:)
    before = [signed.reload.attributes, signed.submission.reload.attributes]
    stevensed_sign_in(email: 'Pat@Example.org', sub: 'u_pat')
    follow_redirect!

    page = Nokogiri::HTML(response.body)
    expect(page.at_css('.se-agreement__name').text).to eq('FRM-301 Media Release')
    expect(page.at_css('.se-agreement__meta').text.squish).to match(/\AVersion 4\.0 Signed .+ Signed as Pat Parent\z/)
    expect([signed.reload.attributes, signed.submission.reload.attributes]).to eq(before)

    get my_agreement_path(signed.id)
    expect(response).to redirect_to(%r{/file/})
    follow_redirect!
    expect(response.media_type).to eq('application/pdf')
    expect(response.headers['Content-Disposition']).to start_with('inline')

    get download_my_agreement_path(signed.id, kind: 'documents')
    expect(response.parsed_body).to contain_exactly(a_string_including('/file/'))
  end

  it 'shows a form without a form number or version, and names the signer' do
    form_for('pat@example.org')
    stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat')
    follow_redirect!

    expect(Nokogiri::HTML(response.body).at_css('.se-agreement__meta').text).not_to include('Version')
  end

  describe 'one account and another account\'s form' do
    let!(:signed) { form_for('pat@example.org') }

    before { stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat') }

    it 'answers not found on every route when the ID is changed' do
      stevensed_sign_in(email: 'other@example.org', sub: 'u_other')

      expect_not_found(signed)
      get my_agreement_path(signed.slug)
      expect(response).to have_http_status(:not_found)
      get my_agreements_path
      expect(response.body).not_to include(signed.submission.template.name)
    end

    it 'refuses the timed download page, the numbered route, and the API' do
      stevensed_sign_in(email: 'other@example.org', sub: 'u_other')

      get submit_form_documents_path(signed.slug)
      expect(response).to have_http_status(:not_found)
      get submitter_download_index_path(signed)
      expect(response).to redirect_to(my_agreements_path)
      get "/api/submitters/#{signed.id}"
      expect(response).to have_http_status(:forbidden)
    end

    it 'gives an administrator only their own forms here' do
      stevensed_sign_in(email: author.email, sub: 'u_office', role: 'admin')

      expect_not_found(signed)
    end

    it 'keeps the form with the first account when the address moves to another one' do
      stevensed_sign_in(email: 'pat@example.org', sub: 'u_new_owner')

      expect(linked_ids('u_new_owner')).to be_empty
      expect_not_found(signed)
      get "/api/submitters/#{signed.id}"
      expect(response).to have_http_status(:forbidden)
      get submitter_download_index_path(signed)
      expect(response).to redirect_to(my_agreements_path)
    end

    it 'keeps the form with the account when its address changes, and adds forms at the new address' do
      later = form_for('pat.new@example.org')
      stevensed_sign_in(email: 'pat.new@example.org', sub: 'u_pat')

      expect(linked_ids('u_pat')).to contain_exactly(signed.id, later.id)
      get my_agreement_path(signed.id)
      expect(response).to have_http_status(:redirect)
    end
  end

  it 'gives a shared family address one list that names each signer' do
    form_for('family@example.org', name: 'Pat Parent')
    form_for('family@example.org', name: 'Robin Parent')
    stevensed_sign_in(email: 'family@example.org', sub: 'u_family')
    follow_redirect!

    expect(response.body).to include('Signed as Pat Parent', 'Signed as Robin Parent')
  end

  it 'separates a parent\'s signature from the child\'s on the same form' do
    template = template_for(roles: %w[Parent Student])
    submission = create(:submission, template:, created_by_user: author, source: 'invite')
    parent, child = %w[pat child].zip(template.submitters).map do |name, item|
      create(:submitter, submission:, uuid: item['uuid'], email: "#{name}@example.org", completed_at: 1.day.ago)
    end
    stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat')

    expect(linked_ids('u_pat')).to eq([parent.id])
    expect_not_found(child)
  end

  it 'does not match an alias, a list of addresses, or an address typed on a public link' do
    form_for('pat+music@example.org')
    form_for('pat@example.org, robin@example.org')
    typed = form_for('pat@example.org', source: 'link')
    stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat')
    expect(linked_ids('u_pat')).to be_empty

    SubmissionEvent.create!(submitter: typed, event_type: :email_verified, data: {})
    get my_agreements_path
    expect(linked_ids('u_pat')).to eq([typed.id])
  end

  it 'leaves out signatures made for the company' do
    official = form_for('registrar@example.org', role: 'StevensED', template: template_for(roles: %w[Parent StevensED]))
    stevensed_sign_in(email: 'registrar@example.org', sub: 'u_registrar', role: 'staff')
    get my_agreements_path

    expect(response.body).not_to include(official.submission.template.name)
    expect(linked_ids('u_registrar')).to be_empty
    expect_not_found(official)
  end

  it 'hides a record staff archived and keeps a replaced version' do
    mistake = form_for('pat@example.org')
    replaced = form_for('pat@example.org')
    Stevensed::Records.archive_by_staff!(mistake.submission, user: author, reason: 'entered_in_error')
    Stevensed::Records.archive!(replaced.submission, signer: replaced, event_type: 'stevensed_superseded',
                                                     info: { 'kind' => 'superseded', 'superseded_by_version' => '4.0' })
    stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat')
    follow_redirect!

    expect(response.body.scan('se-agreement--signed">').size).to eq(1)
    expect(response.body).to include('Replaced by version 4.0')
    expect_not_found(mistake)
  end

  it 'lists what the person can sign now and nothing else' do
    open_form = form_for('pat@example.org', signed: false)
    form_for('pat@example.org', signed: false, declined_at: Time.current)
    form_for('pat@example.org', signed: false).submission.update!(expire_at: 1.day.ago)
    form_for('pat@example.org', signed: false).submission.update!(archived_at: Time.current)
    form_for('robin@example.org', signed: false)
    stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat')
    follow_redirect!

    links = Nokogiri::HTML(response.body).css('.se-agreement__actions a').pluck('href')
    expect(links).to eq([submit_form_path(open_form.slug)])
  end

  describe 'a session that does not prove the address' do
    let!(:signed) { form_for('pat@example.org') }

    def expect_sign_in_page
      get my_agreements_path
      expect(response.body).to include('Confirm your identity')
      expect(response.body).not_to include(signed.submission.template.name)
      get my_agreement_path(signed.id)
      expect(response).to redirect_to(my_agreements_path)
      expect(StevensedAgreementLink.count).to eq(0)
    end

    it 'asks a password session to sign in, even at the signer address' do
      sign_in(create(:user, account:, role: User::CLIENT_ROLE, email: 'pat@example.org'))

      expect_sign_in_page
    end

    it 'does not follow a staff member who changes their own address' do
      stevensed_sign_in(email: 'staff@example.org', sub: 'u_staff', role: 'staff')
      User.find_by!(email: 'staff@example.org').update!(email: 'pat@example.org')
      get my_agreements_path

      expect(response.body).not_to include(signed.submission.template.name)
      expect(linked_ids('u_staff')).to be_empty
    end

    it 'asks again after 12 hours and brings staff back to the page' do
      stevensed_sign_in(email: 'staff@example.org', sub: 'u_staff', role: 'staff')
      travel(13.hours) do
        expect_sign_in_page
        stevensed_sign_in(email: 'staff@example.org', sub: 'u_staff', role: 'staff')
        expect(response).to redirect_to(my_agreements_path)
      end
      stevensed_sign_in(email: 'staff@example.org', sub: 'u_staff', role: 'staff')
      expect(response).to redirect_to(root_path)
    end
  end

  it 'removes the link, not the reverse, when a signed record is disposed of' do
    signed = form_for('pat@example.org')
    stevensed_sign_in(email: 'pat@example.org', sub: 'u_pat')

    expect { signed.submission.destroy! }.to change(StevensedAgreementLink, :count).from(1).to(0)
  end

  it 'signs in with the largest ID token and address without overflowing the session cookie' do
    kept = [*(1300..1700).step(20), 2499].map do |size|
      get my_agreements_path # leaves the return address in the session too
      stevensed_sign_in(email: "#{'a' * 60}@#{'b' * 60}.example.org", sub: 'u' * 40, id_token: 'x' * size)
      expect(response).to redirect_to(my_agreements_path)
      session[:stevensed_id_token].present?
    end

    expect(kept.first).to be(true)
    expect(kept.last).to be(false)
  end
end
