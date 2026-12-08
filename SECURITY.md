# Security

QBD Bridge gives software the ability to change accounting records. Treat access to it like access to QuickBooks itself.

## What must never be committed

- Company files (`.qbw`, `.qbb`, `.tlg`, `.nd`) and backups.
- The data folder (`%LOCALAPPDATA%\QbdBridge` or `QBD_BRIDGE_HOME`): config with real paths, audit logs, request and response XML, exports, idempotency records, the HTTP token.
- QuickBooks passwords. The bridge does not use or store them, and no script here should.

`.gitignore` blocks the usual file types. The data folder lives outside the repository by default.

## Trust boundaries

- **Who can call the bridge.** The MCP server serves whoever starts it. The HTTP API listens on `127.0.0.1` only, requires a bearer token, and refuses requests with an `Origin` header. Any program running as the same Windows user can read the stored token, so the boundary is the Windows account.
- **What a caller can do.** Only what the config allows for each company: read, or read and write, with deletes off unless enabled. The config is the control an administrator owns. An agent cannot change it through the bridge.
- **What QuickBooks enforces.** A read-only company is connected with a read-only grant, and the bridge acts as the QuickBooks user picked during approval. Use a limited QuickBooks user for write access where possible.
- **Personal data.** `personalData` defaults to `NotNeeded`, so QuickBooks withholds fields such as Social Security numbers.

## Records

Every call is logged in `audit\YYYY-MM.jsonl`: time, Windows user, company, request names, status codes, idempotency key and a hash of the request. For calls that change data, the exact request and response XML are saved under `audit\payloads`. These files contain accounting data; protect the data folder accordingly.

## Reporting a problem

Report a vulnerability privately through this repository's **Security** tab ("Report a vulnerability"). Do not put details of a vulnerability in a public issue.

Never attach a company file, an audit log, an export or a config with real paths to an issue or pull request. Reduce the problem to a made-up example first.
