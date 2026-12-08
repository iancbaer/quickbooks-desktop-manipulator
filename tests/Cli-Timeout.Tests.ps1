<#
.SYNOPSIS
Offline subprocess tests for CLI timeouts, exit codes, and worker cleanup.

.DESCRIPTION
Runs the real CLI and supervisor in a temporary copy. The engine and session
files in that copy are replaced with deterministic stubs before any process is
started, so these tests cannot load the QuickBooks SDK or contact QuickBooks.
#>
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('qbd-cli-tests-' + [guid]::NewGuid().ToString('N'))
$utf8 = New-Object Text.UTF8Encoding($false)
$script:passed = 0
$script:failed = 0

function Assert-Equal {
    param($Expected, $Actual, [string]$Label)
    if ("$Expected" -cne "$Actual") { throw "$Label expected '$Expected'; got '$Actual'." }
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body; $script:passed++; Write-Host "  ok    $Name" }
    catch { $script:failed++; Write-Host "  FAIL  $Name`: $($_.Exception.Message)" }
}

function Invoke-FixtureCli {
    param([string]$Command = 'call', [string]$Tool = 'qbd_query', [string]$Scenario = 'success', [switch]$RequestOnly)
    $testHome = Join-Path $fixtureRoot ([guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($testHome)
    # Give the real authorization path time to persist its attempt before the
    # deliberate stall/exit; one second can expire during worker startup on CI.
    $timeoutSeconds = if ($Scenario -in @('verify_block', 'verify_exit')) { 5 } else { 1 }
    [IO.File]::WriteAllText((Join-Path $testHome 'config.json'), ('{"requestTimeoutSeconds":' + $timeoutSeconds + ',"sessionIdleSeconds":30,"companies":{"sandbox":{"path":"C:\\QbdTest\\Test Company.qbw"}}}'), $utf8)
    $enrollmentPath = Join-Path $testHome 'enrollment\sandbox.json'
    if ($Scenario -in @('verify_block', 'verify_exit')) {
        [void][IO.Directory]::CreateDirectory((Split-Path $enrollmentPath -Parent))
        [IO.File]::WriteAllText($enrollmentPath, '{"status":"VerificationFailed","verificationFailedAt":"old-attempt-time","verificationError":{"code":"old_password_error"}}', $utf8)
    }
    $argumentsFile = Join-Path $testHome 'arguments.json'
    [IO.File]::WriteAllText($argumentsFile, ('{"scenario":"' + $Scenario + '"}'), $utf8)
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $fixtureRoot 'qbd.ps1') + '" ' + $Command
    if ($Command -eq 'call') { $startInfo.Arguments += ' -Tool ' + $Tool + ' -ArgumentsFile "' + $argumentsFile + '"' }
    else { $startInfo.Arguments += ' -Company sandbox' }
    if ($RequestOnly) { $startInfo.Arguments += ' -RequestOnly' }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.EnvironmentVariables['QBD_BRIDGE_HOME'] = $testHome
    $startInfo.EnvironmentVariables['QBD_FIXTURE_SCENARIO'] = $Scenario
    $process = [Diagnostics.Process]::Start($startInfo)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (-not $process.WaitForExit(15000)) { throw 'CLI exceeded the outer 15-second test deadline.' }
        $timer.Stop()
        $text = $stdout.Result.Trim()
        if ($stderr.Result.Trim()) { throw ('Unexpected stderr: ' + $stderr.Result.Trim()) }
        $workerPidFile = Join-Path $testHome 'worker.pid'
        $workerAlive = $false
        if (Test-Path -LiteralPath $workerPidFile) {
            $workerId = [int][IO.File]::ReadAllText($workerPidFile)
            $workerAlive = $null -ne (Get-Process -Id $workerId -ErrorAction SilentlyContinue)
        }
        return @{
            ExitCode = $process.ExitCode
            Result = ConvertFrom-Json -InputObject $text
            Lines = @($text -split "`r?`n").Count
            Elapsed = $timer.Elapsed.TotalSeconds
            WorkerStarted = Test-Path -LiteralPath $workerPidFile
            WorkerAlive = $workerAlive
            CleanedUp = Test-Path -LiteralPath (Join-Path $testHome 'closed.marker')
            Enrollment = if (Test-Path -LiteralPath $enrollmentPath) { ConvertFrom-Json ([IO.File]::ReadAllText($enrollmentPath)) } else { $null }
        }
    }
    finally {
        if (-not $process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $process.Dispose()
        # Only the synthetic worker recorded by this test is eligible for cleanup.
        $workerPidFile = Join-Path $testHome 'worker.pid'
        if (Test-Path -LiteralPath $workerPidFile) {
            $worker = Get-Process -Id ([int][IO.File]::ReadAllText($workerPidFile)) -ErrorAction SilentlyContinue
            if ($null -ne $worker) { $worker.Kill(); [void]$worker.WaitForExit(5000); $worker.Dispose() }
        }
    }
}

try {
    [void][IO.Directory]::CreateDirectory($fixtureRoot)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'qbd.ps1') -Destination $fixtureRoot
    Copy-Item -LiteralPath (Join-Path $repoRoot 'QbdBridge') -Destination $fixtureRoot -Recurse
    $stubEngine = @'
function Get-QbdToolNames { return @('qbd_list_companies', 'qbd_query', 'qbd_authorization') }
function Test-QbdToolNeedsQuickBooks {
    param([string]$Name)
    return $Name -in @('qbd_query', 'qbd_authorization')
}
function Invoke-QbdTool {
    param($Config, [string]$Name, $Arguments, [bool]$KeepSession)
    if ($Name -eq 'qbd_list_companies') { return '{"ok":true,"companies":[]}' }
    if ($Name -eq 'qbd_authorization' -and (Get-QbdProp $Arguments 'action' 'status') -eq 'status') {
        return '{"ok":true,"status":"not_authorized"}'
    }
    Write-QbdTextFile -Path (Join-Path $Config.home 'worker.pid') -Text ([string]$PID)
    if ($Name -eq 'qbd_authorization' -and $env:QBD_FIXTURE_SCENARIO -in @('verify_block', 'verify_exit')) {
        return (ConvertTo-QbdJson (Invoke-QbdAuthorizationAction $Config ([string](Get-QbdProp $Arguments 'company')) 'verify'))
    }
    $scenario = [string](Get-QbdProp $Arguments 'scenario' 'success')
    if ($scenario -eq 'block') { Start-Sleep -Seconds 60 }
    if ($scenario -eq 'throw') { throw (New-QbdError 'test_worker_error' 'Synthetic worker failure.' 'Preserve this hint.') }
    if ($scenario -eq 'business_error') {
        return '{"ok":false,"responses":[{"statusCode":3200,"statusSeverity":"Error","statusMessage":"Synthetic edit conflict."}]}'
    }
    if ($scenario -eq 'cleanup_block') { Write-QbdTextFile -Path (Join-Path $Config.home 'block-cleanup.marker') -Text '1' }
    return (ConvertTo-QbdJson @{ ok = $true; scenario = $scenario; action = (Get-QbdProp $Arguments 'action'); company = (Get-QbdProp $Arguments 'company') })
}
'@
    $stubSession = @'
function Get-QbdSessionInfo { return @{ open = $false; idleSeconds = 0 } }
function Get-QbdQuickBooksProcesses { return @() }
function Open-QbdSession {
    param($Config, $Company)
    if ($env:QBD_FIXTURE_SCENARIO -eq 'verify_exit') { [Environment]::Exit(42) }
    if ($env:QBD_FIXTURE_SCENARIO -eq 'verify_block') { Start-Sleep -Seconds 60 }
    throw 'Unexpected session request in offline fixture.'
}
function Close-QbdSession {
    param($Config)
    if (Test-Path -LiteralPath (Join-Path $Config.home 'block-cleanup.marker')) { Start-Sleep -Seconds 60 }
    Write-QbdTextFile -Path (Join-Path $Config.home 'closed.marker') -Text ([string]$PID)
    return @{ hadSession = $true; errors = @(); quickBooksExited = $true }
}
'@
    [IO.File]::WriteAllText((Join-Path $fixtureRoot 'QbdBridge\src\Engine.ps1'), $stubEngine, $utf8)
    [IO.File]::WriteAllText((Join-Path $fixtureRoot 'QbdBridge\src\Session.ps1'), $stubSession, $utf8)

    Test-Case 'local CLI success does not start a worker' {
        $r = Invoke-FixtureCli -Tool qbd_list_companies
        Assert-Equal 0 $r.ExitCode 'Exit code'
        Assert-Equal $true $r.Result.ok 'Success'
        Assert-Equal $false $r.WorkerStarted 'Worker started'
    }
    Test-Case 'blocked worker times out and is terminated' {
        $r = Invoke-FixtureCli -Scenario block
        Assert-Equal 1 $r.ExitCode 'Exit code'
        Assert-Equal 'timeout' $r.Result.error.code 'Error code'
        Assert-Equal 1 $r.Lines 'JSON response count'
        Assert-Equal $true $r.WorkerStarted 'Worker started'
        Assert-Equal $false $r.WorkerAlive 'Worker still alive'
        if ($r.Elapsed -ge 10) { throw 'Timeout did not bound the call.' }
    }
    Test-Case 'worker exceptions preserve structured errors and return failure' {
        $r = Invoke-FixtureCli -Scenario throw
        Assert-Equal 1 $r.ExitCode 'Exit code'
        Assert-Equal 'test_worker_error' $r.Result.error.code 'Error code'
        Assert-Equal 'Preserve this hint.' $r.Result.error.hint 'Error hint'
        Assert-Equal $true $r.CleanedUp 'Graceful cleanup'
        Assert-Equal $false $r.WorkerAlive 'Worker still alive'
    }
    Test-Case 'QuickBooks error responses return a failure exit code' {
        $r = Invoke-FixtureCli -Scenario business_error
        Assert-Equal 1 $r.ExitCode 'Exit code'
        Assert-Equal $false $r.Result.ok 'Success'
        Assert-Equal 3200 $r.Result.responses[0].statusCode 'Response status'
        Assert-Equal $true $r.CleanedUp 'Graceful cleanup'
    }
    Test-Case 'successful one-shot call closes its warm worker' {
        $r = Invoke-FixtureCli
        Assert-Equal 0 $r.ExitCode 'Exit code'
        Assert-Equal $true $r.Result.ok 'Success'
        Assert-Equal 'success' $r.Result.scenario 'Response payload'
        Assert-Equal $true $r.CleanedUp 'Graceful cleanup'
        Assert-Equal $false $r.WorkerAlive 'Worker still alive'
    }
    Test-Case 'blocked cleanup cannot keep a completed CLI call alive' {
        $r = Invoke-FixtureCli -Scenario cleanup_block
        Assert-Equal 0 $r.ExitCode 'Exit code'
        Assert-Equal $true $r.Result.ok 'Success'
        Assert-Equal $false $r.WorkerAlive 'Worker still alive'
        if ($r.Elapsed -ge 10) { throw 'Cleanup did not stop within its deadline.' }
    }
    Test-Case 'verify routes through the authorization worker' {
        $r = Invoke-FixtureCli -Command verify
        Assert-Equal 0 $r.ExitCode 'Exit code'
        Assert-Equal 'verify' $r.Result.action 'Authorization action'
        Assert-Equal 'sandbox' $r.Result.company 'Company'
        Assert-Equal $true $r.WorkerStarted 'Worker started'
        Assert-Equal $true $r.CleanedUp 'Graceful cleanup'
    }
    Test-Case 'verification timeout replaces pending state and stale password diagnostics' {
        $r = Invoke-FixtureCli -Command verify -Scenario verify_block
        Assert-Equal 1 $r.ExitCode 'Exit code'
        Assert-Equal 'timeout' $r.Result.error.code 'Error code'
        Assert-Equal 'VerificationFailed' $r.Enrollment.status 'Enrollment status'
        Assert-Equal 'timeout' $r.Enrollment.verificationError.code 'Enrollment error'
        Assert-Equal $false ([string]::IsNullOrWhiteSpace($r.Enrollment.verificationAttemptId)) 'Attempt ID absent'
        Assert-Equal $false $r.WorkerAlive 'Worker still alive'
    }
    Test-Case 'verification worker exit records an interrupted proof as failed' {
        $r = Invoke-FixtureCli -Command verify -Scenario verify_exit
        Assert-Equal 1 $r.ExitCode 'Exit code'
        Assert-Equal 'worker_exited' $r.Result.error.code 'Error code'
        Assert-Equal 'VerificationFailed' $r.Enrollment.status 'Enrollment status'
        Assert-Equal 'worker_exited' $r.Enrollment.verificationError.code 'Enrollment error'
        Assert-Equal $false $r.WorkerAlive 'Worker still alive'
    }
    Test-Case 'RequestOnly authorization does not wait for console input' {
        $r = Invoke-FixtureCli -Command authorize -RequestOnly
        Assert-Equal 0 $r.ExitCode 'Exit code'
        Assert-Equal 'request' $r.Result.action 'Authorization action'
        Assert-Equal $true $r.WorkerStarted 'Worker started'
        Assert-Equal $true $r.CleanedUp 'Graceful cleanup'
    }
    Test-Case 'authorization status runs locally' {
        $r = Invoke-FixtureCli -Tool qbd_authorization
        Assert-Equal 0 $r.ExitCode 'Exit code'
        Assert-Equal 'not_authorized' $r.Result.status 'Authorization status'
        Assert-Equal $false $r.WorkerStarted 'Worker started'
    }
}
finally {
    # Resolve and check the generated directory before recursively deleting it.
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    $resolved = [IO.Path]::GetFullPath($fixtureRoot)
    if (-not $resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolved) -notlike 'qbd-cli-tests-*') { throw 'Unsafe test cleanup path.' }
    if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
Write-Host "CLI subprocess tests: $script:passed passed, $script:failed failed."
if ($script:failed -gt 0) { exit 1 }
