# Using QBD Bridge from an agent or script

## Order of work

1. `qbd_list_companies` to get the company keys and see which are read/write and approved.
2. Query before you write. Look up the customer, account or item you are about to reference, and take `ListID`, `TxnID` and `EditSequence` from QuickBooks, not from memory.
3. For a change, call once with `dryRun: true` if you are unsure of the request, then send it with an `idempotencyKey`.
4. Read every response's `statusSeverity`. `ok: true` on the result means no response had severity `Error`.

## Authorizing a company (`qbd_authorization`)

Use this tool when the user has authorized setting up access to the configured company. `status` is local and does not contact QuickBooks:

```json
{ "company": "sandbox", "action": "status" }
```

If already approved, close QuickBooks normally and call `verify`. Otherwise open the exact returned path as QuickBooks Admin, then start `action: "request"`. Complete QuickBooks' normal Application Certificate for the returned application identity, choosing always/unattended access and the intended QuickBooks user. The request waits for the dialog with a timeout, so use an asynchronous tool call or background CLI process if you must also operate the desktop. The bridge does not enter Admin credentials or approve permission dialogs itself.

QuickBooks 2024 may show an *Application permission* dialog whose `yes` field is initially disabled. Open **Learn more about permissions of applications that integrates with QuickBooks**, read the Intuit page, return to QuickBooks, type `yes`, then choose **Continue** and final **Confirm**. Older versions may finish with **Done**. Inspect the current UI; do not treat a disabled field as a typing failure or force-enable it. This flow was observed in Enterprise 24 testing and is described in the [authorization guide](AUTHORIZATION.md#disabled-yes-field-in-quickbooks-2024).

The request returns `PendingVerification`, not authorization. Close QuickBooks normally and call:

```json
{ "company": "sandbox", "action": "verify" }
```

Only a successful proof started with QuickBooks closed, followed by error-free session cleanup and normal QuickBooks exit, returns `authorized: true`. Failed fresh verification invalidates the current authorization flag while retaining historical proof and failure details. If the application name, path, configured permissions, Windows user, or computer changes, the previous enrollment is no longer current. Repeat per file; never infer access to other companies. A separately authorized desktop agent may operate the normal Admin certificate/settings for this company; the bridge itself does not automate those controls. See [the authorization guide](AUTHORIZATION.md) for certificate details, timeout recovery, and CLI equivalents.

## Named operations (`qbd_operation`)

```json
{
  "company": "sandbox",
  "operation": "invoice.add",
  "idempotencyKey": "invoice-acme-2026-12",
  "data": {
    "CustomerRef": { "FullName": "Acme Corp" },
    "TxnDate": "2026-12-01",
    "RefNumber": "1042",
    "InvoiceLineAdd": [
      { "ItemRef": { "FullName": "Consulting" }, "Quantity": 3, "Rate": "150.00" }
    ]
  }
}
```

- Field names are QBXML element names. Send them in any order.
- Reference fields (`...Ref`) take `{ "FullName": "..." }` or `{ "ListID": "..." }`.
- Repeating fields such as lines take a list.
- Send amounts as strings (`"150.00"`) to keep the decimals you mean.
- Dates are `YYYY-MM-DD`.
- An unknown field is an error that lists the known fields.
- `qbd_list_operations` returns every operation with its fields.

Reads work the same way and need no key:

```json
{ "company": "books", "operation": "customer.query", "data": { "NameFilter": { "MatchCriterion": "StartsWith", "Name": "Acme" }, "MaxReturned": 20 } }
```

```json
{ "company": "books", "operation": "report.general_detail", "saveAs": "gl-2026-11",
  "data": { "GeneralDetailReportType": "GeneralLedger", "ReportPeriod": { "FromReportDate": "2026-11-01", "ToReportDate": "2026-11-30" }, "ReportBasis": "Cash" } }
```

Report responses come back flattened: `report.columns` and `report.rows[].cells` keyed by column title.

## Any QBXML request (`qbd_query`, `qbd_write`)

Use these for anything the named operations do not cover. You control element order, and QBXML requires the order given in the QBXML reference.

```json
{
  "company": "sandbox",
  "idempotencyKey": "memo-fix-1042",
  "requests": [
    { "type": "InvoiceModRq",
      "body": { "InvoiceMod": { "TxnID": "1A2B-1700000000", "EditSequence": "1700000001", "Memo": "Corrected memo" } } }
  ]
}
```

JSON to QBXML rules:

| JSON | QBXML |
| --- | --- |
| object | element with child elements, in the order given |
| list | the element repeated |
| `"@name": value` | attribute, for example `"@iterator": "Start"` |
| `""` | empty element (clears a field in a Mod request) |
| `null` | omitted |

Or send raw text as `qbxml` with one `QBXMLMsgsRq` element. The bridge sets the XML declaration and QBXML version itself.

Large lists: use QuickBooks iterators. Send `"attributes": { "iterator": "Start" }` with `MaxReturned`, then repeat with `"iterator": "Continue"` and the returned `iteratorID`. An iterator only lives inside one QuickBooks session, so this needs `sessionIdleSeconds` above zero in the bridge config.

## Changes and idempotency

- Every call that changes data needs `idempotencyKey`. Name the business action: `"bill-vendor42-inv889"`.
- Same key, same request: the bridge returns the first result with `replayed: true` and sends nothing.
- Replays preserve the original `ok` value. A failed write stays failed on retry; inspect `original.responses` for its QuickBooks statuses.
- Concurrent callers sharing the same bridge data folder and company key serialize each idempotency key. If another call still owns it, wait and retry the same key; do not clear it or invent a replacement key.
- Same key, different request: `idempotency_key_reused`.
- QuickBooks does not roll back. In a multi-request call, earlier successes stay applied when a later request fails. Prefer one change per call.
- `Mod` requests need the current `EditSequence`. If someone edited the record since you read it, QuickBooks returns status 3200; query again and retry with a new key.

## Results

```json
{ "ok": true, "company": "sandbox", "kind": "write", "callId": "20261208T180000000Z-1a2b3c4d",
  "qbxmlVersion": "16.0", "idempotencyKey": "invoice-acme-2026-12",
  "responses": [ { "type": "InvoiceAddRs", "requestID": "1", "statusCode": 0, "statusSeverity": "Info",
                   "statusMessage": "Status OK", "data": { "InvoiceRet": [ { "TxnID": "...", "EditSequence": "..." } ] } } ] }
```

- Elements ending in `Ret` or `Line` are always lists, even with one item.
- `statusCode` 0 is success. 1 with severity `Info` means a query matched nothing. 500 and above with severity `Warn` succeeded with a warning. Severity `Error` failed.
- With `saveAs`, or when a result is large, the full result goes to a JSON file in the bridge `exports` folder and the reply holds `savedTo` plus a summary.

## Errors

Failures return `{ "ok": false, "error": { "code", "message", "hint" } }`.

| Code | Meaning | What to do |
| --- | --- | --- |
| `unknown_company`, `unknown_operation`, `unknown_field`, `invalid_request` | The call is malformed. | Fix the call. Nothing was sent. |
| `not_a_query` | `qbd_query` got a request that changes data. | Use `qbd_write`. |
| `read_only_company`, `destructive_not_allowed`, `request_denied` | The company's policy forbids this. | Stop. Only an administrator can change the config. Do not look for another route. |
| `idempotency_key_required`, `idempotency_key_reused` | Key missing or already used for something else. | Supply a correct key. |
| `idempotency_busy` | Another process is using this key. | Wait for it to finish, then retry the same key. An active key cannot be cleared. |
| `idempotency_record_invalid` | The saved key record is empty and its outcome cannot be established. | Check QuickBooks before an administrator clears it; do not resend under a new key. |
| `outcome_unknown` | A change was sent and no result came back. | Query QuickBooks to see whether it applied. Report to a person. Do not resend under a new key without checking. |
| `timeout` | QuickBooks did not answer in time; a dialog may be open. | For a read, retry later. For a change, treat as `outcome_unknown`. |
| `busy` | Another bridge process holds QuickBooks. | Retry shortly. |
| `company_file_missing` | The configured file is not reachable. | Report to a person. |
| `quickbooks_not_running` | Authorization request needs the configured company open as Admin. | Open the exact path from authorization status, then request again. |
| `quickbooks_still_open` | Verification did not start with QuickBooks closed. | Close it normally, then verify again. |
| `verification_cleanup_failed` | The query succeeded but session cleanup or normal QuickBooks exit did not. | Inspect the reported cleanup errors and QuickBooks window, close normally, and verify again. |
| `verification_superseded` | A newer authorization attempt replaced this verification before its result was saved. | Read authorization status and let the newer attempt finish before continuing. |
| `wrong_company_open` | The SDK session path differs from the configured file. | Stop and open the exact configured path. No authorization proof is recorded. |
| `quickbooks_sdk_error` | QuickBooks refused the connection or the XML; `hresult` and `hint` say why. | `0x80040400` is a QBXML parse error: fix element names or order. Approval errors need `qbd authorize`. |

For SDK error `0x80040440`, the grant may already exist, but the company needs normal QuickBooks complex-password setup before unattended access works. Have the authorized user complete **Sensitive Data Protection Setup** in QuickBooks, without passing the password to the bridge or logs, then close QuickBooks and verify again. Keep `personalData: "NotNeeded"` unless broader access is independently needed and authorized.

An interrupted verification records `VerificationFailed` with its timeout or worker-exit error when its attempt is still current. A late response cannot overwrite a newer attempt. A timeout can leave QuickBooks running without a visible window; inspect it before retrying, using the read-only [native window inventory](../tools/Get-QbdProcessWindows.ps1) if needed. Never infer authorization or start overlapping SDK attempts from a timeout.

## HTTP

```
GET  /health                 no token; liveness only
GET  /tools                  tool list and input schemas
POST /tools/<tool name>      body: the tool arguments as JSON
```

Send `Authorization: Bearer <token>`. The service listens on `127.0.0.1` only and refuses requests that carry an `Origin` header.
