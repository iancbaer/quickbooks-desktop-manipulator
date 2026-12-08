# QBD Bridge

Lets an AI agent, script or workflow tool read and write QuickBooks Desktop company files without anyone sitting at QuickBooks.

QuickBooks Desktop has no web API. It has an SDK that accepts QBXML messages over COM, on the same Windows computer, after an Admin approves the calling application inside each company file. QBD Bridge wraps that SDK in three modern interfaces that share one set of tools:

- an **MCP server** (stdio) for AI agents,
- a **local HTTP API** with a bearer token for scripts and workflow tools,
- a **command line** for setup and one-off calls.

It needs Windows PowerShell 5.1 and QuickBooks Desktop. There is nothing else to install.

## Who this is for

Anyone who still keeps books in QuickBooks Desktop and needs to connect it to something newer: an AI agent, an automation platform, a nightly script, another system's API. If you have been exporting reports by hand, or re-keying invoices and bills from another system, this gives that work a programmable interface on your own computer. Your company file never leaves the machine, and no cloud service sits in between.

It is not for QuickBooks Online, which has its own web API.

This is an independent project. It is not affiliated with, endorsed by or supported by Intuit. QuickBooks is a trademark of Intuit Inc. You need your own licensed copy of QuickBooks Desktop.

**It can change your accounting records.** Read [Status](#status) and [Safeguards for writes](#safeguards-for-writes) first, back up your company file, and try it on a copy before your real books. It is provided as is, with no warranty.

## Status

Version 0.1.0. The offline suite has 77 passing checks covering request building, policy, idempotency, response parsing, authorization, front-end handling, and live-accounting-runner safeguards.

On December 8, 2026, the bridge completed the normal read/write application approval, a live company-record read, and a successful closed-QuickBooks authorization proof in a dedicated **Test Company** on QuickBooks Enterprise 24 (QBXML 18.0). The proof opened the exact configured file unattended, read its company record, and confirmed clean session shutdown and normal QuickBooks exit before recording `authorized: true`. The company's required complex Admin password setup was completed in QuickBooks; the bridge did not receive or store that password.

**The 11-step customer smoke test passed.** It verified a fresh closed-company proof, an unsent write dry run, the company identity, customer add/query/update/readback, successful add/update replays, and a real duplicate-name failure whose replay preserved both the QuickBooks error and nonzero CLI exit. A closed-company backup was taken before writing. That suite retained one synthetic customer and posted no accounting transactions.

**The separate 25-step accounting suite also passed.** It created isolated accounts, a customer, vendor, and service item, then posted and queried a journal entry, invoice, customer payment, vendor bill, bill payment by check, check, and deposit. It verified payment applications, successful journal replay, and rejection/replay of an unbalanced journal. All six account balances matched expectations; the independent accrual Trial Balance showed **1,125 debit and 1,125 credit**, with A/R and A/P both zero. The nine setup records and seven successful transactions remain in the disposable company. See [accounting test scope and results](docs/LIVE_ACCOUNTING_TESTS.md).

Live coverage includes `company.get`, customer add/query/update, account add/query, vendor add, service-item setup through `qbd_write`, the seven accounting add/query pairs above, and `report.general_summary` with `TrialBalance`. Coverage is limited to the exercised fields and fixture amounts. Still unverified:

- other fields and combinations, transaction modifications, credit memos, inventory, sales tax amounts, multicurrency, voids, and deletes;
- concurrent live writes and recovery from an interrupted live write; these are covered with offline stubs;
- the scheduled task in `install/`.

The session code follows a read-only extractor that is proven on QuickBooks Enterprise 24: same request processor, same unattended-mode preferences, same cleanup order. Write access is new. Prove it on a copy of a company file, or an Intuit sample company, before pointing it at real books.

## How it works

```
agent / script
   |  MCP (stdio)  or  HTTP 127.0.0.1  or  CLI
front end  -- validates the call, answers what it can without QuickBooks
   |  one JSON line per call, with a timeout
worker process  -- owns the QuickBooks session
   |  QBXML over COM (QuickBooks SDK request processor)
QuickBooks Desktop  -- opens the company file with the approved unattended login
```

The worker is separate because a QuickBooks SDK call cannot be cancelled, and a dialog in the QuickBooks window can block one forever. MCP, HTTP, `qbd call`, `qbd verify`, and `qbd authorize -RequestOnly` use this worker. If a call passes `requestTimeoutSeconds`, the front end ends the worker and starts a new one for the next call. It never terminates QuickBooks. One-off CLI calls release their worker before exiting and return a nonzero exit code for failed tool results, including QuickBooks error responses.

## Setup

1. Create the data folder and a starter config:

   ```powershell
   .\qbd.cmd init
   ```

   This writes `%LOCALAPPDATA%\QbdBridge\config.json`. Set `QBD_BRIDGE_HOME` to use another folder.

2. Edit the config. List each company file under a short key. Agents use the key; they can never pass a file path.

   ```json
   {
     "applicationName": "QBD Agent Bridge",
     "companies": {
       "sandbox": { "path": "C:\\QuickBooksTest\\Sandbox Copy.qbw", "access": "readwrite" },
       "books":   { "path": "\\\\server\\share\\Books.qbw", "access": "read" }
     }
   }
   ```

3. Check the setup. This does not start or contact QuickBooks:

   ```powershell
   .\qbd.cmd doctor
   ```

4. Approve the bridge in each company file, once, with the QuickBooks Admin at the computer. See [docs/AUTHORIZATION.md](docs/AUTHORIZATION.md).

   ```powershell
   .\qbd.cmd authorize -Company sandbox
   ```

   Agents can use the `qbd_authorization` tool's `status`, `request`, and `verify` actions without console prompts. The CLI equivalents are `authorize -Company sandbox -RequestOnly`, then `verify -Company sandbox` after closing QuickBooks normally. The normal QuickBooks Application Certificate still requires approval; only a successful closed-QuickBooks proof marks the company authorized. See [agent-driven approval](docs/AUTHORIZATION.md#agent-driven-approval).

5. Connect an agent. For an MCP client, register this command:

   ```json
   { "mcpServers": { "quickbooks-desktop": { "command": "C:\\path\\to\\qbd.cmd", "args": ["mcp"] } } }
   ```

   For HTTP, create a token and start the service:

   ```powershell
   .\qbd.cmd token-new
   ```

   ```powershell
   .\qbd.cmd serve
   ```

   To keep the HTTP service running across logons, see `install/Register-QbdBridgeTask.ps1`.

## Tools

| Tool | What it does |
| --- | --- |
| `qbd_list_companies` | Configured companies, access level, whether approved. |
| `qbd_authorization` | Inspect approval status, request the QuickBooks certificate, or verify access with QuickBooks closed. |
| `qbd_list_operations` | Named operations and their fields. |
| `qbd_operation` | One named operation, such as `customer.query`, `invoice.add`, `journal_entry.add`, `report.general_detail`. Fields in any order. |
| `qbd_query` | Any QBXML query or report request. Refuses everything that is not a query. |
| `qbd_write` | Any QBXML request that adds, changes, voids or deletes. |
| `qbd_session` | Show or close the session with QuickBooks. |

[docs/AGENT_GUIDE.md](docs/AGENT_GUIDE.md) has the request format, examples and error codes.

## Safeguards for writes

- **Read-only by default.** A company is `access: read` unless the config says `readwrite`. The bridge asks QuickBooks for a read-only grant for read-only companies, so QuickBooks enforces it too.
- **Default-deny classification.** Only requests whose name ends in `QueryRq` count as reads. Anything else, including request types the bridge has never seen, is treated as a write.
- **Deletes, voids and merges are off** unless the company has `allowDelete: true`.
- **Optional allow and deny lists** per company (`allowRequests`, `denyRequests`).
- **Idempotency keys are required** for every change. Concurrent calls with the same key are serialized, and a retry returns the first result, including its failure status and warnings, instead of posting twice. If a call was sent and no answer came back, the key locks and the bridge reports `outcome_unknown` until someone checks QuickBooks and clears it.
- **Dry run.** `dryRun: true` returns the exact QBXML without sending it.
- **Audit log.** Every call is logged to `audit\YYYY-MM.jsonl` in the data folder. For changes, the exact request and response XML are kept too.
- **No rollback exists in QuickBooks Desktop.** A call with several requests is not a transaction. The bridge defaults to `stopOnError` and warns when a multi-request call partly fails.

The bridge never handles a QuickBooks password, never edits a company file directly, and never terminates a QuickBooks process.

## Named operations

QBXML rejects elements that are out of order. For common requests the bridge holds the order, so the caller can send fields in any order and gets a clear error for an unknown field.

These order tables were written from the QBXML reference. Live testing covered the customer and accounting fixtures listed in [Status](#status); other field combinations remain unverified. A wrong order makes QuickBooks reject the request with a parse error before processing it. `qbd_query` and `qbd_write` do not depend on the tables.

## Limits

- Runs on the Windows computer that has QuickBooks installed, as the Windows user who approved the application. A grant does not carry over to another user, computer, application name or file path.
- QuickBooks opens one company file at a time. Calls are serialized. Switching companies closes one and opens the other.
- A company in `SingleUser` mode is locked to other users while the bridge has it open. `sessionIdleSeconds: 0` (the default) opens and closes around each call.
- The process bitness must match the QuickBooks request processor. Use `set QBD_BRIDGE_X86=1` before `qbd.cmd` for older 32-bit QuickBooks.
- Inbound requests are limited to about 2 MB of JSON. Large results are written to `exports\` in the data folder and summarized in the reply.
- QuickBooks pop-ups (updates, reminders, backup prompts) can block unattended access. The bridge reports a timeout; a person has to dismiss the dialog.

## Tests

```powershell
& "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1
```

This runs the base tests plus separate write-safety, authorization, CLI subprocess, and accounting-runner safeguard suites. They cover concurrent retries, failed-result replay, interrupted result persistence, approval verification, timeouts, exit codes, and worker cleanup. Authorization regressions use the production cleanup report's generic collection to cover Windows PowerShell 5.1 array-binding behavior. They also check that interrupted verification records its failure without overwriting a newer attempt or completed proof. Accounting-runner checks cover singleton response extraction, decimal amount comparisons, original-backup validation, and resume/cache guards. Base cases use nonexistent company and SDK paths; regression suites replace SDK/session code with stubs. No QuickBooks installation or company data is needed. The same suite runs on Windows in GitHub Actions for pushes and pull requests.

For an explicitly selected disposable company, the opt-in live smoke test requires a current unattended `readwrite` grant and QuickBooks closed. Replace these example values with the exact configured company key, file path, and company name:

```powershell
& "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-LiveTests.ps1 `
  -Company sandbox -ExpectedCompanyPath 'C:\QBD-Test\Test Company.qbw' `
  -ExpectedCompanyName 'Test Company' -OutputDirectory 'C:\QBD-Test-Evidence' `
  -AllowLiveWrites
```

It checks a fresh closed-company authorization proof, backs up the closed QBW (and TLG if present) before writing, and verifies customer add/update/readback plus successful and failed replays. One labeled synthetic customer remains; no accounting transaction is posted. The output directory must be outside Git and holds private backups, requests, responses, and `summary.json`. This test never terminates QuickBooks and is excluded from the offline suite and CI.

The separate [accounting transaction runner](docs/LIVE_ACCOUNTING_TESTS.md) exercises journals, invoices, customer payments, bills, bill payments by check, checks, and deposits in a disposable company. Its 25-step live suite passed with transaction readback, payment links, account balances, and an independent accrual Trial Balance. The guide includes opt-in usage, retained records, private evidence, and guarded resume behavior.

## License

MIT. See [LICENSE](LICENSE). Free to use, change and share; no warranty.

## Layout

| Path | Purpose |
| --- | --- |
| `qbd.cmd`, `qbd.ps1` | Command line entry point. |
| `QbdBridge/src/Session.ps1` | The only code that talks to QuickBooks. |
| `QbdBridge/src/Engine.ps1` | Policy, idempotency, audit, tools. |
| `QbdBridge/src/Qbxml.ps1`, `Operations.ps1` | JSON to QBXML and back; field-order tables. |
| `QbdBridge/src/Supervisor.ps1` | Worker process and timeout handling. |
| `QbdBridge/src/Mcp.ps1`, `Http.ps1` | Agent-facing servers. |
| `QbdBridge/src/Authorize.ps1` | Approval wizard, closed-QuickBooks proof, doctor. |
| `install/` | Scheduled task for the HTTP service. |
| `config/config.example.json` | Starter config. |
| `tools/` | Read-only diagnostics for QuickBooks approval dialogs and hidden process windows. |
