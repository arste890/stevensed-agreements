# frozen_string_literal: true

module Stevensed
  # StevensED: POST /stevensed/sis/requests (contract contracts/sis-agreements/v1, README section 1).
  #
  # .shape_problem checks the body against schemas/request.schema.json. The check is written by hand: no JSON Schema
  # gem is in the bundle, and the rules are few. .plan resolves every form to its template and checks it, before
  # anything is created, and returns the first refusal. .create! makes one submission per form, in the request's
  # order, in one transaction with the stored answer (StevensedSisRequest), so a repeated request_id gets the first
  # answer back.
  #
  # Template choice: the active (not archived) template whose PolicySync external ID is "<form_key>_v<version>".
  # Refusals (422):
  #   unknown_version    no template has that external ID;
  #   archived_template  only an archived template has it (PolicySync archives superseded versions);
  #   not_issuable       its effective date is after today in Denver, it is not the newest version PolicySync
  #                      imported for a later date, and its PolicySync preferences carry no "issue_early" allowance.
  #                      So the version in effect today and the newest future version can be issued; an older
  #                      future version that a newer one has already replaced cannot;
  #   wrong_band         the form key's suffix does not fit student.age: -U13 needs under 13, -A needs 18 or older,
  #                      -M needs 13 to 17. A student under 13 may receive a -M form when no -U13 version of that
  #                      form is active (FRM-101, FRM-103, FRM-105, FRM-201, and others have no -U13 version, and
  #                      their -M version is the one for every minor). A form without a suffix fits any age;
  #   unknown_role       a signer's role is not one of the template's family roles (the StevensED role is added by
  #                      Agreements and cannot be named), a role is named twice, or a student under 18 is named in
  #                      any role but Student (a student cannot sign as a parent or a Payer).
  # `values` and `stevensed_values` name fields as the Policy Library maps do. A name that is not a field of a signer
  # in the request (or, for stevensed_values, of the StevensED role) is left out and logged by name only. Curly and
  # straight quotation marks count as the same: the SIS writes ’ where the maps have '.
  module SisRequests
    REQUEST_ID = /\Asisreq_[A-Za-z0-9]{10,40}\z/
    FORM_KEY = /\AFRM-\d{3}(?:-(?:A|M|U13))?\z/
    VERSION = /\A\d+\.\d+\z/
    DATE = /\A\d{4}-\d{2}-\d{2}\z/
    ACADEMIC_YEAR = /\A\d{4}-\d{2}\z/
    EMAIL = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/
    STEPS = %w[application e-records-consent enrollment first-registration term-registration payment-plan
               annual-renewal turns-18 under-13-consent cosigner as-needed co-parent-invite].freeze
    DELIVERIES = %w[embed email].freeze
    TOP_KEYS = %w[request_id student application_id household_id step academic_year term delivery expire_at
                  forms].freeze
    TOP_REQUIRED = %w[request_id student household_id step delivery forms].freeze
    STUDENT_KEYS = %w[sis_id name birth_date age].freeze
    FORM_KEYS = %w[form_key version signers values stevensed_values].freeze
    SIGNER_KEYS = %w[role person_id name email].freeze
    MAX_FORMS = 12
    STAFF_NAME = 'StevensED LLC'
    SENDER_EMAIL_ENV = 'STEVENSED_SIS_SENDER_EMAIL'
    OFFICIAL_EMAIL_ENV = 'STEVENSED_SIS_OFFICIAL_EMAIL'

    Refusal = Struct.new(:code, :message, :form_index, :form_key, keyword_init: true)
    Plan = Struct.new(:form, :template, :roles, :family_values, :stevensed_values, keyword_init: true)

    # The second parent signs a copy of their own, so this step names only them.
    CO_PARENT_STEP = 'co-parent-invite'

    module_function

    # -- Shape (schemas/request.schema.json) --------------------------------------------------------------------

    def shape_problem(body)
      return 'the body is a JSON object' unless body.is_a?(Hash)

      extra = body.keys - TOP_KEYS
      missing = TOP_REQUIRED - body.keys

      return "unknown property #{extra.first}" if extra.any?
      return "#{missing.first} is required" if missing.any?

      top_problem(body) || student_problem(body['student']) || forms_problem(body['forms'])
    end

    def top_problem(body)
      if !body['request_id'].is_a?(String) || !body['request_id'].match?(REQUEST_ID)
        'request_id is "sisreq_" and 10 to 40 letters or digits'
      elsif !nullable_string?(body['application_id']) then 'application_id is a string or null'
      elsif !nullable_string?(body['household_id']) then 'household_id is a string or null'
      elsif STEPS.exclude?(body['step']) then 'step is not a known step'
      elsif !nullable_string?(body['academic_year'], ACADEMIC_YEAR) then 'academic_year is YYYY-YY or null'
      elsif !nullable_string?(body['term']) then 'term is a string or null'
      elsif DELIVERIES.exclude?(body['delivery']) then 'delivery is "embed" or "email"'
      elsif !body['expire_at'].nil? && parse_time(body['expire_at']).nil? then 'expire_at is a date-time or null'
      end
    end

    def student_problem(student)
      return 'student is an object' unless student.is_a?(Hash)
      return "unknown property student.#{(student.keys - STUDENT_KEYS).first}" if (student.keys - STUDENT_KEYS).any?

      if !student['sis_id'].is_a?(String) then 'student.sis_id is required'
      elsif !student['name'].is_a?(String) then 'student.name is required'
      elsif !nullable_string?(student['birth_date'], DATE) then 'student.birth_date is YYYY-MM-DD or null'
      elsif !student['age'].is_a?(Integer) || !student['age'].between?(0, 120) then 'student.age is 0 to 120'
      end
    end

    def forms_problem(forms)
      return "forms is a list of 1 to #{MAX_FORMS} forms" if !forms.is_a?(Array) || !forms.size.between?(1, MAX_FORMS)

      forms.each_with_index do |form, index|
        problem = form_problem(form)

        return "forms[#{index}]: #{problem}" if problem
      end

      nil
    end

    def form_problem(form)
      return 'a form is an object' unless form.is_a?(Hash)
      return "unknown property #{(form.keys - FORM_KEYS).first}" if (form.keys - FORM_KEYS).any?

      if !form['form_key'].is_a?(String) || !form['form_key'].match?(FORM_KEY)
        'form_key is FRM-nnn with an optional -A, -M, or -U13'
      elsif !form['version'].is_a?(String) || !form['version'].match?(VERSION) then 'version is like 5.0'
      elsif !form['signers'].is_a?(Array) || form['signers'].empty? then 'signers lists at least one signer'
      elsif (problem = form['signers'].lazy.filter_map { |s| signer_problem(s) }.first) then problem
      elsif !values_object?(form, 'values') then 'values maps field names to strings, numbers, or booleans'
      elsif !values_object?(form, 'stevensed_values')
        'stevensed_values maps field names to strings, numbers, or booleans'
      end
    end

    def signer_problem(signer)
      return 'a signer is an object' unless signer.is_a?(Hash)
      return "unknown property #{(signer.keys - SIGNER_KEYS).first}" if (signer.keys - SIGNER_KEYS).any?

      if !nonempty_string?(signer['role']) then 'signer.role is required'
      elsif !nonempty_string?(signer['person_id']) then 'signer.person_id is required'
      elsif !nonempty_string?(signer['name']) || signer['name'].size > 200 then 'signer.name is 1 to 200 characters'
      elsif !signer['email'].is_a?(String) || signer['email'].size > 254 || !signer['email'].match?(EMAIL)
        'signer.email is an email address'
      end
    end

    def values_object?(form, key)
      return true unless form.key?(key)

      form[key].is_a?(Hash) && form[key].values.all? { |v| v.is_a?(String) || v.is_a?(Numeric) || v.in?([true, false]) }
    end

    def nullable_string?(value, pattern = nil)
      value.nil? || (value.is_a?(String) && (pattern.nil? || value.match?(pattern)))
    end

    def nonempty_string?(value)
      value.is_a?(String) && value.present?
    end

    def parse_time(value)
      return unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/)

      Time.iso8601(value)
    rescue ArgumentError
      nil
    end

    # -- Plan: every form resolved and checked before anything is created ----------------------------------------

    # [plans, nil] or [nil, Refusal].
    def plan(body, today: Stevensed.today)
      student = body['student']

      plans = body['forms'].each_with_index.map do |form, index|
        refusal_or_plan = plan_form(form, student, today, step: body['step'])

        if refusal_or_plan.is_a?(Refusal)
          refusal_or_plan.form_index = index
          refusal_or_plan.form_key = form['form_key']

          return [nil, refusal_or_plan]
        end

        refusal_or_plan
      end

      [plans, nil]
    end

    def plan_form(form, student, today, step: nil)
      age = student['age']
      external_id = "#{form['form_key']}_v#{form['version']}"
      templates = Template.where(external_id:).order(:id).to_a
      template = templates.find { |t| t.archived_at.nil? }

      unless template
        return refuse('archived_template', "#{external_id} is archived") if templates.any?

        return refuse('unknown_version', "no template for #{external_id}")
      end

      return refuse('not_issuable', "#{external_id} cannot be issued before its effective date") unless
        issuable?(template, form['form_key'], today)

      return refuse('wrong_band', "#{form['form_key']} is not the version for a student aged #{age}") unless
        band_fits?(form['form_key'], age)

      roles = signer_roles(template, form, student)

      return roles if roles.is_a?(Refusal)

      left_out = required_role_left_out(template, roles) unless step == CO_PARENT_STEP

      return refuse('missing_role', "#{external_id} needs a signer for #{left_out}") if left_out

      Plan.new(form:, template:, roles:,
               family_values: assign_values(template, roles, form['values'].to_h, external_id),
               stevensed_values: staff_values(template, form['stevensed_values'].to_h, external_id))
    end

    def refuse(code, message)
      Refusal.new(code:, message:)
    end

    def effective_date(template)
      value = template.preferences.to_h.dig(PolicySync::PREFERENCE_KEY, 'effective')

      Date.parse(value) if value.present?
    rescue Date::Error
      nil
    end

    def issuable?(template, form_key, today)
      effective = effective_date(template)

      return true if effective.nil? || effective <= today
      return true if template.preferences.to_h.dig(PolicySync::PREFERENCE_KEY, 'issue_early') == true

      newest_future = active_versions(form_key).select { |t| (effective_date(t) || today) > today }
                                               .max_by { |t| template_version(t) }

      newest_future&.id == template.id
    end

    def active_versions(form_key)
      Template.where(archived_at: nil).where('external_id LIKE ?', "#{Template.sanitize_sql_like(form_key)}\\_v%")
              .to_a.select { |t| t.external_id.to_s[PolicySync::FORM_EXTERNAL_ID, :key] == form_key }
    end

    def template_version(template)
      Gem::Version.new(template.external_id.to_s[PolicySync::FORM_EXTERNAL_ID, :version] || '0')
    end

    def band_fits?(form_key, age)
      case form_key[/-(U13|M|A)\z/, 1]
      when 'U13' then age < 13
      when 'A' then age >= 18
      when 'M' then age.between?(13, 17) || (age < 13 && active_versions("#{form_key.delete_suffix('-M')}-U13").empty?)
      else true
      end
    end

    # The family roles named in the request, in the request's order: [{ 'name', 'uuid', 'signer' }].
    def signer_roles(template, form, student)
      family = template.submitters.reject { |s| Sis.staff_role?(s['name']) }
      seen = []

      form['signers'].map do |signer|
        role = family.find { |s| s['name'].to_s.casecmp?(signer['role'].to_s.strip) }

        return refuse('unknown_role', "#{signer['role']} is not a signer role of #{template.external_id}") unless role
        return refuse('unknown_role', "#{role['name']} is named twice") if seen.include?(role['uuid'])

        if student['age'] < 18 && signer['person_id'] == student['sis_id'] && !role['name'].match?(/\Astudent\z/i)
          return refuse('unknown_role', "a student under 18 cannot sign as #{role['name']}")
        end

        seen << role['uuid']
        { 'name' => role['name'], 'uuid' => role['uuid'], 'signer' => signer }
      end
    end

    # A family role that the request does not name and whose required fields would then stay empty.
    def required_role_left_out(template, roles)
      required = template.fields.select { |f| f['required'] }.pluck('submitter_uuid') - roles.pluck('uuid')

      template.submitters.find { |s| required.include?(s['uuid']) && !Sis.staff_role?(s['name']) }&.dig('name')
    end

    def staff_role(template)
      template.submitters.find { |s| Sis.staff_role?(s['name']) }
    end

    # { role uuid => { field name => value } } for the family signers in the request.
    def assign_values(template, roles, values, external_id, key: 'values')
      by_role = roles.to_h { |r| [r['uuid'], {}] }
      skipped = []

      values.each do |name, value|
        field = template.fields.find do |f|
          plain_quotes(f['name']) == plain_quotes(name) && by_role.key?(f['submitter_uuid'])
        end

        field ? by_role[field['submitter_uuid']][field['name']] = value : skipped << name
      end

      log_skipped(external_id, key, skipped)

      by_role
    end

    def staff_values(template, values, external_id)
      role = staff_role(template)

      assign_values(template, [role].compact, values, external_id, key: 'stevensed_values').values.first || {}
    end

    def plain_quotes(name)
      name.to_s.tr('‘’“”', %q(''""))
    end

    def log_skipped(external_id, key, names)
      return if names.empty?

      Rails.logger.warn("StevensED SIS request: #{external_id} has no field for #{key} #{names.join(', ')}")
    end

    # -- Create ---------------------------------------------------------------------------------------------------

    def body_sha256(raw_body)
      Digest::SHA256.hexdigest(raw_body.to_s)
    end

    # Creates every submission and the stored answer in one transaction. Returns [answer, submissions].
    # Raises ActiveRecord::RecordNotUnique when the same request_id was stored meanwhile.
    def create!(body, plans, raw_body:)
      submissions = []
      answer = nil

      ApplicationRecord.transaction do
        submissions = plans.map { |plan| create_submission(body, plan) }
        answer = { 'request_id' => body['request_id'], 'repeated' => false,
                   'forms' => plans.zip(submissions).map { |plan, submission| form_answer(plan, submission) } }

        StevensedSisRequest.create!(request_id: body['request_id'], body_sha256: body_sha256(raw_body),
                                    credential_tag: StevensedSisRequest.credential_tag(body['request_id']),
                                    response: answer)
      end

      [answer, submissions]
    end

    def after_commit!(body, submissions)
      QueueOutage.tolerate('SIS expiration') { Submissions::CreateFromSubmitters.maybe_enqueue_expire_at(submissions) }
      if body['delivery'] == 'email'
        QueueOutage.tolerate('SIS invitations') { Submissions.send_signature_requests(submissions) }
      end
      QueueOutage.tolerate('creation webhook') { WebhookUrls.enqueue_events(submissions, 'submission.created') }
      QueueOutage.tolerate('search index') { SearchEntries.enqueue_reindex(submissions) }
    end

    def create_submission(body, plan)
      template = plan.template
      user = sender(template)
      attrs = { submitters: submitter_attrs(body, plan, user) }
      attrs[:expire_at] = parse_time(body['expire_at']) if body['expire_at'].present?

      params_hash = ActionController::Parameters.new(attrs).permit!
      submissions_attrs, = Submissions::NormalizeParamUtils.normalize_submissions_params!([params_hash], template,
                                                                                          purpose: :api)

      submission = Submissions.create_from_submitters(template:, user:, source: :api, submitters_order: 'preserved',
                                                      submissions_attrs:,
                                                      params: { 'send_email' => body['delivery'] == 'email' }).first

      raise Submissions::CreateFromSubmitters::BaseError, "#{template.external_id}: no submission" unless submission

      submission.submitters.each { |signer| SisInvitations.prepare!(signer, body['delivery']) }
      submission
    end

    def submitter_attrs(body, plan, user)
      family = plan.roles.map do |role|
        signer = role['signer']

        { uuid: role['uuid'], role: role['name'], email: signer['email'].strip.downcase, name: signer['name'].squish,
          metadata: metadata(body, plan.form, signer['person_id']),
          values: plan.family_values[role['uuid']].presence }.compact
      end

      staff = staff_role(plan.template)

      return family unless staff

      # Section 1 of FRM-201 and FRM-202 (term, course, lesson, withdrawal date, tuition, payment schedule) is the
      # StevensED role's, and the Payer agrees to it. The values are stored on the StevensED submitter now, so the
      # signing page draws them for every earlier signer (it merges all submitters' values), and they are read-only
      # in this submission, so nobody can change the terms after the family has signed.
      family + [{ uuid: staff['uuid'], role: staff['name'], email: official_email(user), name: STAFF_NAME,
                  metadata: metadata(body, plan.form, nil), values: plan.stevensed_values.presence,
                  readonly_fields: plan.stevensed_values.keys.presence }.compact]
    end

    def metadata(body, form, person_id)
      { Sis::SIS_KEY => true,
        Sis::STUDENT_ID_KEY => body.dig('student', 'sis_id'),
        Sis::HOUSEHOLD_ID_KEY => body['household_id'],
        Sis::REQUEST_ID_KEY => body['request_id'],
        Sis::STUDENT_AGE_KEY => Sis.band_for_age(body.dig('student', 'age')),
        Sis::FORM_KEY_KEY => form['form_key'], Sis::FORM_VERSION_KEY => form['version'],
        Sis::PERSON_ID_KEY => person_id }.compact
    end

    # The Agreements user the submissions are created by: STEVENSED_SIS_SENDER_EMAIL when it names an active user of
    # the template's account, otherwise the template's author.
    def sender(template)
      users = template.account.users.where(archived_at: nil)

      users.find_by(email: ENV.fetch(SENDER_EMAIL_ENV, '').strip.downcase.presence) || template.author
    end

    # The StevensED slot's address: STEVENSED_SIS_OFFICIAL_EMAIL (the office that countersigns), otherwise the sender.
    def official_email(user)
      ENV.fetch(OFFICIAL_EMAIL_ENV, '').strip.downcase.presence || user.email
    end

    def form_answer(plan, submission)
      roles = submission.template_submitters.to_a.index_by { |s| s['uuid'] }

      { 'form_key' => plan.form['form_key'], 'form_version' => plan.form['version'],
        'submission_id' => submission.id, 'template_id' => submission.template_id,
        'document_id' => Records.document_id(submission),
        'submitters' => submission.submitters.sort_by(&:id).map do |s|
          { 'submitter_id' => s.id, 'role' => roles.dig(s.uuid, 'name'),
            'person_id' => s.metadata.to_h[Sis::PERSON_ID_KEY] }
        end }
    end
  end
end
