# Live accounting transaction tests

`tests/Run-LiveAccountingTests.ps1` posts seven accounting transactions to an explicitly selected disposable QuickBooks company and checks their saved records and ledger effects. It is separate from the customer-only `Run-LiveTests.ps1` suite and from the offline/CI tests.

On December 8, 2026, all **25 steps passed** in a dedicated test company on QuickBooks Enterprise 24 with QBXML 18.0. The seven posted transactions, their payment links, all six account balances, and the accrual Trial Balance matched the assertions below. A/R and A/P were zero, and the isolated report totals were **1,125 debit and 1,125 credit**. See the [README status](../README.md#status) for the separate customer-only validation and remaining limits.

The 77-check offline suite includes ten accounting-runner safeguard checks, covering singleton response extraction, decimal amount comparisons, original-backup integrity, unchanged arguments, cached responses, and refusal to resend uncertain writes. These checks use fixtures and do not contact QuickBooks.

Validation corrected two Windows PowerShell 5.1 compatibility issues in the test runner: extracting a single response as an array, and using `[Math]::Abs` for decimal magnitude comparisons. Both have focused regressions. Resuming after those validation failures reused any confirmed writes and their original keys; completed transactions were not posted again. The existing seven named accounting-add operations required no changes to their field-order tables for this fixture.

## Run

Use Windows PowerShell 5.1, an existing current unattended `readwrite` grant, and a closed QuickBooks application. The configured company path and name must match the supplied expected values. The test requires the company's active non-taxable `Non` sales-tax code and uses the company home currency.

```powershell
& "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-LiveAccountingTests.ps1 `
  -Company sandbox -ExpectedCompanyPath 'C:\QuickBooksTest\Sandbox.qbw' `
  -ExpectedCompanyName 'Sandbox' -OutputDirectory 'C:\PrivateEvidence\QBD' `
  -AllowLiveWrites
```

Before the first write, the runner repeats the closed-company authorization proof, makes a hash-verified closed-file copy of the QBW and its TLG if present, and reads the company identity. It checks that the configuration hash stays unchanged before every call. Each call uses the supervised CLI and completes with QuickBooks closed.

The run creates six accounts, one customer, one vendor, and one service item under unique short names. Their IDs, transaction IDs, date, arguments, responses, and checks are saved in a private run directory. All nine setup records and seven successful transactions remain in the company as test evidence. The deliberately unbalanced journal is expected to be rejected.

## Transactions and checks

Amounts below are in the company's home currency. Only the new isolated accounts participate in these assertions.

| Transaction | Entries and amount | Main assertions |
| --- | --- | --- |
| Funding journal | Debit Bank 1,000; credit Equity 1,000 | Saved debit/credit lines, account IDs, amounts, and successful idempotent replay |
| Invoice | A/R 100; Income 100 | One non-taxable service line, customer and A/R account, subtotal, date, and transaction ID |
| Customer payment | Bank 100; A/R reduced by 100 | Payment applied only to the test invoice, no unused payment, invoice paid with zero remaining balance |
| Vendor bill | Expense 40; A/P 40 | Vendor, expense and A/P accounts, original amount, and saved line |
| Bill payment by check | A/P reduced by 40; Bank reduced by 40 | Payment applied only to the test bill, correct bank/vendor, bill paid with no remaining balance |
| Check | Expense 10; Bank reduced by 10 | Correct bank, expense account, saved line, and amount |
| Deposit | Bank 25; Income 25 | Correct bank and income account, saved line, and deposit total |

The runner also performs an unsent journal dry run, then sends a journal with debits of 2 and credits of 1. It requires a real QuickBooks error with no created journal record. Replaying that rejected request must retain its error status and nonzero CLI exit code.

All seven successful transactions are queried by their saved transaction IDs with line items included. Account queries and an independent accrual Trial Balance must agree with these effects:

| Isolated account | Trial Balance debit | Trial Balance credit |
| --- | ---: | ---: |
| Bank | 1,075 | 0 |
| Expense | 50 | 0 |
| Income | 0 | 125 |
| Equity | 0 | 1,000 |
| A/R | 0 | 0 |
| A/P | 0 | 0 |
| **Total** | **1,125** | **1,125** |

A/R and A/P must query as zero even when the report omits zero rows. The report's debit/credit columns establish balance direction independently of the sign convention in `AccountRet.Balance`.

## Evidence and resume

`OutputDirectory` must be outside every Git checkout and must not pass through a junction or symbolic link. The private run directory contains the original backup, request and response files, stderr files, and `summary.json`. Its final `passed: true` requires every assertion and normal QuickBooks shutdown to pass. Keep this generated accounting data out of source control.

To continue a stopped run, supply its existing directory as `ResumeDirectory` with the same company identity and output root:

```powershell
& "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-LiveAccountingTests.ps1 `
  -Company sandbox -ExpectedCompanyPath 'C:\QuickBooksTest\Sandbox.qbw' `
  -ExpectedCompanyName 'Sandbox' -OutputDirectory 'C:\PrivateEvidence\QBD' `
  -ResumeDirectory 'C:\PrivateEvidence\QBD\qbd-accounting-<existing-run>' `
  -AllowLiveWrites
```

Resume preserves the original names, transaction date, configuration hash, and idempotency keys. It validates the original backup rather than replacing it with a copy of the modified company. Completed writes reuse their hash-checked saved responses; readback and balance queries run again. An exclusive run lock prevents simultaneous processes from using the same manifest.

An unexpected rejected, still-running, or uncertain write stops resume for investigation. The runner does not clear a journal claim or silently replace a failed request's key. Only an unchanged request with a recorded unsent/XML-parser failure may retry, and only when the bridge has already released its claim. Inspect private evidence and QuickBooks before deciding how to handle any other failure. A fresh isolated run is a separate set of records; it does not remove records from an earlier attempt.

## Scope

The seven transaction adds use the existing named operations; service-item setup uses `qbd_write`, and the combined transaction readback uses `qbd_query`. The checks exercise the fields shown above, not every optional field or accounting feature.

This runner does not test transaction modifications, credit memos, inventory, sales tax amounts, multicurrency, voids or deletes, concurrent live writes, or recovery after an interrupted live write. It does not connect to online banking, transmit payments, print checks, or email invoices. The recorded payments and checks are local bookkeeping entries in the disposable test file.
