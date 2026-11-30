# frozen_string_literal: true

# StevensED: light and dark themes. The <html> element carries a data-theme value only when a signed-in user chose Light or
# Dark on Settings, Profile; with no attribute the page follows prefers-color-scheme (System). Signing and public
# pages never pass a user, so they always follow the device.
module StevensedAppearanceHelper
  THEMES = { 'light' => 'docuseal', 'dark' => 'docuseal-dark' }.freeze

  def stevensed_appearance(user = try(:current_user))
    return 'system' unless user

    value = user.user_configs.find { |c| c.key == UserConfig::APPEARANCE_KEY }&.value
    UserConfig::APPEARANCES.include?(value) ? value : 'system'
  end

  def stevensed_theme_attribute(user = try(:current_user))
    THEMES[stevensed_appearance(user)]
  end
end
