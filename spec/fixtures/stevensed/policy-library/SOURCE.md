# Policy Library field maps (vendored)

Copied unchanged from Policy Library. Do not edit these files here: change them in Policy Library and refresh.

- Repository: Policy-Library (https://github.com/arste890/Policy-Library.git)
- Paths: `forms/docuseal/*.json` and `forms/docuseal/envelopes/*.json`, without the archive folders
- Commit: `08079bcceebfaa09fc153504efe92eaaf5e957d9`
- Copied: 2026-12-03
- Scope: every current and upcoming map for the forms identity hears about (FRM-101, FRM-103, FRM-105, FRM-108,
  FRM-301) and the First-Time Enrollment and Annual Renewal packets

`spec/lib/stevensed/identity_events_policy_library_contract_spec.rb` checks that each map gives every fact identity reads and that
every radio option maps to a value identity knows. Refresh whenever Policy Library publishes a form version, before
its template is loaded into Agreements:

```sh
spec/fixtures/stevensed/policy-library/refresh.sh ../Policy-Library origin/main
```
