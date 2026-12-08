<#
.SYNOPSIS
Opt-in accounting transaction tests for an explicitly identified disposable company.

.DESCRIPTION
Creates isolated accounts, entities and a service item, then posts a funding journal,
invoice and receipt, bill and bill payment, check and deposit. These are bookkeeping
entries only: this script does not connect to a bank, print, email, or transmit money.
The seven transactions and their setup records remain as evidence. It never deletes
records, clears idempotency keys, restores a backup, or terminates QuickBooks.

Requires Windows PowerShell 5.1, current unattended read/write approval, QuickBooks
closed, and -AllowLiveWrites. A hash-verified closed-file backup is made before any
write. All calls go through the supervised CLI. Keep OutputDirectory outside Git;
its backups, request/response files, and summary.json contain company data.

ResumeDirectory resumes the same private run, preserving names and keys. Completed
writes reuse hash-checked saved responses; reads run again. Rejected or uncertain
writes stop for investigation. Only a documented unsent/XML-parser failure may be
retried unchanged, with its original key and no remaining journal claim. A resume
does not replace the original backup with a copy of the modified company.

.EXAMPLE
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-LiveAccountingTests.ps1 `
  -Company sandbox -ExpectedCompanyPath 'C:\Test\Test Company.qbw' `
  -ExpectedCompanyName 'Test Company' -OutputDirectory 'C:\PrivateEvidence\QBD' -AllowLiveWrites
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Company,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$ExpectedCompanyPath,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$ExpectedCompanyName,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$OutputDirectory,
    [string]$ResumeDirectory,
    [switch]$AllowLiveWrites
)
$ErrorActionPreference = 'Stop'
if (-not $AllowLiveWrites) { throw 'Live accounting tests are disabled. Supply -AllowLiveWrites only for the explicitly identified disposable company.' }
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this script with Windows PowerShell 5.1.' }
$repoRoot = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repoRoot 'QbdBridge\QbdBridge.psd1') -Force
$utf8 = New-Object Text.UTF8Encoding($false)

function Assert-Accounting { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Assert-QuickBooksClosed {
    Assert-Accounting ((Get-QbdQuickBooksProcesses).Count -eq 0) 'QuickBooks is running. Close it normally before continuing; this runner will not terminate it.'
}
function Get-PrivateDirectory {
    param([string]$Path)
    Assert-Accounting ([IO.Path]::IsPathRooted($Path)) 'Evidence paths must be absolute.'
    $full = [IO.Path]::GetFullPath($Path)
    $filesystemRoot = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $filesystemRoot.Length) { $full = $full.TrimEnd('\') }
    $ancestor = $full
    while ($ancestor) {
        Assert-Accounting (-not (Test-Path -LiteralPath (Join-Path $ancestor '.git'))) 'Accounting evidence must remain outside every Git checkout.'
        if (Test-Path -LiteralPath $ancestor) {
            $item = Get-Item -LiteralPath $ancestor -Force
            Assert-Accounting $item.PSIsContainer 'An evidence path or ancestor is not a directory.'
            Assert-Accounting (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) 'Evidence paths must not contain junctions or symbolic links.'
        }
        $ancestor = [IO.Path]::GetDirectoryName($ancestor)
    }
    return $full
}
function ConvertTo-AccountingMap {
    param($Value)
    if (Test-QbdMap $Value) {
        $map = [ordered]@{}
        foreach ($entry in (Get-QbdMapEntries $Value)) { $map[$entry.Key] = ConvertTo-AccountingMap $entry.Value }
        return $map
    }
    if (Test-QbdList $Value) {
        $items = New-Object 'System.Collections.Generic.List[object]'
        foreach ($item in $Value) { $items.Add((ConvertTo-AccountingMap $item)) }
        return ,$items.ToArray()
    }
    return $Value
}
function Write-AccountingJson {
    param([string]$Path, $Value)
    $temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporary, (ConvertTo-QbdJson $Value), $utf8)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
    }
    finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}
