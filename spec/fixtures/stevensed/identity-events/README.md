# Published identity event fixtures

These are the `envelope.completed` events Agreements builds for every vendored Policy Library map (`../policy-library`), normalized with fixed ids, times and hashes, plus `signature-vectors.json` with a test secret for both channels:
- events sent to identity, signed over `<timestamp>.<body>`;
- identity's requests to Agreements, signed over `<timestamp>.<METHOD>.<path and query>.<body>`.

`spec/lib/stevensed/identity_events_published_fixtures_spec.rb` fails when what Agreements builds differs from these files. stevensed-identity vendors them in `test/fixtures/agreements-events` and runs each event through its own handler (integration map T2, December 3, 2026).

After an intended change:
1. `STEVENSED_WRITE_EVENT_FIXTURES=1 bundle exec rspec spec/lib/stevensed/identity_events_published_fixtures_spec.rb`
2. Review the diff.
3. Refresh identity's copy.
