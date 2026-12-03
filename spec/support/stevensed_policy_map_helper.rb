# frozen_string_literal: true

# StevensED: completed envelopes built from the vendored Policy Library maps (spec/fixtures/stevensed/policy-library),
# every field filled with a plausible value and each radio with its first option. Used by the Policy Library contract
# spec and the published identity event fixtures.
module StevensedPolicyMapHelper
  POLICY_MAPS_DIR = 'spec/fixtures/stevensed/policy-library'

  def policy_maps
    Rails.root.glob("#{POLICY_MAPS_DIR}/*.json").map { |p| p.basename.to_s }.sort
  end

  # "FRM-301-U13_v4.0.json" is the form FRM-301-U13, version 4.0. "First-Time-Enrollment-M_4de77893.json" is a
  # packet; PolicySync names it "<family>@<12-hex digest>", so the 8-digit file digest is padded.
  def external_id_for(map)
    stem = map.delete_suffix('.json')
    return stem if stem.start_with?('FRM-')

    family, digest = stem.split('_')
    "#{family}@#{digest.ljust(12, '0')}"
  end

  def map_fields(map)
    JSON.parse(Rails.root.join(POLICY_MAPS_DIR, map).read)['fields']
  end

  def form_version_of(map)
    map[/_v(\d+\.\d+)\.json\z/, 1] || '5.0'
  end

  def text_value(name, map)
    case name
    when /Form version\z/i then form_version_of(map)
    when /email/i then family_email
    when /Academic year\z/i then '2026-27'
    else 'Sam Student'
    end
  end

  # A plausible completed envelope: every field filled, each radio with its first option.
  def sample_values(map)
    map_fields(map).each_with_object({}) do |f, values|
      next if values.key?(f['name'])

      value = case f['type']
              when 'date' then f['name'].to_s.match?(/birth/i) ? '2016-04-03' : '2026-11-20'
              when 'checkbox' then true
              when 'radio' then f['options']&.first
              when 'text' then text_value(f['name'], map)
              end
      values[f['name']] = value unless value.nil?
    end
  end

  # `account`, `staff` and `family_email` come from the spec's lets.
  def completed_event(map, values = sample_values(map), metadata: {})
    template = stevensed_template_from_map(account:, author: staff, map: "policy-library/#{map}",
                                           external_id: external_id_for(map))
    submission = stevensed_envelope(template, family_email:, staff_email: staff.email, values:, metadata:)
    described_class.build('envelope.completed', submission, event_id: "contract_#{map}")
  end
end

RSpec.configure do |config|
  config.include StevensedPolicyMapHelper
end
