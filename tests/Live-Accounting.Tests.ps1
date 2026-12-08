<#
.SYNOPSIS
Offline regressions for the opt-in accounting runner. Never contacts QuickBooks.

.DESCRIPTION
Loads only selected function definitions from the runner's AST. Every child CLI
points to a temporary fixture with no bridge or SDK code. A copied runner uses a
fake module that throws if configuration is reached. All company files are text
fixtures; no host configuration or accounting data is read.
#>
$ErrorActionPreference = 'Stop'
$sourceRoot = Split-Path $PSScriptRoot -Parent
$runnerPath = Join-Path $PSScriptRoot 'Run-LiveAccountingTests.ps1'
$testHome = Join-Path ([IO.Path]::GetTempPath()) ('qbd-accounting-tests-' + [guid]::NewGuid().ToString('N'))
$env:QBD_BRIDGE_HOME = Join-Path $testHome 'home'
$module = Import-Module (Join-Path $sourceRoot 'QbdBridge\QbdBridge.psd1') -Force -PassThru
$script:passed = 0
$script:failed = 0
$utf8 = New-Object Text.UTF8Encoding($false)
$repoRoot = Join-Path $testHome 'fixture'
$configPath = Join-Path $testHome 'config.json'
$cliMarker = Join-Path $repoRoot 'cli-starts.log'
$Company = 'offline-fixture'
$ExpectedCompanyPath = Join-Path $testHome 'Fixture Company.qbw'
$junctionPath = Join-Path $testHome 'junction'

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try { Reset-Fixture; & $Body; $script:passed++; Write-Host "  ok    $Name" }
    catch { $script:failed++; Write-Host "  FAIL  $Name`n        $($_.Exception.Message)" }
}
function Assert-Equal {
    param($Expected, $Actual)
    if ("$Expected" -cne "$Actual") { throw "Expected '$Expected', got '$Actual'." }
}
function Assert-Failure {
    param([string]$Pattern, [scriptblock]$Body)
    try { & $Body | Out-Null }
    catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw "Expected '$Pattern', got '$($_.Exception.Message)'." }
        return
    }
    throw "Expected failure matching '$Pattern'."
}
function Assert-NoCli { Assert-Equal $false (Test-Path -LiteralPath $cliMarker) }
function Reset-Fixture {
    $script:runDirectory = Join-Path $testHome ('run-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($script:runDirectory)
    $script:summaryPath = Join-Path $script:runDirectory 'summary.json'
    $script:config = [ordered]@{ configPath = $configPath; home = $env:QBD_BRIDGE_HOME; requestTimeoutSeconds = 1 }
    $script:state = [ordered]@{ configSha256 = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash; backup = $null; steps = [ordered]@{} }
    $script:journalClaim = $null
    if (Test-Path -LiteralPath $cliMarker) { Remove-Item -LiteralPath $cliMarker -Force }
}
function New-FixtureArguments {
    return [ordered]@{ company = $Company; operation = 'journal_entry.add'; data = [ordered]@{ RefNumber = 'offline' }; idempotencyKey = 'offline-key' }
}
function Add-CachedWrite {
    param($Arguments, [string]$Status = 'completed')
    $responsePath = Join-Path $runDirectory 'cached.json'
    [IO.File]::WriteAllText($responsePath, '{"ok":true,"marker":"verified-cache"}', $utf8)
    $state.steps['write'] = [ordered]@{
        name = 'write'; isWrite = $true; status = $Status; expectedFailure = $false; attempt = 1
        requestSha256 = Get-QbdSha256 ('qbd_operation' + "`n" + (ConvertTo-QbdJson $Arguments))
        responseFile = 'cached.json'; responseSha256 = (Get-FileHash -LiteralPath $responsePath -Algorithm SHA256).Hash
    }
}

try {
    [void][IO.Directory]::CreateDirectory($repoRoot)
    [IO.File]::WriteAllText($configPath, '{"fixture":true}', $utf8)
    [IO.File]::WriteAllText((Join-Path $repoRoot 'qbd.ps1'), @'
param([string]$Command, [string]$Tool, [string]$ArgumentsFile)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'cli-starts.log'), "fixture-only`n")
Write-Output '{"ok":true,"marker":"fixture-cli"}'
exit 0
'@, $utf8)

    $tokens = $null; $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($runnerPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw 'The accounting runner does not parse.' }
    $needed = @('Assert-Accounting', 'Assert-QuickBooksClosed', 'Get-PrivateDirectory', 'Write-AccountingJson', 'Save-AccountingState', 'Assert-ConfigUnchanged', 'Get-RunFile', 'Get-EffectiveResult', 'Get-OneRecord', 'Get-Money', 'Assert-Money', 'Invoke-AccountingCli', 'Save-OriginalBackup')
    foreach ($name in $needed) {
        $definitions = @($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -ceq $name })
        if ($definitions.Count -ne 1) { throw "Expected one top-level definition of $name." }
        . ([scriptblock]::Create($definitions[0].Extent.Text))
    }
    # These are the only host-dependent helpers the selected functions may use.
    function Get-QbdQuickBooksProcesses { return @() }
    function Get-QbdIdempotencyRecord { param($Config, $Company, $Key) return $script:journalClaim }
    function Enter-QbdLock { throw 'Unexpected lock attempt: offline tests only verify existing backups.' }
    function Exit-QbdLock { }

    Test-Case 'missing live-write opt-in fails before loading configuration' {
        $copyTests = Join-Path $repoRoot 'tests'
        $copyModule = Join-Path $repoRoot 'QbdBridge'
        [void][IO.Directory]::CreateDirectory($copyTests)
        [void][IO.Directory]::CreateDirectory($copyModule)
        $copyRunner = Join-Path $copyTests 'Run-LiveAccountingTests.ps1'
        Copy-Item -LiteralPath $runnerPath -Destination $copyRunner
        [IO.File]::WriteAllText((Join-Path $copyModule 'QbdBridge.psd1'), "@{ RootModule = 'Fixture.psm1'; FunctionsToExport = @('Get-QbdConfig') }", $utf8)
        [IO.File]::WriteAllText((Join-Path $copyModule 'Fixture.psm1'), @'
function Get-QbdConfig {
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'config-reached.txt'), 'fixture')
    throw 'The offline fixture cannot access configuration or QuickBooks.'
}
Export-ModuleMember -Function Get-QbdConfig
'@, $utf8)
        $start = New-Object Diagnostics.ProcessStartInfo
        $start.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $copyRunner + '" -Company offline-fixture -ExpectedCompanyPath "' + $ExpectedCompanyPath + '" -ExpectedCompanyName "Fixture Company" -OutputDirectory "' + $testHome + '"'
        $start.UseShellExecute = $false; $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($start)
        try {
            $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit(10000)) { throw 'Offline opt-in fixture did not exit.' }
            Assert-Equal $false ($process.ExitCode -eq 0)
            Assert-Equal $true ($stderr.Result -match 'Live accounting tests are disabled')
        }
        finally { $process.Dispose() }
        Assert-Equal $false (Test-Path -LiteralPath (Join-Path $copyModule 'config-reached.txt'))
        Assert-NoCli
    }

    Test-Case 'evidence inside a Git checkout is refused' {
        $checkout = Join-Path $runDirectory 'checkout'
        [void][IO.Directory]::CreateDirectory($checkout)
        [IO.File]::WriteAllText((Join-Path $checkout '.git'), 'gitdir: fixture', $utf8)
        Assert-Failure 'outside every Git checkout' { Get-PrivateDirectory (Join-Path $checkout 'private') }
        Assert-Equal $runDirectory (Get-PrivateDirectory $runDirectory)
        Assert-NoCli
    }

    Test-Case 'one JSON response remains selectable with and without a request ID' {
        $single = ConvertFrom-QbdJson '{"ok":true,"responses":[{"requestID":"company","statusSeverity":"Info","data":{"CompanyRet":[{"CompanyName":"Fixture Company"}]}}]}'
        Assert-Equal 'Fixture Company' (Get-OneRecord $single 'CompanyRet' 'company').CompanyName
        Assert-Equal 'Fixture Company' (Get-OneRecord $single 'CompanyRet').CompanyName
        Assert-Failure 'Expected one successful' { Get-OneRecord $single 'CompanyRet' 'missing' }
        Assert-NoCli
    }

    Test-Case 'money checks preserve bank signs and accept credit magnitudes in PowerShell 5.1' {
        Assert-Money '1,075.00' 1075 'Bank'
        Assert-Failure 'Bank does not equal' { Assert-Money '-1,075.00' 1075 'Bank' }
        Assert-Money '-125.00' 125 'Income' -Magnitude
        Assert-Money '125.00' 125 'Income' -Magnitude
        Assert-Failure 'Income does not equal' { Assert-Money '-124.99' 125 'Income' -Magnitude }
        Assert-Equal $true ((Get-Money '$1,234.50') -eq [decimal]1234.50)
        Assert-Equal $true ((Get-Money '(1,234.50)') -eq [decimal]-1234.50)
        Assert-NoCli
    }

    Test-Case 'evidence through a directory junction is refused' {
        $target = Join-Path $runDirectory 'target'
        [void][IO.Directory]::CreateDirectory($target)
        [void](New-Item -ItemType Junction -Path $junctionPath -Target $target)
        try { Assert-Failure 'junctions or symbolic links' { Get-PrivateDirectory (Join-Path $junctionPath 'evidence') } }
        finally { [IO.Directory]::Delete($junctionPath) }
        Assert-Equal $true (Test-Path -LiteralPath $target -PathType Container)
        Assert-NoCli
    }

    Test-Case 'a completed write returns its verified cached result without a CLI' {
        $arguments = New-FixtureArguments
        Add-CachedWrite $arguments
        $result = Invoke-AccountingCli 'write' 'qbd_operation' $arguments
        Assert-Equal 'verified-cache' $result.marker
        Assert-Equal 1 $state.steps['write'].attempt
        Assert-NoCli
    }

    Test-Case 'changed write arguments or a tampered cached response are refused' {
        $arguments = New-FixtureArguments
        Add-CachedWrite $arguments
        $arguments.data.RefNumber = 'changed'
        Assert-Failure 'Arguments changed' { Invoke-AccountingCli 'write' 'qbd_operation' $arguments }
        $arguments.data.RefNumber = 'offline'
        [IO.File]::WriteAllText((Join-Path $runDirectory 'cached.json'), '{"ok":true,"marker":"tampered"}', $utf8)
        Assert-Failure 'Saved response changed' { Invoke-AccountingCli 'write' 'qbd_operation' $arguments }
        Assert-NoCli
    }

    Test-Case 'uncertain or rejected writes and pending journal claims cannot resend' {
        $arguments = New-FixtureArguments
        foreach ($status in @('running', 'uncertain', 'rejected', 'pending')) {
            Add-CachedWrite $arguments $status
            Assert-Failure 'not confirmed safe to retry' { Invoke-AccountingCli 'write' 'qbd_operation' $arguments }
        }
        Add-CachedWrite $arguments 'unsent'
        $script:journalClaim = [ordered]@{ status = 'pending' }
        Assert-Failure 'still has an idempotency claim' { Invoke-AccountingCli 'write' 'qbd_operation' $arguments }
        Assert-NoCli
    }

    Test-Case 'resume validates the original backup inventory and hash before writes' {
        $backupDirectory = Join-Path $runDirectory 'backup'
        [void][IO.Directory]::CreateDirectory($backupDirectory)
        $backupName = [IO.Path]::GetFileName($ExpectedCompanyPath)
        $backupPath = Join-Path $backupDirectory $backupName
        [IO.File]::WriteAllText($backupPath, 'original offline fixture', $utf8)
        $file = [ordered]@{ name = $backupName; sha256 = (Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash }
        $state.backup = [ordered]@{ files = @($file) }
        $arguments = New-FixtureArguments
        Add-CachedWrite $arguments
        Save-OriginalBackup
        [IO.File]::WriteAllText($backupPath, 'tampered offline fixture', $utf8)
        Assert-Failure 'Original backup hash changed' { Save-OriginalBackup; Invoke-AccountingCli 'next-write' 'qbd_operation' $arguments }
        $state.backup.files = @()
        Assert-Failure 'inventory is empty or invalid' { Save-OriginalBackup }
        $state.backup = $null
        Assert-Failure 'Writes exist without an original backup' { Save-OriginalBackup }
        Assert-NoCli
    }

    Test-Case 'an uncached call can launch only the harmless fixture CLI' {
        $result = Invoke-AccountingCli 'fixture-write' 'qbd_operation' (New-FixtureArguments)
        Assert-Equal 'fixture-cli' $result.marker
        Assert-Equal 'completed' $state.steps['fixture-write'].status
        Assert-Equal 'fixture-only' ([IO.File]::ReadAllText($cliMarker).Trim())
    }
}
finally {
    # Remove a junction without traversing it, then verify the recursive target.
    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    $resolvedHome = [IO.Path]::GetFullPath($testHome)
    if (-not $resolvedHome.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolvedHome) -notlike 'qbd-accounting-tests-*') { throw 'Unsafe accounting-test cleanup path.' }
    if (Test-Path -LiteralPath $junctionPath) { [IO.Directory]::Delete($junctionPath) }
    if (Test-Path -LiteralPath $resolvedHome) { Remove-Item -LiteralPath $resolvedHome -Recurse -Force }
}
Write-Host "Accounting runner: $script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
