# SIS and Agreements contract, version 1

This folder is committed byte-identical in `stevensed-sis` (at `apps/sis/contracts/sis-agreements/v1/`) and `stevensed-agreements` (at `contracts/sis-agreements/v1/`). Each repository's tests read the examples and the HMAC vectors from its own copy, and check every file against `SHA256SUMS`. Change it only by a new version folder, or by the same change in both repositories, with `SHA256SUMS` regenerated (`shasum -a 256 README.md examples/*.json schemas/*.json hmac-vectors.json > SHA256SUMS`).

Design: `forms-signing-design-2026-12-03.md` (shared notes), sections 3 and 5.

## 1. SIS to Agreements: requests

All requests carry:

- `X-StevensED-Timestamp`: Unix seconds.
- `X-StevensED-Signature`: `v1=` and the lowercase hex HMAC-SHA256, keyed with `STEVENSED_SIS_SECRET`, of `"<timestamp>.<METHOD>.<path with query>.<raw body>"`. For a GET the body is empty. This is the scheme of Agreements' identity reconcile.
- Agreements refuses a timestamp more than 300 seconds from its clock (401 `stale_timestamp`), a bad signature (401 `bad_signature`), and a body that does not match the request schema (400 `invalid_request`).
- Field names in `values` and `stevensed_values` are the Policy Library's DocuSeal field names for that form version. A name the template does not have is dropped, and Agreements logs only the name.

| Method and path | Body | Answer |
|---|---|---|
| `POST /stevensed/sis/requests` | `schemas/request.schema.json` | 201 (or 200 for a repeat), `schemas/request-response.schema.json` |
| `POST /stevensed/sis/requests/lookup` | `request_id` and `body_sha256` only | 200 with both fields and a status of `found`, `absent` or `retired` |
| `POST /stevensed/sis/requests/retire` | Original `request_id` and `body_sha256` only | 200 with both fields and `status` of `retired` or 409 if the ID is already in use |
| `POST /stevensed/sis/submitters/:id/embed` | `{}` | 200 `{ "embed_url": "https://…/s/<slug>", "expires_at": "<ISO>" }` |
| `POST /stevensed/sis/submitters/:id/email` | `{}` | 200 sent, 202 owed, or 409 uncertain or refused with `submitter_id`, `invitation`, and `sent_at` |
| `POST /stevensed/sis/submissions/:id/void` | `{ "reason": "…" }` | 200 `{ "submission_id": 812, "archived_at": "<ISO>" }`, or 422 `already_signed` |
| `POST /stevensed/sis/submissions/:id/withdraw-access` | `{ "request_id": "…", "cause": "restriction" }` | 200 `{ "request_id": "…", "submission_id": 812, "archived_at": "<ISO>" }` |
| `GET /stevensed/sis/events?since=<Unix s>&limit=<1..100>` | none | 200 `schemas/events-page.schema.json` |

Rules for `POST /stevensed/sis/requests`:

- `request_id` is idempotent. The same id with the same body returns the same IDs with current invitation details and `"repeated": true` (200). The same id with a different body returns 409 `request_conflict`.
- Agreements picks the template by `form_key` and `version`. It refuses (422) a version it has no active template for (`unknown_version`), an archived template (`archived_template`), a version not yet issuable (`not_issuable`), a band that does not match the student's age (`wrong_band`), an unknown role (`unknown_role`), and a request that leaves out a role with required fields (`missing_role`). The step `co-parent-invite` names only the second parent, so it may leave the others out.
- `delivery: "embed"` creates the submitters with no email. `delivery: "email"` saves one invitation per signer and queues them in signing order.
- Creation, repeat, and lookup report each signer's current `invitation`. The value is `none` when no email was requested, `owed` while waiting to send, `uncertain` when acceptance could not be confirmed, `refused` after four definite failures, or `sent` when the mail server accepted the invitation. Only `sent` confirms the current attempt. `sent_at` is the last confirmed acceptance in UTC, or null. An older acceptance may still be present during a resend.
- An email request within five minutes of acceptance returns the last confirmed time without sending another invitation. Repeating a pending, uncertain, or refused request never starts a second delivery. After a definite failure, the next three attempts wait at least 5 minutes, 30 minutes, and 2 hours respectively. Staff must check uncertain or refused invitations before trying again in Agreements.
- The StevensED countersignature is added by Agreements, not named in the request. Values for fields that StevensED fills (FRM-201 and FRM-202 Section 1) come in `forms[].stevensed_values`.
- The answer never contains a slug or a signing URL. Those come only from the `embed` endpoint, one at a time, after the SIS has checked who is signing. `expires_at` is how long the SIS may hold the URL before it asks for a new one. The link itself keeps working until the form is signed, voided, or expires, so it is never stored or shown to anyone else.

### Checking a lost answer

