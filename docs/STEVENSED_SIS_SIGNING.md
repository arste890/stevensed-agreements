# SIS signing: production settings

The SIS asks Agreements for the forms a step needs, opens each signer in its own page, and learns of each signature from Agreements' events. The contract is `contracts/sis-agreements/v1/`. This page lists the environment variables the production operator sets at deploy. Secrets are never committed: set them in the deployment's secret store.

| Variable | What it is | Value at deploy |
|---|---|---|
| `STEVENSED_SIS_SIGNING_ENABLED` | Agreements' switch for SIS signing, matching the SIS's `agreements-signing` switch. Only the value `true` turns it on; unset or anything else is off. While it is off, the daily list below is not sent. | `true` when the SIS switch is turned on, and not before. |
| `STEVENSED_SIS_SECRET` | Shared secret for requests from the SIS (`/stevensed/sis/*`). Unset: every SIS endpoint answers 503. | Secret store, the same value as the SIS's. |
| `STEVENSED_SIS_SENDER_EMAIL` | The Agreements user the SIS's submissions are created by. Unset or not a user: the template's author. | The registrar's Agreements user. |
| `STEVENSED_SIS_OFFICIAL_EMAIL` | The address on the StevensED slot of SIS forms (the office that countersigns when a person must). Unset: the sender's address. | The office that signs for StevensED. |
| `STEVENSED_SIS_EVENTS_URL` | Where events are posted. Unset: events are stored and served by `GET /stevensed/sis/events`, not posted. | The SIS's events URL. |
| `STEVENSED_SIS_EVENTS_SECRET` | Shared secret for events posted to the SIS. | Secret store, the same value as the SIS's. |
| `STEVENSED_COUNTERSIGN_NAME` | Printed name on the automatic StevensED countersignature (FRM-103, FRM-104, FRM-201, FRM-202). It has no default: unset, nothing is countersigned automatically and the slot waits for an official. | The name of the official whom StevensED has authorized for it, with no title. |
| `STEVENSED_COUNTERSIGN_SIGNATURE` | The text drawn as the typed signature on the automatic countersignature, under 60 characters. Unset: `StevensED LLC`. | Leave unset unless the office decides otherwise. |

## Automatic countersignature

Agreements completes the StevensED slot of FRM-103, FRM-104, FRM-201, and FRM-202 sent by the SIS once every family signer has signed. It fills the signature, the printed name (`STEVENSED_COUNTERSIGN_NAME`), and the date (today in Denver). The event log and audit log record "Countersigned automatically for StevensED LLC" with the printed name, the request, and the statement that no person signed at that time; the audit log also says under the signature that it was applied automatically. When Vault signing is enabled, the completed PDF is sealed with the StevensED key as for any other record.

It does not countersign when `STEVENSED_COUNTERSIGN_NAME` is unset, or when another required StevensED field is empty (the SIS sends those values in `stevensed_values`). In both cases the slot is left for an official. FRM-108 and FRM-301 are never countersigned automatically: COPPA verification stays with a person.

## Daily list for the StevensED official

Once a day, Agreements emails `STEVENSED_SIS_OFFICIAL_EMAIL` a list of SIS forms that the family has finished and that wait for a StevensED official (`Stevensed::OfficialDigest`). It has three groups: parent verification on FRM-108 (section 11) and FRM-301-U13 (section 8); FRM-103, FRM-104, FRM-201, and FRM-202 whose automatic countersignature was skipped; and any other SIS form with the StevensED signature open. For each form it gives the form's name and code, the student ID, how long it has waited, and a link. It never contains names, email addresses, dates of birth, or form answers.

Nothing is sent when nothing waits, when `STEVENSED_SIS_OFFICIAL_EMAIL` is unset, or when `STEVENSED_SIS_SIGNING_ENABLED` is not `true`. At most one email is sent per day (Denver), recorded in `stevensed_official_digests`.

Agreements has no scheduler of its own; like the retention sweep (`tools/retention`), the list runs from a systemd timer on the host. To install it on the production host:

```
install -m 755 tools/official-digest/agreements-official-digest /usr/local/sbin/
install -m 644 tools/official-digest/agreements-official-digest.service tools/official-digest/agreements-official-digest.timer /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now agreements-official-digest.timer
```

The timer runs at 14:00 UTC (7:00 a.m. in Denver in winter, 8:00 a.m. in summer) and logs the outcome, with counts only, under the tag `agreements-official-digest`.

## Rules worth knowing

- **One request, one envelope.** A repeated `request_id` with the same body returns the first answer. A new `request_id` always creates a new envelope, even for the same student and form.
- **The signer is the person the SIS named.** The signing link itself identifies the signer, so the SIS opens it only for that person. A signer cannot pass an SIS form to someone else, and a student under 18 is refused in any role but Student.
- **Voiding.** The SIS can void a form until every signer has signed. After that the request is refused with `not_signable`.
- **New form versions.** When the form sync archives a version, open SIS envelopes on it that the family has not finished are archived too, and the SIS receives `submission.archived` with `by: policy-sync`. A form the whole family has signed is kept, but the signing page is closed for StevensED too: to sign it, an administrator restores the archived template, signs, and lets the next sync archive it again.
- **Events.** Each event is stored before it is sent, and sending is retried for about 72 hours. `GET /stevensed/sis/events` serves the same events for 400 days, a few seconds after they happen. The daily retention sweep deletes events and stored requests older than that.
