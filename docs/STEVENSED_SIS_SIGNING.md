# SIS signing: production settings

The SIS asks Agreements for the forms a step needs, opens each signer in its own page, and learns of each signature from Agreements' events. The contract is `contracts/sis-agreements/v1/`. This page lists the environment variables the production operator sets at deploy. Secrets are never committed: set them in the deployment's secret store.

There is no single switch. Each part starts as soon as its own variable is set: `STEVENSED_SIS_SECRET` opens the SIS endpoints, `STEVENSED_COUNTERSIGN_NAME` starts the automatic countersignature, and `STEVENSED_SIS_SIGNING_ENABLED` controls only the daily list. To hold SIS signing back, leave `STEVENSED_SIS_SECRET` unset.

| Variable | What it is | Value at deploy |
|---|---|---|
| `STEVENSED_SIS_SIGNING_ENABLED` | The switch for the daily list below, and for nothing else. Only the value `true` turns it on. It does not close the SIS endpoints or stop the automatic countersignature. | `true` when the SIS's `agreements-signing` switch is turned on, and not before. |
| `STEVENSED_SIS_SECRET` | Shared secret for requests from the SIS (`/stevensed/sis/*`). Setting it opens the endpoints, whatever the other variables say. Unset: every SIS endpoint answers 503. | Secret store, the same value as the SIS's. |
| `STEVENSED_SIS_SENDER_EMAIL` | The Agreements user the SIS's submissions are created by. Unset or not a user: the template's author. | The registrar's Agreements user. |
| `STEVENSED_SIS_OFFICIAL_EMAIL` | The address on the StevensED slot of SIS forms (the office that countersigns when a person must). Unset: the sender's address. | The office that signs for StevensED. |
| `STEVENSED_SIS_EVENTS_URL` | Where events are posted. Unset: events are stored and served by `GET /stevensed/sis/events`, not posted. | The SIS's events URL. |
| `STEVENSED_SIS_EVENTS_SECRET` | Shared secret for events posted to the SIS. | Secret store, the same value as the SIS's. |
| `STEVENSED_COUNTERSIGN_NAME` | Printed name on the automatic StevensED countersignature (FRM-103, FRM-104, FRM-201, FRM-202). Setting it turns the automatic countersignature on, whatever the other variables say. It has no default: unset, nothing is countersigned automatically and the slot waits for an official. | The name of the official whom StevensED has authorized for it, with no title. |
| `STEVENSED_COUNTERSIGN_SIGNATURE` | The text drawn as the typed signature on the automatic countersignature, under 60 characters. Unset: `StevensED LLC`. | Leave unset unless the office decides otherwise. |

## Automatic countersignature

Agreements completes the StevensED slot of FRM-103, FRM-104, FRM-201, and FRM-202 sent by the SIS once every family signer has signed. It fills the signature, the printed name (`STEVENSED_COUNTERSIGN_NAME`), and the date (today in Denver). The event log and audit log record "Countersigned automatically for StevensED LLC" with the printed name, the request, and the statement that no person signed at that time; the audit log also says under the signature that it was applied automatically. When Vault signing is enabled, the completed PDF is sealed with the StevensED key as for any other record.

It does not countersign when `STEVENSED_COUNTERSIGN_NAME` is unset, when another required StevensED field is empty (the SIS sends those values in `stevensed_values`), or when a family signer has no recorded acceptance of electronic records. In each case the slot is left for an official. FRM-108 and FRM-301 are never countersigned automatically: COPPA verification stays with a person.

## Daily list for the StevensED official

Once a day, Agreements emails `STEVENSED_SIS_OFFICIAL_EMAIL` a list of SIS forms that the family has finished and that wait for a StevensED official (`Stevensed::OfficialDigest`). It has three groups: parent verification on FRM-108 (section 11) and FRM-301-U13 (section 8); FRM-103, FRM-104, FRM-201, and FRM-202 whose automatic countersignature was skipped; and any other SIS form with the StevensED signature open. For each form it gives the form's name and code, the student ID, the date it has been waiting since, and a link. It never contains names, email addresses, dates of birth, or form answers.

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
- **The signer is the person the SIS named.** The signing link itself identifies the signer, so the SIS opens it only for that person. A signer cannot pass an SIS form to someone else, and a student under 18 is refused in any role but Student. Someone signed in to Agreements under an address other than the signer's is refused too, and is asked to sign out first. A signer who is not signed in can use the link. StevensED staff can open the StevensED slot from their own accounts.
- **Electronic records come first.** A draft can be saved at any time, but the server refuses to finish a form until the signer has completed the electronic records step.
- **Expiry.** The expiry date limits the family. A form that every family signer signed in time does not expire: it stays open for the StevensED signature and on the daily list.
- **Superseded forms.** A newer signed version archives the same signer's earlier one only when both family forms name the same student. The signer is the same only when the email address and the name both match, because two people can share an address. Everyone who signed the earlier form, staff who signed as a parent included, must have signed the newer one. A form for one term, invoice, year, or course is replaced only by a form that names the same one (`Stevensed::Records::SCOPES`), and FRM-109, FRM-401, FRM-402, FRM-403, and FRM-404 are never replaced, because each is a request of its own. When a form does not say, or the names differ, both stay, and staff can mark the earlier one as replaced on its page. The page shows the records side by side, marks a different name, and names anyone who has not signed the newer one. It leaves out a newer form for another term, invoice, or year, and one that another person signed: one with another SIS person ID or, when either form has no person ID, another first name. After staff mark it, the family still sees it, and it is not a withdrawal. Two exceptions replace it automatically: FRM-102, which belongs to the signer, and an adult student's own form when the same person signed both in the Student role.
- **Voiding.** The SIS can void a form until someone in the family has signed it. After that the request is refused with `already_signed`. A signature that arrives while a form is being voided waits: it is saved only if the void does not go through. Staff can still archive a form that someone has signed on its page in Agreements, with a reason, and the SIS receives `submission.archived` with `by: staff`.
- **New form versions.** When the form sync archives a version, open SIS envelopes on it that the family has not finished are archived too, and the SIS receives `submission.archived` with `by: policy-sync`. A form the whole family has signed is kept, but the signing page is closed for StevensED too: to sign it, an administrator restores the archived template, signs, and lets the next sync archive it again.
- **Invitations.** An email request saves one owed invitation for each signer in the same transaction as the form. The first eligible signer is queued immediately. The five-minute sweep picks up invitations missed during an outage, in signing order. The mail server must accept a message before the signer gets a sent time. If delivery is uncertain, staff check the email history before deciding what to do. Automatic retries cannot send that attempt again. A manual request within five minutes of acceptance returns the last sent time.
- **Events.** Each event is stored before it is sent, and sending is retried for about 72 hours. Every five minutes the app also looks for events that were never queued, for signatures on SIS forms whose completion was never queued, and for automatic countersignatures whose completion never finished, going back 30 days. A signer on an SIS form sees success once the signature is saved, even if the job queue is down. `GET /stevensed/sis/events` serves the same events for 400 days, a few seconds after they happen. The daily retention sweep then deletes them and the stored requests, except events that were never delivered and anything about a form on a litigation hold.

## Release note: going back to an earlier version

After the first automatic countersignature, use `badd4a08` (#37) for rollback. The previous release `94bc026` cannot open those event logs or rebuild their audit logs. Let the job queue empty before going back. An audit log first made on the earlier version leaves out the statement that no person signed. Audit logs made again there leave it out too. Signed PDFs and audit logs that already exist are not affected. To stop countersigning without going back, unset `STEVENSED_COUNTERSIGN_NAME`.