Send a signed POST to `/stevensed/sis/requests/lookup` with a JSON object containing the original `request_id` and `body_sha256`, the lowercase hex SHA-256 of the exact original creation body. This check never creates submissions, changes records, or sends invitations.

- A 200 response echoes both fields. For `"status": "found"`, it also returns `forms` in the original order, as in the creation response with `template_id` omitted. The SIS records tasks only after checking the echoed values and the forms.
- Only a 200 with the two matching fields and `"status": "absent"` means that no answer is on file. Answers are retained for 400 days. Never infer absence outside that window.
- One ID identifies one exact request body. After confirmed absence, only an identical body may be retried under that ID. Before changing any contents, close the unanswered ID with a separately signed POST to `/stevensed/sis/requests/retire` using the same two fields as lookup. Retirement takes the creation lock. It saves only a receipt and never sends an invitation. A delayed creation cannot use a retired ID.
- A matching 200 response with `status` of `retired` confirms retirement. Repeating retirement or checking that ID with lookup returns the same receipt. The replacement needs a fresh ID. If creation won the race, retirement returns 409. Look up the original answer before doing anything else. A timeout or busy lock cannot authorize a replacement.
- A credential or body that differs from the original gets 409 `request_conflict` without the stored answer. A save in progress gets 503 `request_pending`. Creation also checks the credential on a repeat.
- Any other result, including a missing endpoint, proxy error, invalid response, or timeout, leaves the outcome unknown. Check again later without sending an invitation. After 72 hours with no certain answer, staff decide what to do. Never send again automatically.

Rules for `POST /stevensed/sis/submissions/:id/withdraw-access`

- Use this only after `void` returns `already_signed` for a court restriction (`restriction`), a payer change (`payer`), or a replaced or declined registration (`registration`). The original request ID must match the submission. A mismatch returns 409 `request_conflict`.
- Under the signing lock, archive a partly signed form only if a family signature is still outstanding. Preserve all signatures and record the archive event. A completed form or a form awaiting only staff stays unchanged. The response for a form that is not partly signed is 422 `not_partial`.
- Repeating a withdrawal for an archived form returns its original archive time. Check the request ID, submission ID, and archive time before recording success. Keep links blocked and retry an unconfirmed withdrawal until the archive or a final event arrives.

Rules for `POST /stevensed/sis/submissions/:id/void`:

- A form that any signer other than StevensED has signed is not voided. The answer is 422 `{ "error": "already_signed", "message": "…" }`, and the form stays as it was. No other refusal uses that code.
- A void and a signature never both take effect. The one that comes first counts: the void is refused, or the signer is told that the form is archived.
- Voiding a form that is already archived answers 200 with the first `archived_at`, whoever signed it.
- Staff can still archive a partly signed form in Agreements. The SIS learns of it from `submission.archived` with `by` set to `staff`.
- A withdrawal remains final even when the form was already archived. Send a new form from the SIS if a withdrawn or replaced form is needed again.
- Staff can restore other archived forms. Each restore increments `cycle`, starting at 1. An omitted cycle means 0. A restore has ID `agr_<id>_restored_<cycle>`. The first archive uses `agr_<id>_archived` and later archives add `_<cycle>`. Use the cycle to order changes even within one second. Each archive closes its own cycle. Restoring does not undo a signature, refusal or expiration.
- Permanent removal through the staff page or API is limited to unsigned SIS forms without a hold. The event contains only the schema version, event ID, type, time, opaque request ID and submission ID. It is final regardless of delivery order. Keep the request recorded and show staff that the form was removed.

## 2. Agreements to SIS: events

`POST <STEVENSED_SIS_EVENTS_URL>`, for example `https://sis.stevensed.org/api/integrations/agreements/events`, with:

- `X-StevensED-Timestamp`: Unix seconds.
- `X-StevensED-Event-Id`: equal to the body's `id`.
- `X-StevensED-Signature`: `v1=` and the hex HMAC-SHA256, keyed with `STEVENSED_SIS_EVENTS_SECRET`, of `"<timestamp>.<raw body>"`. This is the scheme of Agreements' identity events.

The SIS answers 200 for a new or a repeated event id, 401 for a bad signature or a timestamp more than 300 seconds off, and 422 for a body that fails the schema. Agreements retries any other answer, and any 401 or 422, with backoff for 72 hours. It never drops an event.

Event types include `submitter.completed`, `submission.completed`, `submitter.declined`, `submission.expired`, `submission.archived`, `submission.restored` and `submission.removed`. Body: `schemas/event.schema.json`. `items` carries only the facts the SIS records (`examples/event-*.json`), never health detail, never a court order's text, and never a PDF.

`GET /stevensed/sis/events` returns the same events in order of `created_at`, oldest first, after `since`. It pages with `more` and `next_since` and keeps events for 400 days.

## 3. Test vectors

`hmac-vectors.json` holds a test secret (not a real one), the inputs, the exact string signed, and the expected header for each scheme. Both sides must reproduce every vector.
