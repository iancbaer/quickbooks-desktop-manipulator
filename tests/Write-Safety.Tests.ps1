<#
.SYNOPSIS
Offline write-safety regressions. Uses a fake request processor, never QuickBooks.
Run with Windows PowerShell 5.1. Child modes are used only by this test harness.
#>
param(
    [ValidateSet('Tests', 'First', 'Second', 'Probe')][string]$Mode = 'Tests',
    [string]$TestFolder,
    [string]$EventPrefix
)
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$module = Import-Module (Join-Path $repoRoot 'QbdBridge\QbdBridge.psd1') -Force -PassThru

Add-Type -TypeDefinition @'
using System;
using System.IO;
public sealed class QbdWriteSafetyProcessor {
    public string CallFile;
    public string Response;
    public string Failure;
    public string ProcessRequest(string ticket, string envelope) {
        File.AppendAllText(CallFile, "called\n");
        if (Failure != null) throw new InvalidOperationException(Failure);
        return Response;
    }
}
'@

# Replace the only live SDK entry points before executing any test tool call.
& $module {
    function script:Open-QbdSession {
        param($Config, $Company)
        if ($Config.testOpenFailure) { throw (New-QbdError 'test_open_failed' 'Simulated failure before sending.') }
        return @{ Processor = $Config.testProcessor; Ticket = 'test'; Version = '13.0'; ColdStart = $false; LastUsed = Get-Date }
    }
    function script:Close-QbdSession {
        param($Config)
        return @{ hadSession = $true; errors = @(); quickBooksExited = $null }
    }
}

function New-TestConfig {
    param([string]$Folder)
    [void][IO.Directory]::CreateDirectory($Folder)
    $config = ConvertTo-QbdConfig (ConvertFrom-QbdJson '{"auditPayloads":"none","lockWaitSeconds":10,"companies":{"test":{"path":"C:\\qbd-offline-tests\\never-open.qbw","access":"readwrite"}}}')
    $config.home = $Folder
    $processor = New-Object QbdWriteSafetyProcessor
    $processor.CallFile = Join-Path $Folder 'calls.txt'
    $processor.Response = '<QBXML><QBXMLMsgsRs><InvoiceAddRs requestID="1" statusCode="0" statusSeverity="Info" statusMessage="OK"><InvoiceRet><TxnID>test-1</TxnID></InvoiceRet></InvoiceAddRs></QBXMLMsgsRs></QBXML>'
    $config.testProcessor = $processor
    $config.testOpenFailure = $false
    return $config
}

function Invoke-TestWrite {
    param($Config, [string]$Key = 'same-action', [bool]$KeepSession = $false, [bool]$Batch = $false)
    $requests = @(@{ type = 'InvoiceAddRq'; body = @{ InvoiceAdd = @{ CustomerRef = @{ FullName = 'Test' } } } })
    if ($Batch) { $requests += @{ type = 'BillAddRq'; body = @{ BillAdd = @{ VendorRef = @{ FullName = 'Test' } } } } }
    return (Invoke-QbdTool -Config $Config -Name 'qbd_write' -Arguments @{ company = 'test'; requests = $requests; idempotencyKey = $Key } -KeepSession $KeepSession | ConvertFrom-Json)
}

function Assert-True {
    param([bool]$Value, [string]$Message)
    if (-not $Value) { throw $Message }
}

function Assert-Code {
    param([string]$Expected, [scriptblock]$Action)
    try { & $Action | Out-Null }
    catch {
        $actual = (ConvertTo-QbdErrorObject $_).code
        if ($actual -ne $Expected) { throw "Expected $Expected, got ${actual}: $($_.Exception.Message)" }
        return
    }
    throw "Expected $Expected, but the call succeeded."
}

function Get-TestCallCount {
    param($Config)
    if (-not [IO.File]::Exists($Config.testProcessor.CallFile)) { return 0 }
    return [IO.File]::ReadAllLines($Config.testProcessor.CallFile).Count
}

