<#
.SYNOPSIS
Opt-in read/write smoke test against an explicitly identified disposable company.

.DESCRIPTION
Requires Windows PowerShell 5.1, an existing current unattended read/write grant,
and QuickBooks closed. It checks a fresh unattended proof, copies the closed QBW
(and TLG if present) before writes, then creates and updates one synthetic customer.
No accounting transaction is posted and the customer is retained as test evidence.
All SDK calls use the supervised CLI. This script never terminates QuickBooks.

The selected output directory must be outside every Git checkout. Backups, request
arguments, responses, and summary.json contain company data; keep them private.
This script is deliberately excluded from Run-Tests.ps1 and CI.

.EXAMPLE
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-LiveTests.ps1 `
  -Company sandbox -ExpectedCompanyPath 'C:\Test\Test Company.qbw' `
  -ExpectedCompanyName 'Test Company' -OutputDirectory 'C:\PrivateEvidence\QBD' `
  -AllowLiveWrites
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Company,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$ExpectedCompanyPath,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$ExpectedCompanyName,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$OutputDirectory,
    [switch]$AllowLiveWrites
)
$ErrorActionPreference = 'Stop'
if (-not $AllowLiveWrites) { throw 'Live testing is disabled. Supply -AllowLiveWrites only for the explicitly identified disposable test company.' }
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this script with Windows PowerShell 5.1.' }
$repoRoot = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repoRoot 'QbdBridge\QbdBridge.psd1') -Force
$utf8 = New-Object Text.UTF8Encoding($false)

function Assert-Live {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-QuickBooksClosed {
    Assert-Live ((Get-QbdQuickBooksProcesses).Count -eq 0) 'QuickBooks is running. Close it normally before continuing; no process will be terminated.'
}

function Get-OutsideCheckoutPath {
    param([string]$Path)
    Assert-Live ([IO.Path]::IsPathRooted($Path)) 'OutputDirectory must be an absolute filesystem path.'
    $full = [IO.Path]::GetFullPath($Path)
    $ancestor = $full
    while ($ancestor) {
        Assert-Live (-not (Test-Path -LiteralPath (Join-Path $ancestor '.git'))) 'OutputDirectory must be outside all Git checkouts.'
        if (Test-Path -LiteralPath $ancestor) {
            $item = Get-Item -LiteralPath $ancestor -Force
            Assert-Live $item.PSIsContainer 'OutputDirectory or one of its parents is a file.'
            Assert-Live (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) 'Choose an output path without junctions or symbolic links so its location can be checked.'
        }
        $ancestor = [IO.Path]::GetDirectoryName($ancestor.TrimEnd('\'))
    }
    return $full
}

function Write-LiveJson {
    param([string]$Path, $Value)
    [IO.File]::WriteAllText($Path, (ConvertTo-QbdJson $Value), $utf8)
}

Assert-Live ([IO.Path]::IsPathRooted($ExpectedCompanyPath) -and $ExpectedCompanyPath -match '\.qbw$') 'ExpectedCompanyPath must be the absolute path to a .qbw file.'
$config = Get-QbdConfig
$companyConfig = Get-QbdCompany $config $Company
Assert-Live ([string]$companyConfig.path -ieq $ExpectedCompanyPath) 'Configured company path does not exactly match ExpectedCompanyPath.'
Assert-Live ($companyConfig.access -eq 'readwrite') 'The selected company must be configured readwrite.'
Assert-Live (Test-Path -LiteralPath $ExpectedCompanyPath -PathType Leaf) 'The expected company file does not exist.'
Assert-Live (Test-Path -LiteralPath $config.configPath -PathType Leaf) 'The loaded config file cannot be located.'
Assert-Live ($config.requestTimeoutSeconds -gt 0 -and $config.requestTimeoutSeconds -le 3600) 'Live smoke testing requires requestTimeoutSeconds between 1 and 3600.'
$enrollment = Get-QbdEnrollment $config $Company
Assert-Live (Test-QbdEnrollmentCurrent $config $companyConfig $enrollment) 'Current unattended authorization is required. Authorize and verify this exact company first.'
Assert-Live ([string]$enrollment.companyName -ceq $ExpectedCompanyName) 'Authorized company name does not exactly match ExpectedCompanyName.'
Assert-QuickBooksClosed
$outputRoot = Get-OutsideCheckoutPath $OutputDirectory
$configHash = (Get-FileHash -LiteralPath $config.configPath -Algorithm SHA256).Hash
$suffix = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
$customerName = 'QBD Smoke ' + $suffix
Assert-Live ($customerName.Length -le 41) 'Synthetic customer name exceeds the QBXML length limit.'
$runDirectory = Join-Path $outputRoot ('qbd-live-' + $suffix)
[void][IO.Directory]::CreateDirectory($runDirectory)
$summaryPath = Join-Path $runDirectory 'summary.json'
$evidence = [ordered]@{
    startedAt = (Get-Date).ToUniversalTime().ToString('o')
    passed = $false
    company = $Company
    expectedCompanyPath = $ExpectedCompanyPath
    expectedCompanyName = $ExpectedCompanyName
    syntheticCustomerName = $customerName
    customerListID = $null
    configSha256 = $configHash
    backup = $null
    steps = (New-Object 'System.Collections.Generic.List[object]')
    note = 'One synthetic customer is retained. No accounting transaction is posted. This run does not induce a live timeout or test concurrent writes.'
}
Write-LiveJson $summaryPath $evidence

function Assert-ConfigUnchanged {
    Assert-Live ((Get-FileHash -LiteralPath $config.configPath -Algorithm SHA256).Hash -ceq $configHash) 'Config changed during the run. Stop and review before another call.'
}

function Invoke-LiveCli {
    param([string]$Step, [string]$Tool, $Arguments, [switch]$ExpectFailure)
    Assert-ConfigUnchanged
    Assert-QuickBooksClosed
    $argumentsPath = Join-Path $runDirectory ($Step + '.arguments.json')
    Write-LiveJson $argumentsPath $Arguments
    $start = New-Object Diagnostics.ProcessStartInfo
    $psFolder = if ($env:QBD_BRIDGE_X86 -eq '1') { 'SysWOW64' } else { 'System32' }
    $start.FileName = Join-Path $env:SystemRoot ($psFolder + '\WindowsPowerShell\v1.0\powershell.exe')
    $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $repoRoot 'qbd.ps1') + '" call -Tool ' + $Tool + ' -ArgumentsFile "' + $argumentsPath + '"'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.EnvironmentVariables['QBD_BRIDGE_HOME'] = [string]$config.home
    $process = [Diagnostics.Process]::Start($start)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $entry = [ordered]@{ step = $Step; tool = $Tool; argumentsFile = $argumentsPath; expectedFailure = [bool]$ExpectFailure; processId = $process.Id }
    $evidence.steps.Add($entry)
    Write-LiveJson $summaryPath $evidence
    try {
        # The CLI applies the SDK timeout and cleans up its own worker. This outer
        # bound detects a broken supervisor without killing QuickBooks or retrying.
        $outerSeconds = [int]$config.requestTimeoutSeconds + [Math]::Min(120, [int]$config.requestTimeoutSeconds) + 30
        if (-not $process.WaitForExit($outerSeconds * 1000)) {
            throw "CLI process $($process.Id) exceeded its supervised deadline. Its outcome is unknown; inspect it and QuickBooks before retrying. No process was terminated."
        }
        $entry.exitCode = $process.ExitCode
        $entry.durationMs = $timer.ElapsedMilliseconds
        $entry.stdoutFile = Join-Path $runDirectory ($Step + '.response.json')
        $entry.stderrFile = Join-Path $runDirectory ($Step + '.stderr.txt')
        [IO.File]::WriteAllText($entry.stdoutFile, $stdout.Result, $utf8)
        [IO.File]::WriteAllText($entry.stderrFile, $stderr.Result, $utf8)
        $result = ConvertFrom-QbdJson $stdout.Result.Trim()
        Assert-Live ($null -ne $result) "$Step returned no JSON result."
        $entry.ok = [bool](Get-QbdProp $result 'ok' $false)
        Write-LiveJson $summaryPath $evidence
        if ($ExpectFailure) {
            Assert-Live ($process.ExitCode -ne 0 -and -not $entry.ok) "$Step should return a failed result and nonzero CLI exit code."
        }
        else {
            Assert-Live ($process.ExitCode -eq 0 -and $entry.ok) "$Step failed; inspect its saved response before retrying."
        }
        Assert-QuickBooksClosed
        return $result
    }
    finally { $process.Dispose() }
}

function Save-ClosedCompanyBackup {
    $backupDirectory = Join-Path $runDirectory 'backup'
    [void][IO.Directory]::CreateDirectory($backupDirectory)
    $files = New-Object 'System.Collections.Generic.List[object]'
    Enter-QbdLock $config
    $source = $null
    try {
        Assert-ConfigUnchanged
        Assert-QuickBooksClosed
        # An exclusive source handle also refuses a file open by another process.
        $source = [IO.File]::Open($ExpectedCompanyPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        $destinationPath = Join-Path $backupDirectory ([IO.Path]::GetFileName($ExpectedCompanyPath))
        $destination = [IO.File]::Open($destinationPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $source.CopyTo($destination); $destination.Flush($true) }
        finally { $destination.Dispose() }
        $source.Position = 0
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $sourceHash = ([BitConverter]::ToString($sha.ComputeHash($source))).Replace('-', '') }
        finally { $sha.Dispose() }
        $copyHash = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash
        Assert-Live ($sourceHash -ceq $copyHash) 'Closed-company backup hash does not match the source.'
        $files.Add([ordered]@{ path = $destinationPath; sha256 = $copyHash; bytes = $source.Length })
        $logPath = $ExpectedCompanyPath + '.TLG'
        if (Test-Path -LiteralPath $logPath -PathType Leaf) {
            $logSource = [IO.File]::Open($logPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            $logDestinationPath = Join-Path $backupDirectory ([IO.Path]::GetFileName($logPath))
            try {
                $logDestination = [IO.File]::Open($logDestinationPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { $logSource.CopyTo($logDestination); $logDestination.Flush($true) }
                finally { $logDestination.Dispose() }
            }
            finally { $logSource.Dispose() }
            $files.Add([ordered]@{ path = $logDestinationPath; sha256 = (Get-FileHash -LiteralPath $logDestinationPath -Algorithm SHA256).Hash })
        }
        Assert-QuickBooksClosed
    }
    finally { if ($source) { $source.Dispose() }; Exit-QbdLock }
    return [ordered]@{ createdAt = (Get-Date).ToUniversalTime().ToString('o'); type = 'closed-file copy'; files = $files }
}

function Get-SingleCustomer {
    param($Result)
    Assert-Live (@($Result.responses).Count -eq 1) 'Expected exactly one customer response.'
    $records = @($Result.responses[0].data.CustomerRet)
    Assert-Live ($records.Count -eq 1 -and $null -ne $records[0]) 'Expected exactly one CustomerRet.'
    return $records[0]
}

try {
    $proof = Invoke-LiveCli '01-verify' 'qbd_authorization' @{ company = $Company; action = 'verify' }
    Assert-Live ($proof.authorized -and $proof.coldProofFromClosed -and $proof.companyName -ceq $ExpectedCompanyName -and $proof.path -ieq $ExpectedCompanyPath) 'Fresh authorization proof does not match the expected closed company.'
    $evidence.backup = Save-ClosedCompanyBackup
    Write-LiveJson $summaryPath $evidence

    $add = [ordered]@{ company = $Company; operation = 'customer.add'; data = [ordered]@{ Name = $customerName; Notes = 'QBD Bridge live smoke test: created' }; idempotencyKey = ('qbd-live-' + $suffix + '-add') }
    $dryRunArguments = [ordered]@{}
    foreach ($key in $add.Keys) { $dryRunArguments[$key] = $add[$key] }
    $dryRunArguments.dryRun = $true
    $dryRun = Invoke-LiveCli '02-dry-run' 'qbd_operation' $dryRunArguments
    Assert-Live ($dryRun.dryRun -and $dryRun.kind -eq 'write') 'Dry run did not report an unsent write.'

    $companyResult = Invoke-LiveCli '03-company-read' 'qbd_operation' @{ company = $Company; operation = 'company.get'; data = @{} }
    $companyRecords = @($companyResult.responses[0].data.CompanyRet)
    Assert-Live ($companyRecords.Count -eq 1 -and $companyRecords[0].CompanyName -ceq $ExpectedCompanyName) 'Live company name does not match ExpectedCompanyName. No test write will be sent.'

    $added = Invoke-LiveCli '04-add' 'qbd_operation' $add
    $customer = Get-SingleCustomer $added
    Assert-Live ($customer.Name -ceq $customerName -and -not [string]::IsNullOrWhiteSpace($customer.ListID)) 'Added customer identity does not match the synthetic test record.'
    $evidence.customerListID = [string]$customer.ListID
    Write-LiveJson $summaryPath $evidence
    $replayedAdd = Invoke-LiveCli '05-add-replay' 'qbd_operation' $add
    Assert-Live ($replayedAdd.replayed -and (Get-SingleCustomer $replayedAdd.original).ListID -ceq $customer.ListID) 'Successful add replay did not retain its original customer.'

    $query = @{ company = $Company; operation = 'customer.query'; data = @{ ListID = [string]$customer.ListID } }
    $queried = Get-SingleCustomer (Invoke-LiveCli '06-query' 'qbd_operation' $query)
    Assert-Live ($queried.ListID -ceq $customer.ListID -and $queried.Name -ceq $customerName -and -not [string]::IsNullOrWhiteSpace($queried.EditSequence)) 'Customer query identity or EditSequence is incorrect.'
    $updatedNotes = 'QBD Bridge live smoke test: update verified ' + $suffix
    $update = @{ company = $Company; operation = 'customer.update'; data = @{ ListID = [string]$queried.ListID; EditSequence = [string]$queried.EditSequence; Notes = $updatedNotes }; idempotencyKey = ('qbd-live-' + $suffix + '-update') }
    $updated = Invoke-LiveCli '07-update' 'qbd_operation' $update
    Assert-Live ((Get-SingleCustomer $updated).Notes -ceq $updatedNotes) 'Update did not return the expected Notes.'
    $replayedUpdate = Invoke-LiveCli '08-update-replay' 'qbd_operation' $update
    Assert-Live ($replayedUpdate.replayed -and (Get-SingleCustomer $replayedUpdate.original).Notes -ceq $updatedNotes) 'Successful update replay did not retain its original result.'
    $readBack = Get-SingleCustomer (Invoke-LiveCli '09-read-back' 'qbd_operation' $query)
    Assert-Live ($readBack.ListID -ceq $customer.ListID -and $readBack.Notes -ceq $updatedNotes) 'Read-back did not confirm the saved update.'

    $duplicate = @{ company = $Company; operation = 'customer.add'; data = $add.data; idempotencyKey = ('qbd-live-' + $suffix + '-duplicate') }
    $failedAdd = Invoke-LiveCli '10-duplicate-failure' 'qbd_operation' $duplicate -ExpectFailure
    Assert-Live (@($failedAdd.responses).Count -eq 1 -and $failedAdd.responses[0].statusSeverity -eq 'Error') 'Duplicate name did not produce the expected QuickBooks error response.'
    $failedReplay = Invoke-LiveCli '11-failure-replay' 'qbd_operation' $duplicate -ExpectFailure
    Assert-Live ($failedReplay.replayed -and -not $failedReplay.original.ok -and $failedReplay.original.responses[0].statusCode -eq $failedAdd.responses[0].statusCode) 'Failed replay lost or changed its original QuickBooks error.'

    Assert-ConfigUnchanged
    Assert-QuickBooksClosed
    $evidence.passed = $true
    $evidence.completedAt = (Get-Date).ToUniversalTime().ToString('o')
    Write-LiveJson $summaryPath $evidence
    Write-Output (ConvertTo-QbdJson ([ordered]@{ passed = $true; evidence = $summaryPath; customerName = $customerName; customerListID = $evidence.customerListID; backup = $evidence.backup }))
}
catch {
    $evidence.failedAt = (Get-Date).ToUniversalTime().ToString('o')
    $evidence.error = $_.Exception.Message
    Write-LiveJson $summaryPath $evidence
    throw "Live test stopped: $($_.Exception.Message) Evidence: $summaryPath"
}
