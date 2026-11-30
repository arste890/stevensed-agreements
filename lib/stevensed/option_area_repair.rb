# frozen_string_literal: true

module Stevensed
  # StevensED: links choice areas to their options on templates imported before Stevensed::PolicySync kept the link.
  #
  # PolicySync used to drop each area's option, so radio and multiple-choice fields arrived without area
  # option_uuid and DocuSeal drew the chosen value as text in every option box instead of a tick in the chosen one.
  # The Policy Library field map lists a choice field's areas in the order of its options, one area per option, and
  # PolicySync kept that order, so area N belongs to option N. Fields that do not have exactly one area per option are
  # left alone and reported.
  #
  # Envelopes carry their own copy of the template's fields. A copy is repaired only while no signer of that field has
  # completed: completed signers' documents are sealed and are never changed (Submissions::EnsureResultGenerated).
  # Stored values are option values, not uuids, so linking areas changes no value.
  module OptionAreaRepair
    CHOICE_TYPES = %w[radio multiple].freeze

    Report = Struct.new(:templates, :template_fields, :envelopes, :envelope_fields, :skipped, :sealed,
                        keyword_init: true)

    module_function

    def call(dry_run: true, envelopes: true)
      report = Report.new(templates: [], template_fields: 0, envelopes: [], envelope_fields: 0, skipped: [], sealed: [])

      Template.find_each do |template|
        fields, count = repaired(template.fields, "template #{template.id}", report)
        next if count.zero?

        report.templates << template.id
        report.template_fields += count
        template.update_columns(fields:, updated_at: Time.current) unless dry_run
      end

      repair_envelopes(report, dry_run:) if envelopes

      report
    end

    def repair_envelopes(report, dry_run:)
      Submission.where(completed_at: nil).includes(:submitters).find_each do |submission|
        completed = submission.submitters.select(&:completed_at?).map(&:uuid)
        fields, count = repaired(submission.template_fields, "envelope #{submission.id}", report, sealed: completed)
        next if count.zero?

        report.envelopes << submission.id
        report.envelope_fields += count
        submission.update_columns(template_fields: fields) unless dry_run
      end
    end

    # Returns [fields with choice areas linked to their options, number of fields changed].
    def repaired(fields, label, report, sealed: [])
      count = 0

      result = Array(fields).map do |field|
        next field unless needs_repair?(field)

        if sealed.include?(field['submitter_uuid'])
          report.sealed << "#{label}: #{field['name']}"
          next field
        end

        unless field['areas'].size == field['options'].size
          report.skipped << "#{label}: #{field['name']} " \
                            "(#{field['areas'].size} areas, #{field['options'].size} options)"
          next field
        end

        count += 1
        field.merge('areas' => field['areas'].each_with_index.map do |area, index|
          area.merge('option_uuid' => field['options'][index]['uuid'])
        end)
      end

      [result, count]
    end

    def needs_repair?(field)
      field.is_a?(Hash) && CHOICE_TYPES.include?(field['type']) && field['options'].present? &&
        Array(field['areas']).size > 1 && field['areas'].none? { |area| area['option_uuid'].present? }
    end
  end
end
