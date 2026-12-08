# Using QBD Bridge from an agent or script

## Order of work

1. `qbd_list_companies` to get the company keys and see which are read/write and approved.
2. Query before you write. Look up the customer, account or item you are about to reference, and take `ListID`, `TxnID` and `EditSequence` from QuickBooks, not from memory.
3. For a change, call once with `dryRun: true` if you are unsure of the request, then send it with an `idempotencyKey`.
4. Read every response's `statusSeverity`. `ok: true` on the result means no response had severity `Error`.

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
| `outcome_unknown` | A change was sent and no result came back. | Query QuickBooks to see whether it applied. Report to a person. Do not resend under a new key without checking. |
| `timeout` | QuickBooks did not answer in time; a dialog may be open. | For a read, retry later. For a change, treat as `outcome_unknown`. |
| `busy` | Another bridge process holds QuickBooks. | Retry shortly. |
| `company_file_missing` | The configured file is not reachable. | Report to a person. |
| `quickbooks_sdk_error` | QuickBooks refused the connection or the XML; `hresult` and `hint` say why. | `0x80040400` is a QBXML parse error: fix element names or order. Approval errors need `qbd authorize`. |

## HTTP

```
GET  /health                 no token; liveness only
GET  /tools                  tool list and input schemas
POST /tools/<tool name>      body: the tool arguments as JSON
```

Send `Authorization: Bearer <token>`. The service listens on `127.0.0.1` only and refuses requests that carry an `Origin` header.
