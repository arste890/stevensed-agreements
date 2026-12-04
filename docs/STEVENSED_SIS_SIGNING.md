# SIS signing: production settings

The SIS (sis.stevensed.org) asks Agreements for the forms a step needs, opens each signer in its own page, and learns of each signature from Agreements' events. The contract is `contracts/sis-agreements/v1/`. This page lists the environment variables the production operator sets at deploy. Secrets are never committed: set them in the deployment's secret store.

| Variable | What it is | Value at deploy |
|---|---|---|
| `STEVENSED_SIS_SIGNING_ENABLED` | Agreements' switch for SIS signing, matching the SIS's `agreements-signing` switch. Only the value `true` turns it on; unset or anything else is off. While it is off, the daily list below is not sent. | `true` when the SIS switch is turned on, and not before. |
| `STEVENSED_SIS_SECRET` | Shared secret for requests from the SIS (`/stevensed/sis/*`). Unset: every SIS endpoint answers 503. | Secret store, the same value as the SIS's. |
| `STEVENSED_SIS_SENDER_EMAIL` | The Agreements user the SIS's submissions are created by. Unset or not a user: the template's author. | The registrar's Agreements user. |
| `STEVENSED_SIS_OFFICIAL_EMAIL` | The address on the StevensED slot of SIS forms (the office that countersigns when a person must). Unset: the sender's address. | `admin@stevensed.org` (Alec Stevens's decision; set by the production operator, docuseal-oracle, at deploy). |
| `STEVENSED_SIS_EVENTS_URL` | Where events are posted, for example `https://sis.stevensed.org/api/integrations/agreements/events`. Unset: events are stored and served by `GET /stevensed/sis/events`, not posted. | The SIS's events URL. |
| `STEVENSED_SIS_EVENTS_SECRET` | Shared secret for events posted to the SIS. | Secret store, the same value as the SIS's. |
| `STEVENSED_COUNTERSIGN_NAME` | Printed name on the automatic StevensED countersignature (FRM-103, FRM-104, FRM-201, FRM-202). It has no default: unset, nothing is countersigned automatically and the slot waits for an official. | `Alec Stevens` (Alec Stevens's decision of December 3, 2026: "Just print by name. Alec Stevens"). The name only, with no title. |
| `STEVENSED_COUNTERSIGN_SIGNATURE` | The text drawn as the typed signature on the automatic countersignature, under 60 characters. Unset: `StevensED LLC`. | Leave unset unless the office decides otherwise. |

## Automatic countersignature

Under Alec Stevens's decision of December 3, 2026 ("Automatic, if feasible"), Agreements completes the StevensED slot of FRM-103, FRM-104, FRM-201, and FRM-202 sent by the SIS once every family signer has signed. It fills the signature, the printed name (`STEVENSED_COUNTERSIGN_NAME`), and the date (today in Denver). The event log and audit log record "Countersigned automatically for StevensED LLC" with the printed name, the basis, and the SIS request. When Vault signing is enabled, the completed PDF is sealed with the StevensED key as for any other record.

It does not countersign when `STEVENSED_COUNTERSIGN_NAME` is unset, or when another required StevensED field is empty (the SIS sends those values in `stevensed_values`). In both cases the slot is left for an official. FRM-108 and FRM-301 are never countersigned automatically: COPPA verification stays with a person.

## Daily list for the StevensED official

Once a day, Agreements emails `STEVENSED_SIS_OFFICIAL_EMAIL` a list of SIS forms that the family has finished and that wait for a StevensED official (`Stevensed::OfficialDigest`, Alec Stevens's decision of December 3, 2026: "Yes, daily email"). It has three groups: parent verification on FRM-108 (section 11) and FRM-301-U13 (section 8); FRM-103, FRM-104, FRM-201, and FRM-202 whose automatic countersignature was skipped; and any other SIS form with the StevensED signature open. For each form it gives the form code, the student's SIS ID, how long it has waited, and a link. It never contains names, email addresses, dates of birth, or form answers.

Nothing is sent when nothing waits, when `STEVENSED_SIS_OFFICIAL_EMAIL` is unset, or when `STEVENSED_SIS_SIGNING_ENABLED` is not `true`. At most one email is sent per day (Denver), recorded in `stevensed_official_digests`.

Agreements has no scheduler of its own; like the retention sweep (`tools/retention`), the list runs from a systemd timer on the host. To install it on the production host:

```
install -m 755 tools/official-digest/agreements-official-digest /usr/local/sbin/
install -m 644 tools/official-digest/agreements-official-digest.service tools/official-digest/agreements-official-digest.timer /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now agreements-official-digest.timer
```

The timer runs at 14:00 UTC (7:00 a.m. in Denver in winter, 8:00 a.m. in summer) and logs the outcome, with counts only, under the tag `agreements-official-digest`.
