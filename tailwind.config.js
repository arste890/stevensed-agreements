module.exports = {
  future: {
    hoverOnlyWhenSupported: true
  },
  plugins: [
    require('daisyui')
  ],
  daisyui: {
    themes: [
      {
        docuseal: {
          // StevensED palette (stevensed.org brand tokens)
          'color-scheme': 'light',
          primary: '#e9e3d8',
          secondary: '#f0a7a9',
          accent: '#C13F44',
          neutral: '#2F3E68',
          'base-100': '#f7f5f1',
          'base-200': '#e9e3d8',
          'base-300': '#d8d0c1',
          'base-content': '#1f2948',
          '--rounded-btn': '1.9rem',
          '--btn-text-case': 'none', // StevensED: buttons in sentence case, as written
          '--tab-border': '2px',
          '--tab-radius': '.5rem'
        },
        // StevensED dark palette (lib/stevensed/email_dark_styles.rb): navy night surfaces, parchment text.
        'docuseal-dark': {
          'color-scheme': 'dark',
          primary: '#2a3458',
          'primary-content': '#f7f5f1',
          secondary: '#f0a7a9',
          'secondary-content': '#141a2e',
          accent: '#c13f44',
          'accent-content': '#ffffff',
          // Primary actions and selected states: light periwinkle with deep navy on it (11.6:1), as --sd-primary in
          // app/views/stevensed/_styles_dark.html.erb.
          neutral: '#c9d4f2',
          'neutral-content': '#141a2e',
          'base-100': '#141a2e',
          'base-200': '#1c2440',
          'base-300': '#3a4670',
          'base-content': '#dcd6cb', // body text; headings #f7f5f1
          info: '#9fb4e8',
          'info-content': '#141a2e',
          success: '#a9ddb4',
          'success-content': '#141a2e',
          warning: '#efd597',
          'warning-content': '#141a2e',
          error: '#f5c2c4',
          'error-content': '#141a2e',
          '--rounded-btn': '1.9rem',
          '--btn-text-case': 'none',
          '--tab-border': '2px',
          '--tab-radius': '.5rem'
        }
      }
    ],
    // System setting picks the dark theme when the page carries no data-theme (StevensedAppearanceHelper).
    darkTheme: 'docuseal-dark'
  }
}
