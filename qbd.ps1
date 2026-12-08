<#
.SYNOPSIS
QBD Bridge command line. Run it through qbd.cmd so it uses Windows PowerShell 5.1.

.DESCRIPTION
  qbd init                         create the data folder and a starter config
  qbd doctor                       check the setup without contacting QuickBooks
  qbd companies                    list configured companies
  qbd authorize -Company <key>     one-time approval inside QuickBooks (interactive)
  qbd authorize -Company <key> -RequestOnly  request approval without console prompts
  qbd verify -Company <key>        prove unattended access works
  qbd call -Tool <name> [-ArgumentsJson '<json>' | -ArgumentsFile <path>]
  qbd mcp                          MCP server on stdio, for AI agents
  qbd serve [-Port <n>]            local HTTP API
  qbd token-new                    create the HTTP token and print it once
  qbd idempotency-clear -Company <key> -Key <idempotencyKey>
  qbd worker                       internal; started by call, mcp and serve
#>
param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [string]$Company,
    [string]$Tool,
    [string]$ArgumentsJson,
    [string]$ArgumentsFile,
    [string]$Key,
    [int]$Port = 0,
    [switch]$RequestOnly
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    [Console]::Error.WriteLine('qbd: run this with Windows PowerShell 5.1 (use qbd.cmd). PowerShell 7 is not supported.')
    exit 2
}
Import-Module (Join-Path $PSScriptRoot 'QbdBridge\QbdBridge.psd1') -Force
$scriptPath = $MyInvocation.MyCommand.Path

function Write-QbdOut {
    param([string]$Text)
    $writer = New-Object IO.StreamWriter([Console]::OpenStandardOutput(), (New-Object System.Text.UTF8Encoding($false)))
    $writer.NewLine = "`n"
    $writer.WriteLine($Text)
    $writer.Flush()
}

function Invoke-QbdCliTool {
    param([string]$Name, $Arguments)
    $config = Get-QbdConfig
    try {
        $outcome = Invoke-QbdFrontEndTool -Config $config -ScriptPath $scriptPath -Tool $Name -Arguments $Arguments
        Write-QbdOut $outcome.Json
    }
    finally {
        # A one-shot call must release its worker even when a warm session is configured.
        $cleanupSeconds = [int][Math]::Max(0, [Math]::Min(120, [double]$config.requestTimeoutSeconds))
        Stop-QbdWorker -Graceful -GracefulTimeoutSeconds $cleanupSeconds
    }
    if (-not $outcome.Ok) { exit 1 }
}

try {
    switch ($Command) {
        'help' { Get-Help $scriptPath | Out-String | Write-Host }
        'init' { Write-QbdOut (ConvertTo-QbdJson (Initialize-QbdHome)) }
        'doctor' {
            $report = Get-QbdDoctorReport
            Write-QbdOut (ConvertTo-QbdJson $report)
            if (-not $report.ok) { exit 1 }
        }
        'companies' { Write-QbdOut (Invoke-QbdTool -Config (Get-QbdConfig) -Name 'qbd_list_companies' -Arguments $null) }
        'authorize' {
            if ($RequestOnly) { Invoke-QbdCliTool -Name 'qbd_authorization' -Arguments @{ company = $Company; action = 'request' } }
            else { Write-QbdOut (ConvertTo-QbdJson (Invoke-QbdAuthorization -Config (Get-QbdConfig) -CompanyKey $Company)) }
        }
        'verify' { Invoke-QbdCliTool -Name 'qbd_authorization' -Arguments @{ company = $Company; action = 'verify' } }
        'call' {
            if (-not $Tool) { throw (New-QbdError 'invalid_request' 'call needs -Tool.') }
            $text = if ($ArgumentsFile) { [IO.File]::ReadAllText($ArgumentsFile) } elseif ($ArgumentsJson) { $ArgumentsJson } else { '{}' }
            Invoke-QbdCliTool -Name $Tool -Arguments (ConvertFrom-QbdJson $text)
        }
        'mcp' { Start-QbdMcpServer -Config (Get-QbdConfig) -ScriptPath $scriptPath }
        'serve' { Start-QbdHttpServer -Config (Get-QbdConfig) -ScriptPath $scriptPath -Port $Port }
        'worker' { Start-QbdWorkerLoop -Config (Get-QbdConfig) }
        'token-new' {
            $token = New-QbdHttpToken
            Write-Host 'New HTTP token (shown once; it is stored encrypted for this Windows user):'
            Write-Host $token
        }
        'idempotency-clear' {
            if (-not $Company -or -not $Key) { throw (New-QbdError 'invalid_request' 'idempotency-clear needs -Company and -Key.') }
            $config = Get-QbdConfig
            [void](Get-QbdCompany $config $Company)
            Remove-QbdIdempotencyRecord $config $Company $Key
            Write-QbdOut (ConvertTo-QbdJson ([ordered]@{ ok = $true; cleared = $Key }))
        }
        default { throw (New-QbdError 'unknown_command' "Unknown command '$Command'. Run: qbd help") }
    }
}
catch {
    Write-QbdOut (ConvertTo-QbdJson ([ordered]@{ ok = $false; error = (ConvertTo-QbdErrorObject $_) }))
    exit 1
}
