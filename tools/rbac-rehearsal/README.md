# Agreements RBAC rehearsal (staging only)

`run.mjs` drives Agreements' role-based access control end to end against **staging only**:
`auth-staging.stevensed.org` and `agreements-staging.stevensed.org`. It refuses any other host, including production.

## What it checks

1. T1, T2, and T4 sign in to Agreements through identity: admin, editor, and client.
2. T3 (disabled) is refused, and no Agreements user is created.
3. Mover: T1 ends T2's Registrar in the identity console, and Agreements makes T2 a viewer.
4. Joiner: T1 assigns Registrar again, and Agreements makes T2 an editor.
5. Logout: T2 signs out of identity, and Agreements ends T2's sessions (back-channel logout).
6. Leaver: T1 marks T2 as a leaver, and Agreements archives T2 and refuses sign-in.

Each check is read from Agreements staging, read-only, over SSH. The report lists each check with its UTC time and pass or fail.

## Before a run

- **Agreements staging** runs the RBAC image with `STEVENSED_ROLE_SOURCE=identity` and the provisioning secret set.
- **Staging identity:**
  - Turnstile is off (no site key) or uses Cloudflare's published test keys, which always pass. The script waits for the token only when a widget is shown.
  - Its Agreements client has the staging back-channel logout and provisioning addresses.
  - T2 holds Registrar and Bursar, with Registrar's prerequisites recorded.
- **Test accounts:** T1, T2, and T4's email, password, and TOTP secret, and T3's email (T3 is disabled and needs no password), are in a file outside any repository, readable by its owner only (mode 0600). The default path is `~/.config/stevensed/staging-t-accounts.json`; set `REHEARSAL_ACCOUNTS` to use another. The file looks like this:

  ```json
  { "T1": { "email": "…", "password": "…", "totp": "BASE32SECRET" }, "T2": { … }, "T3": { … }, "T4": { … } }
  ```

  The script never prints these values. TOTP codes are generated locally (RFC 6238).
- **Cloudflare Access:** Agreements staging sits behind Access. Add a service token to the accounts file as `"access": { "client_id": "…", "client_secret": "…" }`, and allow it in the Access application with a Service Auth policy. The script sends it only to Agreements staging. Without it, the run stops at the Access sign-in page.
- **After a run:** step 6 leaves T2 a leaver. Reactivate T2 on the staging console before the next run.

## Running

```bash
npm ci && npm run rehearse
```

Settings:
- `PLAYWRIGHT_FROM`: use an existing Playwright install. Point it at that project's `package.json` (for example the SIS repository's).
- `REHEARSAL_CHANNEL`: the browser channel. The default is `chrome`, the installed Chrome.
- `REHEARSAL_HEADED=1`: show the browser.
- `REHEARSAL_RESET=1`: after the last step, put T2 back as T1 in the console: reactivate it, and give back Registrar and Bursar. Then check that Agreements restores T2 as an editor. Without it, T2 stays a leaver. The last day of work stays recorded, because the console has no control for clearing it.
- `REHEARSAL_REPORT`: the report path.
- `REHEARSAL_SSH_HOST` and `REHEARSAL_SSH_KEY`: where Agreements staging is checked.
