<#
.SYNOPSIS
Registers a scheduled task that keeps the QBD Bridge HTTP service running.

.DESCRIPTION
The task starts "qbd serve" when the current Windows user logs on, with no visible
window, and restarts it if it stops. It runs as that user, in that user's desktop
session, because QuickBooks ties unattended login to the Windows user who approved
the application and needs a desktop session to start in.

For a machine nobody sits at, configure Windows to log this user on automatically
at boot. Running QuickBooks from a session-less service account is not supported
by Intuit and is not what this script sets up.

Run "qbd token-new" before starting the task. Remove it with -Unregister.
#>
param(
    [string]$TaskName = 'QBD Bridge',
    [int]$Port = 0,
    [switch]$X86,
    [switch]$Unregister
)

$ErrorActionPreference = 'Stop'
if ($Unregister) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed scheduled task '$TaskName'."
    return
}

$repoRoot = Split-Path $PSScriptRoot -Parent
$script = Join-Path $repoRoot 'qbd.ps1'
$systemFolder = if ($X86) { 'SysWOW64' } else { 'System32' }
$powershell = Join-Path $env:SystemRoot "$systemFolder\WindowsPowerShell\v1.0\powershell.exe"
$arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $script + '" serve'
if ($Port -gt 0) { $arguments += " -Port $Port" }

$user = "$env:USERDOMAIN\$env:USERNAME"
$action = New-ScheduledTaskAction -Execute $powershell -Argument $arguments -WorkingDirectory $repoRoot
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Write-Host "Registered scheduled task '$TaskName' for $user. It starts at the next logon."
Write-Host "Start it now with:  Start-ScheduledTask -TaskName '$TaskName'"
