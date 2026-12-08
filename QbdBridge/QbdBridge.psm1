# QBD Bridge: agent-facing read/write access to QuickBooks Desktop company files
# through the QuickBooks SDK request processor (QBXML over COM).

$script:QbdModuleRoot = $PSScriptRoot
$script:QbdVersion = '0.1.0'

foreach ($part in 'Common', 'Config', 'Qbxml', 'Operations', 'Journal', 'Session', 'Engine', 'Supervisor', 'Mcp', 'Http', 'Authorize') {
    . (Join-Path $PSScriptRoot "src\$part.ps1")
}

Export-ModuleMember -Function *-Qbd*