if ($Mode -ne 'Tests') {
    $config = New-TestConfig $TestFolder
    if ($Mode -eq 'Probe') {
        $lock = Enter-QbdIdempotencyLock $config 'test' 'same-action' -TimeoutMilliseconds 0
        Exit-QbdIdempotencyLock $lock
        Write-Output 'unlocked'
        exit 0
    }
    if ($Mode -eq 'First') {
        & $module {
            param($Prefix)
            $script:TestReadOriginal = ${function:Get-QbdIdempotencyRecord}
            $script:TestReadReached = [Threading.EventWaitHandle]::OpenExisting($Prefix + '.read')
            $script:TestReadRelease = [Threading.EventWaitHandle]::OpenExisting($Prefix + '.release')
            function script:Get-QbdIdempotencyRecord {
                param($Config, [string]$CompanyKey, [string]$Key)
                $record = & $script:TestReadOriginal $Config $CompanyKey $Key
                if ($null -eq $record) {
                    # Pause at the original check/claim race, after reading no record.
                    [void]$script:TestReadReached.Set()
                    if (-not $script:TestReadRelease.WaitOne(20000)) { throw 'Test synchronization timed out.' }
                }
                return $record
            }
        } $EventPrefix
    }
    else {
        $started = [Threading.EventWaitHandle]::OpenExisting($EventPrefix + '.started')
        [void]$started.Set()
        $started.Dispose()
    }
    $result = Invoke-TestWrite $config
    Write-Output (ConvertTo-QbdJson $result)
    exit 0
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('qbd-write-safety-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
$children = New-Object 'System.Collections.Generic.List[object]'
$events = New-Object 'System.Collections.Generic.List[object]'
$passed = 0
$failed = 0

function Start-TestChild {
    param([string]$ChildMode, [string]$Folder, [string]$Prefix = '')
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Mode ' + $ChildMode + ' -TestFolder "' + $Folder + '" -EventPrefix "' + $Prefix + '"'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $child = [Diagnostics.Process]::Start($start)
    $children.Add($child)
    return $child
}

function Complete-TestChild {
    param($Child)
    if (-not $Child.WaitForExit(20000)) { throw 'Test child did not finish.' }
    $output = $Child.StandardOutput.ReadToEnd()
    $errors = $Child.StandardError.ReadToEnd()
    if ($Child.ExitCode -ne 0) { throw "Test child failed ($($Child.ExitCode)): $errors $output" }
    return $output.Trim()
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body; $script:passed++; Write-Host "  ok    $Name" }
    catch { $script:failed++; Write-Host "  FAIL  $Name`n        $($_.Exception.Message)" }
}

try {
    Test-Case 'simultaneous processes cannot claim or clear the same key' {
        $folder = Join-Path $testRoot 'concurrent'
        $config = New-TestConfig $folder
        $prefix = 'Local\QbdWriteSafety.' + [guid]::NewGuid().ToString('N')
        $read = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, ($prefix + '.read'))
        $release = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, ($prefix + '.release'))
        $started = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, ($prefix + '.started'))
        $events.Add($read); $events.Add($release); $events.Add($started)
        $first = Start-TestChild 'First' $folder $prefix
        try {
            Assert-True ($read.WaitOne(15000)) 'First process did not reach the empty-record barrier.'
            # These checks are deterministic: the first process cannot advance until
            # release is signaled. Removing the engine lock makes both checks fail.
            Assert-Code 'idempotency_busy' { $probe = Enter-QbdIdempotencyLock $config 'test' 'same-action' -TimeoutMilliseconds 0; Exit-QbdIdempotencyLock $probe }
            Assert-Code 'idempotency_busy' { Remove-QbdIdempotencyRecord $config 'test' 'same-action' }
            $second = Start-TestChild 'Second' $folder $prefix
            Assert-True ($started.WaitOne(15000)) 'Second process did not start its request.'
        }
        finally { [void]$release.Set() }
        $firstResult = Complete-TestChild $first | ConvertFrom-Json
        $secondResult = Complete-TestChild $second | ConvertFrom-Json
        Assert-True $firstResult.ok 'First write failed.'
        Assert-True ($secondResult.ok -and $secondResult.replayed) 'Concurrent retry did not replay the recorded result.'
        Assert-True ((Get-TestCallCount $config) -eq 1) 'Duplicate request reached the fake processor.'
        Remove-QbdIdempotencyRecord $config 'test' 'same-action'
        Assert-True ($null -eq (Get-QbdIdempotencyRecord $config 'test' 'same-action')) 'Completed key could not be cleared.'
    }

    Test-Case 'failed writes and partial batches retain failure and warnings on replay' {
        $config = New-TestConfig (Join-Path $testRoot 'failed-replay')
        $config.testProcessor.Response = '<QBXML><QBXMLMsgsRs><InvoiceAddRs requestID="1" statusCode="0" statusSeverity="Info" statusMessage="OK"/><BillAddRs requestID="2" statusCode="3140" statusSeverity="Error" statusMessage="Invalid reference"/></QBXMLMsgsRs></QBXML>'
        $first = Invoke-TestWrite $config -Batch $true
        $second = Invoke-TestWrite $config -Batch $true
        Assert-True (-not $first.ok) 'Initial failed batch reported success.'
        Assert-True ($second.replayed -and -not $second.ok -and -not $second.original.ok) 'Replay changed the original failure into success.'
        Assert-True ($first.warnings.Count -eq 1 -and $second.warnings.Count -eq 1 -and $second.original.warnings.Count -eq 1) 'Replay dropped the partial-batch warning.'
        Assert-True ((Get-TestCallCount $config) -eq 1) 'Failed batch was sent twice.'
    }

    Test-Case 'unsent failure releases the claim and key lock for a safe retry' {
        $config = New-TestConfig (Join-Path $testRoot 'unsent')
        $config.testOpenFailure = $true
        Assert-Code 'test_open_failed' { Invoke-TestWrite $config }
        Assert-True ($null -eq (Get-QbdIdempotencyRecord $config 'test' 'same-action')) 'Unsent failure retained its claim.'
        Assert-True ((Complete-TestChild (Start-TestChild 'Probe' $config.home)) -eq 'unlocked') 'Unsent failure retained its lock.'
        $config.testOpenFailure = $false
        Assert-True (Invoke-TestWrite $config).ok 'Retry after unsent failure failed.'
        Assert-True ((Get-TestCallCount $config) -eq 1) 'Unsent failure contacted the processor.'
    }

    Test-Case 'unknown outcome retains the claim but releases its lock' {
        $config = New-TestConfig (Join-Path $testRoot 'unknown')
        $config.testProcessor.Failure = 'Simulated connection loss after send.'
        Assert-Code 'outcome_unknown' { Invoke-TestWrite $config }
        Assert-True ((Get-QbdIdempotencyRecord $config 'test' 'same-action').state -eq 'pending') 'Unknown outcome lost its pending record.'
        Assert-True ((Complete-TestChild (Start-TestChild 'Probe' $config.home)) -eq 'unlocked') 'Unknown outcome retained its mutex.'
        Assert-Code 'outcome_unknown' { Invoke-TestWrite $config }
        Assert-True ((Get-TestCallCount $config) -eq 1) 'Unknown outcome was resent.'
    }

    Test-Case 'interrupted completion persistence preserves the pending record' {
        $config = New-TestConfig (Join-Path $testRoot 'persistence')
        & $module {
            $script:TestOriginalTextWriter = ${function:Write-QbdTextFile}
            function script:Write-QbdTextFile {
                param([string]$Path, [string]$Text, [switch]$Append)
                if ($Path -like '*\idempotency\*' -and $Text -like '*"state":"complete"*') {
                    # Fail after truncating the target, as a process interruption
                    # during WriteAllText could. Only the temporary file may change.
                    [IO.File]::WriteAllText($Path, '')
                    throw (New-QbdError 'test_persistence_failed' 'Simulated interrupted result persistence.')
                }
                & $script:TestOriginalTextWriter -Path $Path -Text $Text -Append:$Append
            }
        }
        try { Assert-Code 'test_persistence_failed' { Invoke-TestWrite $config } }
        finally { & $module { Set-Item Function:script:Write-QbdTextFile $script:TestOriginalTextWriter } }
        Assert-True ((Get-QbdIdempotencyRecord $config 'test' 'same-action').state -eq 'pending') 'Interrupted completion overwrote the pending record.'
        Assert-Code 'outcome_unknown' { Invoke-TestWrite $config }
        Assert-True ((Get-TestCallCount $config) -eq 1) 'Persistence failure permitted a duplicate write.'
        Assert-True ((Complete-TestChild (Start-TestChild 'Probe' $config.home)) -eq 'unlocked') 'Persistence failure retained the key lock.'
    }

    Test-Case 'an empty existing record fails closed instead of permitting a resend' {
        $config = New-TestConfig (Join-Path $testRoot 'empty-record')
        Write-QbdTextFile -Path (Get-QbdIdempotencyPath $config 'test' 'same-action') -Text ''
        Assert-Code 'idempotency_record_invalid' { Invoke-TestWrite $config }
        Assert-True ((Get-TestCallCount $config) -eq 0) 'Empty record permitted a write.'
    }

    Test-Case 'warm sessions and replay returns release the key lock' {
        $config = New-TestConfig (Join-Path $testRoot 'warm')
        Assert-True (Invoke-TestWrite $config -KeepSession $true).ok 'Warm-session write failed.'
        Assert-True ((Complete-TestChild (Start-TestChild 'Probe' $config.home)) -eq 'unlocked') 'Warm session retained the key lock.'
        Assert-True (Invoke-TestWrite $config -KeepSession $true).replayed 'Warm retry did not replay.'
        Assert-True ((Complete-TestChild (Start-TestChild 'Probe' $config.home)) -eq 'unlocked') 'Replay retained the key lock.'
        Assert-True ((Get-TestCallCount $config) -eq 1) 'Warm retry was sent again.'
    }
}
finally {
    foreach ($child in $children) {
        if (-not $child.HasExited) { $child.Kill(); [void]$child.WaitForExit(5000) }
        $child.Dispose()
    }
    foreach ($event in $events) { $event.Dispose() }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolved.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved).StartsWith('qbd-write-safety-')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Host "$passed passed, $failed failed"
if ($failed) { exit 1 }