function Save-AccountingState { Write-AccountingJson $summaryPath $state }
function Assert-ConfigUnchanged {
    Assert-Accounting ((Get-FileHash -LiteralPath $config.configPath -Algorithm SHA256).Hash -ceq $state.configSha256) 'Configuration changed. Stop and review before another call.'
}
function Get-RunFile {
    param([string]$Name)
    Assert-Accounting ($Name -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') 'Evidence file name is invalid.'
    $path = Join-Path $runDirectory $Name
    if (Test-Path -LiteralPath $path) {
        Assert-Accounting (((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) 'Evidence files must not be symbolic links.'
    }
    return $path
}

Assert-Accounting ([IO.Path]::IsPathRooted($ExpectedCompanyPath) -and $ExpectedCompanyPath -match '\.qbw$') 'ExpectedCompanyPath must be an absolute .qbw path.'
$config = Get-QbdConfig
$companyConfig = Get-QbdCompany $config $Company
Assert-Accounting ([string]$companyConfig.path -ieq $ExpectedCompanyPath) 'Configured path does not exactly match ExpectedCompanyPath.'
Assert-Accounting ($companyConfig.access -eq 'readwrite') 'The company must be configured readwrite.'
Assert-Accounting (Test-Path -LiteralPath $ExpectedCompanyPath -PathType Leaf) 'The expected company file is missing.'
Assert-Accounting (Test-Path -LiteralPath $config.configPath -PathType Leaf) 'The config file cannot be located.'
Assert-Accounting ($config.requestTimeoutSeconds -gt 0 -and $config.requestTimeoutSeconds -le 3600) 'requestTimeoutSeconds must be between 1 and 3600.'
$enrollment = Get-QbdEnrollment $config $Company
Assert-Accounting (Test-QbdEnrollmentCurrent $config $companyConfig $enrollment) 'Current unattended authorization is required for this exact company.'
Assert-Accounting ([string]$enrollment.companyName -ceq $ExpectedCompanyName) 'Authorized company name does not match ExpectedCompanyName.'
Assert-QuickBooksClosed
$outputRoot = Get-PrivateDirectory $OutputDirectory
$currentConfigHash = (Get-FileHash -LiteralPath $config.configPath -Algorithm SHA256).Hash
if ($ResumeDirectory) {
    $runDirectory = Get-PrivateDirectory $ResumeDirectory
    Assert-Accounting ($runDirectory.StartsWith($outputRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) 'ResumeDirectory must be a child of OutputDirectory.'
    $runLock = [IO.File]::Open((Get-RunFile 'run.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $summaryPath = Get-RunFile 'summary.json'
    Assert-Accounting (Test-Path -LiteralPath $summaryPath -PathType Leaf) 'Resume summary is missing.'
    $state = ConvertTo-AccountingMap (ConvertFrom-QbdJson ([IO.File]::ReadAllText($summaryPath)))
    Assert-Accounting ($state.format -eq 'qbd-accounting-live-v1') 'Unsupported run manifest.'
    Assert-Accounting ($state.company -ceq $Company -and $state.expectedCompanyPath -ieq $ExpectedCompanyPath -and $state.expectedCompanyName -ceq $ExpectedCompanyName) 'Resume company identity does not match.'
    Assert-Accounting ($state.configSha256 -ceq $currentConfigHash) 'Resume config hash does not match.'
    foreach ($step in $state.steps.Values) {
        if ($step.isWrite -and $step.status -in @('running', 'uncertain', 'rejected')) {
            throw "Write step '$($step.name)' requires investigation. This runner will not resend it or clear its key."
        }
    }
    $state.passed = $false
    $state.resumedAt = (Get-Date).ToUniversalTime().ToString('o')
    $state.Remove('error')
    $state.Remove('failedAt')
}
else {
    $suffix = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
    $short = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $tag = 'QBA ' + $short
    $runDirectory = Join-Path $outputRoot ('qbd-accounting-' + $suffix)
    [void][IO.Directory]::CreateDirectory($runDirectory)
    $runLock = [IO.File]::Open((Get-RunFile 'run.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $summaryPath = Get-RunFile 'summary.json'
    $state = [ordered]@{
        format = 'qbd-accounting-live-v1'; runId = $suffix; startedAt = (Get-Date).ToUniversalTime().ToString('o'); passed = $false
        company = $Company; expectedCompanyPath = $ExpectedCompanyPath; expectedCompanyName = $ExpectedCompanyName
        configSha256 = $currentConfigHash; txnDate = (Get-Date).ToString('yyyy-MM-dd'); refPrefix = ('QA' + $short.Substring(0, 6))
        names = [ordered]@{ bank = "$tag Bank"; income = "$tag Income"; expense = "$tag Expense"; equity = "$tag Equity"; receivable = "$tag AR"; payable = "$tag AP"; customer = "$tag Customer"; vendor = "$tag Vendor"; item = "$tag Service" }
        backup = $null; steps = [ordered]@{}; transactions = [ordered]@{}; balanceChecks = [ordered]@{}
        note = 'Seven synthetic bookkeeping transactions and their setup records are retained. No bank connection, payment transmission, printing, email, void, or deletion is performed.'
    }
}
Save-AccountingState

function Get-EffectiveResult { param($Result) if (Get-QbdProp $Result 'replayed' $false) { return $Result.original }; return $Result }
function Get-OneRecord {
    param($Result, [string]$RetName, [string]$RequestId = '')
    $core = Get-EffectiveResult $Result
    # Keep a single JSON response as an array on Windows PowerShell 5.1.
    $responses = @(if ($RequestId) { $core.responses | Where-Object { $_.requestID -ceq $RequestId } } else { $core.responses })
    Assert-Accounting ($responses.Count -eq 1 -and $responses[0].statusSeverity -ne 'Error') "Expected one successful $RetName response."
    $records = @(Get-QbdProp $responses[0].data $RetName)
    Assert-Accounting ($records.Count -eq 1 -and $null -ne $records[0]) "Expected one $RetName record."
    return $records[0]
}
function Get-Money {
    param($Value)
    $amount = [decimal]0
    $text = [string]$Value
    Assert-Accounting (-not [string]::IsNullOrWhiteSpace($text)) 'An expected amount is missing.'
    Assert-Accounting ([decimal]::TryParse($text, [Globalization.NumberStyles]::Currency, [Globalization.CultureInfo]::GetCultureInfo('en-US'), [ref]$amount)) "Invalid monetary value '$text'."
    return $amount
}
function Assert-Money {
    param($Actual, [decimal]$Expected, [string]$Label, [switch]$Magnitude)
    $amount = Get-Money $Actual
    if ($Magnitude) { $amount = [Math]::Abs($amount) }
    Assert-Accounting ($amount -eq $Expected) "$Label does not equal $Expected."
}
function Assert-Ref { param($Reference, [string]$ListId, [string]$Label) Assert-Accounting ([string]$Reference.ListID -ceq $ListId) "$Label points at the wrong record." }
function New-Ref { param([string]$ListId) return [ordered]@{ ListID = $ListId } }
function New-WriteArguments {
    param([string]$Step, [string]$Operation, $Data)
    return [ordered]@{ company = $Company; operation = $Operation; data = $Data; idempotencyKey = ('qbd-accounting-' + $state.runId + '-' + $Step) }
}

function Invoke-AccountingCli {
    param([string]$Step, [string]$Tool, $Arguments, [switch]$ExpectFailure)
    Assert-ConfigUnchanged
    Assert-QuickBooksClosed
    $json = ConvertTo-QbdJson $Arguments
    $requestHash = Get-QbdSha256 ($Tool + "`n" + $json)
    $key = [string](Get-QbdProp $Arguments 'idempotencyKey' '')
    $isWrite = $key.Length -gt 0 -and -not (Get-QbdProp $Arguments 'dryRun' $false)
    $previous = if ($state.steps.Contains($Step)) { $state.steps[$Step] } else { $null }
    if ($previous) {
        Assert-Accounting ($previous.requestSha256 -ceq $requestHash -and $previous.expectedFailure -eq [bool]$ExpectFailure) "Arguments changed for step '$Step'; do not alter a resumed run."
        if ($isWrite -and $previous.status -eq 'completed') {
            $cachedPath = Get-RunFile $previous.responseFile
            Assert-Accounting ((Get-FileHash -LiteralPath $cachedPath -Algorithm SHA256).Hash -ceq $previous.responseSha256) "Saved response changed for '$Step'."
            $cached = ConvertFrom-QbdJson ([IO.File]::ReadAllText($cachedPath))
            Assert-Accounting ([bool](Get-QbdProp $cached 'ok' $false) -eq (-not [bool]$ExpectFailure)) "Saved result status changed for '$Step'."
            Write-Host ("Reusing confirmed write: " + $Step)
            return $cached
        }
        if ($isWrite) {
            Assert-Accounting ($previous.status -eq 'unsent') "Write '$Step' was not confirmed safe to retry."
            Assert-Accounting ($null -eq (Get-QbdIdempotencyRecord $config $Company $key)) "Write '$Step' still has an idempotency claim. Inspect it; do not clear it automatically."
        }
    }
    $attempt = if ($previous) { [int]$previous.attempt + 1 } else { 1 }
    $stem = $Step + '-' + $attempt.ToString('00')
    $argumentsName = $stem + '.arguments.json'
    $responseName = $stem + '.response.json'
    $stderrName = $stem + '.stderr.txt'
    $argumentsPath = Get-RunFile $argumentsName
    Write-AccountingJson $argumentsPath $Arguments
    $entry = [ordered]@{ name = $Step; tool = $Tool; isWrite = $isWrite; expectedFailure = [bool]$ExpectFailure; idempotencyKey = $key; requestSha256 = $requestHash; attempt = $attempt; status = 'running'; argumentsFile = $argumentsName; startedAt = (Get-Date).ToUniversalTime().ToString('o') }
    $state.steps[$Step] = $entry
    Save-AccountingState
    $start = New-Object Diagnostics.ProcessStartInfo
    $psFolder = if ($env:QBD_BRIDGE_X86 -eq '1') { 'SysWOW64' } else { 'System32' }
    $start.FileName = Join-Path $env:SystemRoot ($psFolder + '\WindowsPowerShell\v1.0\powershell.exe')
    $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $repoRoot 'qbd.ps1') + '" call -Tool ' + $Tool + ' -ArgumentsFile "' + $argumentsPath + '"'
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $start.EnvironmentVariables['QBD_BRIDGE_HOME'] = [string]$config.home
    $process = $null
    try {
        Write-Host ("Running: " + $Step)
        $process = [Diagnostics.Process]::Start($start)
        $entry.processId = $process.Id
        Save-AccountingState
        $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync()
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $outerSeconds = [int]$config.requestTimeoutSeconds + [Math]::Min(120, [int]$config.requestTimeoutSeconds) + 30
        if (-not $process.WaitForExit($outerSeconds * 1000)) { throw "CLI process $($process.Id) exceeded its supervised deadline; outcome is unknown. No process was terminated." }
        $entry.exitCode = $process.ExitCode; $entry.durationMs = $timer.ElapsedMilliseconds
        $entry.responseFile = $responseName; $entry.stderrFile = $stderrName
        [IO.File]::WriteAllText((Get-RunFile $responseName), $stdout.Result, $utf8)
        [IO.File]::WriteAllText((Get-RunFile $stderrName), $stderr.Result, $utf8)
        $entry.responseSha256 = (Get-FileHash -LiteralPath (Get-RunFile $responseName) -Algorithm SHA256).Hash
        $result = ConvertFrom-QbdJson $stdout.Result.Trim()
        Assert-Accounting ($null -ne $result) "$Step returned no JSON result."
        $entry.ok = [bool](Get-QbdProp $result 'ok' $false)
        $errorObject = Get-QbdProp $result 'error'
        $entry.error = $errorObject
        $isUnknown = (Get-QbdProp $errorObject 'code' '') -in @('outcome_unknown', 'timeout', 'worker_exited', 'invalid_response', 'invalid_json')
        if ($isWrite -and $isUnknown) { $entry.status = 'uncertain'; Save-AccountingState; throw "$Step has an unknown outcome. Inspect QuickBooks and the journal before any further writes." }
        $expected = if ($ExpectFailure) { -not $entry.ok -and $process.ExitCode -ne 0 } else { $entry.ok -and $process.ExitCode -eq 0 }
        if (-not $expected) {
            $unsent = (Get-QbdProp $errorObject 'hresult' '') -eq '0x80040400' -or (Get-QbdProp $errorObject 'code' '') -in @('company_file_missing', 'interop_missing')
            $entry.status = if ($isWrite -and $unsent) { 'unsent' } else { 'rejected' }
            Save-AccountingState
            throw "$Step failed; inspect its saved result. Confirmed completed writes will not be repeated."
        }
        $entry.status = 'completed'; $entry.completedAt = (Get-Date).ToUniversalTime().ToString('o')
        Save-AccountingState
        Assert-QuickBooksClosed
        return $result
    }
    catch {
        if ($entry.status -eq 'running') { $entry.status = if ($isWrite -and $null -ne $process) { 'uncertain' } else { 'unsent' }; Save-AccountingState }
        throw
    }
    finally { if ($null -ne $process) { $process.Dispose() } }
}

function Save-OriginalBackup {
    $backupDirectory = Join-Path $runDirectory 'backup'
    if ($state.backup) {
        Assert-Accounting (Test-Path -LiteralPath $backupDirectory -PathType Container) 'Original backup directory is missing.'
        [void](Get-PrivateDirectory $backupDirectory)
        $expectedBackupName = [IO.Path]::GetFileName($ExpectedCompanyPath)
        Assert-Accounting (@($state.backup.files).Count -ge 1 -and @($state.backup.files).Count -le 2) 'Original backup inventory is empty or invalid.'
        Assert-Accounting (@($state.backup.files | Where-Object { $_.name -ceq $expectedBackupName }).Count -eq 1) 'Original company backup is missing from its inventory.'
        Assert-Accounting (@($state.backup.files.name | Select-Object -Unique).Count -eq @($state.backup.files).Count) 'Original backup inventory contains duplicate file names.'
        foreach ($file in $state.backup.files) {
            Assert-Accounting ([IO.Path]::GetFileName([string]$file.name) -ceq $file.name) 'Backup file name is invalid.'
            Assert-Accounting ($file.name -ceq $expectedBackupName -or $file.name -ceq ($expectedBackupName + '.TLG')) 'Original backup inventory contains an unexpected file.'
            $path = Join-Path $backupDirectory $file.name
            Assert-Accounting (((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) 'Backup file must not be a link.'
            Assert-Accounting ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ceq $file.sha256) 'Original backup hash changed.'
        }
        return
    }
    Assert-Accounting (@($state.steps.Values | Where-Object { $_.isWrite }).Count -eq 0) 'Writes exist without an original backup; stop and investigate.'
    [void][IO.Directory]::CreateDirectory($backupDirectory)
    $files = New-Object 'System.Collections.Generic.List[object]'
    Enter-QbdLock $config
    try {
        Assert-ConfigUnchanged; Assert-QuickBooksClosed
        foreach ($sourcePath in @($ExpectedCompanyPath, ($ExpectedCompanyPath + '.TLG'))) {
            if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
                Assert-Accounting ($sourcePath -ne $ExpectedCompanyPath) 'Company file disappeared before backup.'
                continue
            }
            $source = [IO.File]::Open($sourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            try {
                $destinationPath = Join-Path $backupDirectory ([IO.Path]::GetFileName($sourcePath))
                $destination = [IO.File]::Open($destinationPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { $source.CopyTo($destination); $destination.Flush($true) } finally { $destination.Dispose() }
                $source.Position = 0
                $sha = [Security.Cryptography.SHA256]::Create()
                try { $sourceHash = ([BitConverter]::ToString($sha.ComputeHash($source))).Replace('-', '') } finally { $sha.Dispose() }
                $copyHash = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash
                Assert-Accounting ($sourceHash -ceq $copyHash) 'Backup hash does not match its closed source.'
                $files.Add([ordered]@{ name = [IO.Path]::GetFileName($destinationPath); sha256 = $copyHash; bytes = $source.Length })
            }
            finally { $source.Dispose() }
        }
        Assert-QuickBooksClosed
        $state.backup = [ordered]@{ createdAt = (Get-Date).ToUniversalTime().ToString('o'); type = 'closed-file copy'; files = $files.ToArray() }
        Save-AccountingState
    }
    finally { Exit-QbdLock }
}

try {
    $proof = Invoke-AccountingCli '01-verify' 'qbd_authorization' ([ordered]@{ company = $Company; action = 'verify' })
    Assert-Accounting ($proof.authorized -and $proof.coldProofFromClosed -and $proof.companyName -ceq $ExpectedCompanyName -and $proof.path -ieq $ExpectedCompanyPath) 'Fresh authorization proof does not match the exact closed company.'
    Save-OriginalBackup
    $preflight = Invoke-AccountingCli '02-identity-tax' 'qbd_query' ([ordered]@{ company = $Company; requests = @(
        [ordered]@{ type = 'CompanyQueryRq'; requestID = 'company'; body = [ordered]@{} },
        [ordered]@{ type = 'SalesTaxCodeQueryRq'; requestID = 'tax'; body = [ordered]@{} }
    ) })
    Assert-Accounting ((Get-OneRecord $preflight 'CompanyRet' 'company').CompanyName -ceq $ExpectedCompanyName) 'Company identity changed. No test write will be sent.'
    $taxResponse = @($preflight.responses | Where-Object { $_.requestID -ceq 'tax' })
    Assert-Accounting ($taxResponse.Count -eq 1) 'Expected one sales-tax-code response.'
    $nonTaxable = @($taxResponse[0].data.SalesTaxCodeRet | Where-Object { $_.IsTaxable -eq 'false' -and $_.IsActive -ne 'false' -and $_.Name -ceq 'Non' })
    Assert-Accounting ($nonTaxable.Count -eq 1) 'Expected the active non-taxable Non code. Inspect company preferences before continuing.'
    $nonTaxRef = New-Ref ([string]$nonTaxable[0].ListID)

    $accountTypes = [ordered]@{ bank = 'Bank'; income = 'Income'; expense = 'Expense'; equity = 'Equity'; receivable = 'AccountsReceivable'; payable = 'AccountsPayable' }
    $accounts = [ordered]@{}
    foreach ($kind in $accountTypes.Keys) {
        $accountArguments = New-WriteArguments ('account-' + $kind) 'account.add' ([ordered]@{ Name = $state.names[$kind]; AccountType = $accountTypes[$kind]; Desc = 'Isolated QBD Bridge accounting test account' })
        $record = Get-OneRecord (Invoke-AccountingCli ('03-account-' + $kind) 'qbd_operation' $accountArguments) 'AccountRet'
        Assert-Accounting ($record.Name -ceq $state.names[$kind] -and $record.AccountType -ceq $accountTypes[$kind] -and -not [string]::IsNullOrWhiteSpace($record.ListID)) "Wrong $kind account created."
        if ($null -ne (Get-QbdProp $record 'Balance')) { Assert-Money $record.Balance 0 ('Initial ' + $kind + ' balance') }
        $accounts[$kind] = [string]$record.ListID
    }
    $customer = Get-OneRecord (Invoke-AccountingCli '04-customer' 'qbd_operation' (New-WriteArguments 'customer' 'customer.add' ([ordered]@{ Name = $state.names.customer; SalesTaxCodeRef = $nonTaxRef; Notes = 'Synthetic accounting test customer' }))) 'CustomerRet'
    $vendor = Get-OneRecord (Invoke-AccountingCli '05-vendor' 'qbd_operation' (New-WriteArguments 'vendor' 'vendor.add' ([ordered]@{ Name = $state.names.vendor; IsVendorEligibleFor1099 = $false; Notes = 'Synthetic accounting test vendor' }))) 'VendorRet'
    Assert-Accounting ($customer.Name -ceq $state.names.customer -and $vendor.Name -ceq $state.names.vendor -and -not [string]::IsNullOrWhiteSpace($customer.ListID) -and -not [string]::IsNullOrWhiteSpace($vendor.ListID)) 'Synthetic entity names or IDs do not match.'
    $itemArguments = [ordered]@{ company = $Company; idempotencyKey = ('qbd-accounting-' + $state.runId + '-item'); requests = @([ordered]@{
        type = 'ItemServiceAddRq'; requestID = 'service'; body = [ordered]@{ ItemServiceAdd = [ordered]@{
            Name = $state.names.item; SalesTaxCodeRef = $nonTaxRef
            SalesOrPurchase = [ordered]@{ Desc = 'Synthetic accounting test service'; Price = '100.00'; AccountRef = (New-Ref $accounts.income) }
        } }
    }) }
    $item = Get-OneRecord (Invoke-AccountingCli '06-service-item' 'qbd_write' $itemArguments) 'ItemServiceRet'
    Assert-Accounting ($item.Name -ceq $state.names.item -and -not [string]::IsNullOrWhiteSpace($item.ListID)) 'Synthetic service item name or ID does not match.'
    $bankRef = New-Ref $accounts.bank; $incomeRef = New-Ref $accounts.income; $expenseRef = New-Ref $accounts.expense
    $equityRef = New-Ref $accounts.equity; $arRef = New-Ref $accounts.receivable; $apRef = New-Ref $accounts.payable
    $customerRef = New-Ref ([string]$customer.ListID); $vendorRef = New-Ref ([string]$vendor.ListID); $itemRef = New-Ref ([string]$item.ListID)
    $memo = 'QBD Bridge accounting smoke ' + $state.runId
    $date = $state.txnDate
    $fundingData = [ordered]@{ TxnDate = $date; RefNumber = ($state.refPrefix + 'JE'); JournalDebitLine = @([ordered]@{ AccountRef = $bankRef; Amount = '1000.00'; Memo = $memo }); JournalCreditLine = @([ordered]@{ AccountRef = $equityRef; Amount = '1000.00'; Memo = $memo }) }
    $fundingArgs = New-WriteArguments 'funding' 'journal_entry.add' $fundingData
    $fundingDry = [ordered]@{}
    foreach ($key in $fundingArgs.Keys) { $fundingDry[$key] = $fundingArgs[$key] }
    $fundingDry.dryRun = $true
    $dryResult = Invoke-AccountingCli '07-journal-dry-run' 'qbd_operation' $fundingDry
    Assert-Accounting ($dryResult.dryRun -and $dryResult.kind -eq 'write') 'Journal dry run was not reported as unsent.'
    $journal = Get-OneRecord (Invoke-AccountingCli '08-funding-journal' 'qbd_operation' $fundingArgs) 'JournalEntryRet'
    $journalReplay = Invoke-AccountingCli '09-journal-replay' 'qbd_operation' $fundingArgs
    Assert-Accounting ($journalReplay.replayed -and (Get-OneRecord $journalReplay 'JournalEntryRet').TxnID -ceq $journal.TxnID) 'Journal replay did not preserve its original transaction.'
    $invoice = Get-OneRecord (Invoke-AccountingCli '10-invoice' 'qbd_operation' (New-WriteArguments 'invoice' 'invoice.add' ([ordered]@{
        CustomerRef = $customerRef; ARAccountRef = $arRef; TxnDate = $date; RefNumber = ($state.refPrefix + 'IN'); Memo = $memo
        IsToBePrinted = $false; IsToBeEmailed = $false; CustomerSalesTaxCodeRef = $nonTaxRef
        InvoiceLineAdd = @([ordered]@{ ItemRef = $itemRef; Desc = $memo; Quantity = '1'; Rate = '100.00'; SalesTaxCodeRef = $nonTaxRef })
    }))) 'InvoiceRet'
    $receipt = Get-OneRecord (Invoke-AccountingCli '11-receive-payment' 'qbd_operation' (New-WriteArguments 'receipt' 'receive_payment.add' ([ordered]@{
        CustomerRef = $customerRef; ARAccountRef = $arRef; TxnDate = $date; RefNumber = ($state.refPrefix + 'RP'); TotalAmount = '100.00'; Memo = $memo; DepositToAccountRef = $bankRef
        AppliedToTxnAdd = @([ordered]@{ TxnID = [string]$invoice.TxnID; PaymentAmount = '100.00' })
    }))) 'ReceivePaymentRet'
    $bill = Get-OneRecord (Invoke-AccountingCli '12-bill' 'qbd_operation' (New-WriteArguments 'bill' 'bill.add' ([ordered]@{
        VendorRef = $vendorRef; APAccountRef = $apRef; TxnDate = $date; DueDate = $date; RefNumber = ($state.refPrefix + 'BL'); Memo = $memo
        ExpenseLineAdd = @([ordered]@{ AccountRef = $expenseRef; Amount = '40.00'; Memo = $memo })
    }))) 'BillRet'
    $billPayment = Get-OneRecord (Invoke-AccountingCli '13-bill-payment' 'qbd_operation' (New-WriteArguments 'bill-payment' 'bill_payment_check.add' ([ordered]@{
        PayeeEntityRef = $vendorRef; APAccountRef = $apRef; TxnDate = $date; BankAccountRef = $bankRef; RefNumber = ($state.refPrefix + 'BP'); Memo = $memo
        AppliedToTxnAdd = @([ordered]@{ TxnID = [string]$bill.TxnID; PaymentAmount = '40.00' })
    }))) 'BillPaymentCheckRet'
    $check = Get-OneRecord (Invoke-AccountingCli '14-check' 'qbd_operation' (New-WriteArguments 'check' 'check.add' ([ordered]@{
        AccountRef = $bankRef; PayeeEntityRef = $vendorRef; RefNumber = ($state.refPrefix + 'CK'); TxnDate = $date; Memo = $memo; IsToBePrinted = $false
        ExpenseLineAdd = @([ordered]@{ AccountRef = $expenseRef; Amount = '10.00'; Memo = $memo })
    }))) 'CheckRet'
    $deposit = Get-OneRecord (Invoke-AccountingCli '15-deposit' 'qbd_operation' (New-WriteArguments 'deposit' 'deposit.add' ([ordered]@{
        TxnDate = $date; DepositToAccountRef = $bankRef; Memo = $memo
        DepositLineAdd = @([ordered]@{ AccountRef = $incomeRef; Memo = $memo; Amount = '25.00' })
    }))) 'DepositRet'
    $transactionRecords = [ordered]@{ journal = $journal; invoice = $invoice; receipt = $receipt; bill = $bill; billPayment = $billPayment; check = $check; deposit = $deposit }
    foreach ($key in $transactionRecords.Keys) {
        Assert-Accounting (-not [string]::IsNullOrWhiteSpace([string]$transactionRecords[$key].TxnID)) "Missing transaction ID for $key."
        $state.transactions[$key] = [string]$transactionRecords[$key].TxnID
    }
    Save-AccountingState

    $unbalancedArgs = New-WriteArguments 'unbalanced' 'journal_entry.add' ([ordered]@{
        TxnDate = $date; RefNumber = ($state.refPrefix + 'XX')
        JournalDebitLine = @([ordered]@{ AccountRef = $bankRef; Amount = '2.00'; Memo = 'Intentionally invalid accounting test' })
        JournalCreditLine = @([ordered]@{ AccountRef = $equityRef; Amount = '1.00'; Memo = 'Intentionally invalid accounting test' })
    })
    $invalid = Invoke-AccountingCli '16-unbalanced-failure' 'qbd_operation' $unbalancedArgs -ExpectFailure
    Assert-Accounting (@($invalid.responses).Count -eq 1 -and $invalid.responses[0].statusSeverity -eq 'Error' -and $null -eq (Get-QbdProp $invalid.responses[0].data 'JournalEntryRet')) 'Unbalanced journal did not produce a confirmed QuickBooks rejection.'
    $invalidReplay = Invoke-AccountingCli '17-unbalanced-replay' 'qbd_operation' $unbalancedArgs -ExpectFailure
    Assert-Accounting ($invalidReplay.replayed -and -not $invalidReplay.original.ok -and $invalidReplay.original.responses[0].statusCode -eq $invalid.responses[0].statusCode) 'Failed journal replay did not preserve the original QuickBooks error.'

    $queryOperations = [ordered]@{ journal = 'journal_entry.query'; invoice = 'invoice.query'; receipt = 'receive_payment.query'; bill = 'bill.query'; billPayment = 'bill_payment_check.query'; check = 'check.query'; deposit = 'deposit.query' }
    $queries = New-Object 'System.Collections.Generic.List[object]'
    foreach ($key in $queryOperations.Keys) { $queries.Add((New-QbdOperationRequest $queryOperations[$key] ([ordered]@{ TxnID = $state.transactions[$key]; IncludeLineItems = $true }) $key)) }
    $readBack = Invoke-AccountingCli '18-transaction-readback' 'qbd_query' ([ordered]@{ company = $Company; requests = $queries.ToArray() })
    $retNames = [ordered]@{ journal = 'JournalEntryRet'; invoice = 'InvoiceRet'; receipt = 'ReceivePaymentRet'; bill = 'BillRet'; billPayment = 'BillPaymentCheckRet'; check = 'CheckRet'; deposit = 'DepositRet' }
    $saved = [ordered]@{}
    foreach ($key in $retNames.Keys) {
        $saved[$key] = Get-OneRecord $readBack $retNames[$key] $key
        Assert-Accounting ($saved[$key].TxnID -ceq $state.transactions[$key] -and $saved[$key].TxnDate -ceq $date) "Readback identity/date failed for $key."
    }
    $debits = @($saved.journal.JournalDebitLine); $credits = @($saved.journal.JournalCreditLine)
    Assert-Accounting ($debits.Count -eq 1 -and $credits.Count -eq 1) 'Journal did not contain exactly one debit and one credit.'
    Assert-Ref $debits[0].AccountRef $accounts.bank 'Journal debit'; Assert-Money $debits[0].Amount 1000 'Journal debit amount'
    Assert-Ref $credits[0].AccountRef $accounts.equity 'Journal credit'; Assert-Money $credits[0].Amount 1000 'Journal credit amount'
    Assert-Ref $saved.invoice.CustomerRef $customer.ListID 'Invoice customer'; Assert-Ref $saved.invoice.ARAccountRef $accounts.receivable 'Invoice A/R'
    Assert-Money $saved.invoice.Subtotal 100 'Invoice subtotal'; Assert-Money $saved.invoice.BalanceRemaining 0 'Invoice remaining balance'
    Assert-Accounting ($saved.invoice.IsPaid -eq 'true') 'Invoice is not paid.'
    $invoiceLines = @($saved.invoice.InvoiceLineRet)
    Assert-Accounting ($invoiceLines.Count -eq 1) 'Expected one invoice line.'
    Assert-Ref $invoiceLines[0].ItemRef $item.ListID 'Invoice item'; Assert-Money $invoiceLines[0].Amount 100 'Invoice line amount'
    Assert-Ref $saved.receipt.CustomerRef $customer.ListID 'Receipt customer'; Assert-Ref $saved.receipt.DepositToAccountRef $accounts.bank 'Receipt bank'
    Assert-Money $saved.receipt.TotalAmount 100 'Customer payment'; Assert-Money $saved.receipt.UnusedPayment 0 'Unused customer payment'
    $receiptLinks = @($saved.receipt.AppliedToTxnRet)
    Assert-Accounting ($receiptLinks.Count -eq 1 -and $receiptLinks[0].TxnID -ceq $invoice.TxnID) 'Customer payment was not applied only to the test invoice.'
    Assert-Money $receiptLinks[0].Amount 100 'Applied invoice payment'; Assert-Money $receiptLinks[0].BalanceRemaining 0 'Linked invoice balance'
    Assert-Ref $saved.bill.VendorRef $vendor.ListID 'Bill vendor'; Assert-Ref $saved.bill.APAccountRef $accounts.payable 'Bill A/P'
    Assert-Money $saved.bill.AmountDue 40 'Bill original amount'; Assert-Accounting ($saved.bill.IsPaid -eq 'true') 'Bill is not paid.'
    if ($null -ne (Get-QbdProp $saved.bill 'OpenAmount')) { Assert-Money $saved.bill.OpenAmount 0 'Bill open amount' }
    $billLines = @($saved.bill.ExpenseLineRet)
    Assert-Accounting ($billLines.Count -eq 1) 'Expected one bill expense line.'
    Assert-Ref $billLines[0].AccountRef $accounts.expense 'Bill expense'; Assert-Money $billLines[0].Amount 40 'Bill expense amount'
    Assert-Ref $saved.billPayment.PayeeEntityRef $vendor.ListID 'Bill payment vendor'; Assert-Ref $saved.billPayment.BankAccountRef $accounts.bank 'Bill payment bank'
    Assert-Money $saved.billPayment.Amount 40 'Bill payment amount'
    $billLinks = @($saved.billPayment.AppliedToTxnRet)
    Assert-Accounting ($billLinks.Count -eq 1 -and $billLinks[0].TxnID -ceq $bill.TxnID) 'Bill payment was not applied only to the test bill.'
    Assert-Money $billLinks[0].Amount 40 'Applied bill payment'; Assert-Money $billLinks[0].BalanceRemaining 0 'Linked bill balance'
    Assert-Ref $saved.check.AccountRef $accounts.bank 'Check bank'; Assert-Money $saved.check.Amount 10 'Check amount'
    $checkLines = @($saved.check.ExpenseLineRet)
    Assert-Accounting ($checkLines.Count -eq 1) 'Expected one check expense line.'
    Assert-Ref $checkLines[0].AccountRef $accounts.expense 'Check expense'; Assert-Money $checkLines[0].Amount 10 'Check expense amount'
    Assert-Ref $saved.deposit.DepositToAccountRef $accounts.bank 'Deposit bank'; Assert-Money $saved.deposit.DepositTotal 25 'Deposit total'
    $depositLines = @($saved.deposit.DepositLineRet)
    Assert-Accounting ($depositLines.Count -eq 1) 'Expected one deposit line.'
    Assert-Ref $depositLines[0].AccountRef $accounts.income 'Deposit income'; Assert-Money $depositLines[0].Amount 25 'Deposit income amount'

    $balances = Invoke-AccountingCli '19-account-balances' 'qbd_operation' ([ordered]@{ company = $Company; operation = 'account.query'; data = [ordered]@{ ListID = @($accounts.Values) } })
    Assert-Accounting (@($balances.responses).Count -eq 1) 'Expected one account query response.'
    $balanceRecords = @($balances.responses[0].data.AccountRet)
    Assert-Accounting ($balanceRecords.Count -eq 6) 'Expected exactly six isolated accounts.'
    $expectedMagnitudes = [ordered]@{ bank = 1075; income = 125; expense = 50; equity = 1000; receivable = 0; payable = 0 }
    foreach ($kind in $accountTypes.Keys) {
        $rows = @($balanceRecords | Where-Object { $_.ListID -ceq $accounts[$kind] })
        Assert-Accounting ($rows.Count -eq 1 -and $rows[0].Name -ceq $state.names[$kind] -and $rows[0].AccountType -ceq $accountTypes[$kind]) "Account readback identity failed for $kind."
        $actual = Get-Money $rows[0].Balance
        if ($kind -in @('income', 'expense', 'equity')) { Assert-Money $actual $expectedMagnitudes[$kind] ($kind + ' balance magnitude') -Magnitude }
        else { Assert-Money $actual $expectedMagnitudes[$kind] ($kind + ' balance') }
        $state.balanceChecks[$kind] = [ordered]@{ accountListID = $accounts[$kind]; accountBalance = $actual; expectedMagnitude = $expectedMagnitudes[$kind] }
    }
    $trial = Invoke-AccountingCli '20-trial-balance' 'qbd_operation' ([ordered]@{ company = $Company; operation = 'report.general_summary'; data = [ordered]@{
        GeneralSummaryReportType = 'TrialBalance'; ReportPeriod = [ordered]@{ FromReportDate = $date; ToReportDate = $date }; ReportBasis = 'Accrual'
    } })
    Assert-Accounting (@($trial.responses).Count -eq 1 -and $null -ne $trial.responses[0].report) 'Expected a Trial Balance report.'
    $report = $trial.responses[0].report
    $debitColumns = @($report.columns | Where-Object { [string]$_ -match '(?i)\bDebit\b' })
    $creditColumns = @($report.columns | Where-Object { [string]$_ -match '(?i)\bCredit\b' })
    Assert-Accounting ($debitColumns.Count -eq 1 -and $creditColumns.Count -eq 1) 'Trial Balance must have one debit and one credit column.'
    $expectedDebits = @{ bank = 1075; income = 0; expense = 50; equity = 0; receivable = 0; payable = 0 }
    $expectedCredits = @{ bank = 0; income = 125; expense = 0; equity = 1000; receivable = 0; payable = 0 }
    $totalDebit = [decimal]0; $totalCredit = [decimal]0
    foreach ($kind in $accountTypes.Keys) {
        $rows = @($report.rows | Where-Object {
            $label = [string]$_.label
            if ([string]::IsNullOrWhiteSpace($label)) { $label = [string](Get-QbdProp $_.cells ([string]$report.columns[0]) '') }
            $_.rowType -eq 'DataRow' -and $label.Contains([string]$state.names[$kind])
        })
        if ($rows.Count -eq 0 -and $expectedMagnitudes[$kind] -eq 0) {
            $debit = [decimal]0; $credit = [decimal]0
        }
        else {
            Assert-Accounting ($rows.Count -eq 1) "Trial Balance row is missing or ambiguous for $kind."
            $debitText = [string](Get-QbdProp $rows[0].cells ([string]$debitColumns[0]) '')
            $creditText = [string](Get-QbdProp $rows[0].cells ([string]$creditColumns[0]) '')
            $debit = if ([string]::IsNullOrWhiteSpace($debitText)) { [decimal]0 } else { Get-Money $debitText }
            $credit = if ([string]::IsNullOrWhiteSpace($creditText)) { [decimal]0 } else { Get-Money $creditText }
        }
        Assert-Money $debit $expectedDebits[$kind] ($kind + ' report debit'); Assert-Money $credit $expectedCredits[$kind] ($kind + ' report credit')
        $state.balanceChecks[$kind].reportDebit = $debit; $state.balanceChecks[$kind].reportCredit = $credit
        $totalDebit += $debit; $totalCredit += $credit
    }
    Assert-Accounting ($totalDebit -eq 1125 -and $totalCredit -eq 1125) 'Isolated Trial Balance does not balance at 1125.00 per side.'
    Assert-ConfigUnchanged; Assert-QuickBooksClosed
    $state.passed = $true; $state.completedAt = (Get-Date).ToUniversalTime().ToString('o')
    $state.trialBalanceTotals = [ordered]@{ debit = $totalDebit; credit = $totalCredit }
    Save-AccountingState
    Write-Output (ConvertTo-QbdJson ([ordered]@{ passed = $true; evidence = $summaryPath; stepCount = $state.steps.Count; transactionCount = $state.transactions.Count; trialBalanceTotals = $state.trialBalanceTotals; retainedRecords = $state.names }))
}
catch {
    $state.passed = $false; $state.failedAt = (Get-Date).ToUniversalTime().ToString('o'); $state.error = $_.Exception.Message
    Save-AccountingState
    throw "Accounting tests stopped: $($_.Exception.Message) Evidence: $summaryPath"
}
finally { if ($null -ne $runLock) { $runLock.Dispose() } }
