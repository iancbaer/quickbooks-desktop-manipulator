<#
.SYNOPSIS
Read-only UI Automation snapshot of one observed QuickBooks approval dialog.

.DESCRIPTION
Supply a running QuickBooks process ID and the exact observed window title.
Searches that process's top-level roots and descendant Window controls. An
optional RootWindowHandle scopes discovery to one already-observed QB window.
Prints control names/types and enabled/focus state to JSON, using the raw UIA tree.
Does not read edit values, press keys, click, invoke patterns, enable controls,
change permissions, start QuickBooks, or contact its SDK. Output is not saved.
Use normal QuickBooks UI approval; this helper only diagnoses a disabled field.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateRange(1, 2147483647)][int]$ProcessId,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$WindowTitle,
    [long]$RootWindowHandle = 0,
    [ValidateRange(1, 1000)][int]$MaxNodes = 200,
    [ValidateRange(1, 20)][int]$MaxDepth = 10
)
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this diagnostic with Windows PowerShell 5.1.' }
$targetProcess = Get-Process -Id $ProcessId -ErrorAction Stop
if ($targetProcess.ProcessName -notmatch '^QBW(32|64)?$') { throw 'The selected process is not QuickBooks Desktop.' }
if ($WindowTitle -notmatch '(?i)(application|certificate|permission|confirm)') {
    throw 'Use the exact observed approval-dialog title, not the company workspace or login window.'
}
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$processCondition = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
if ($RootWindowHandle -ne 0) {
    $rootWindow = [System.Windows.Automation.AutomationElement]::FromHandle([intptr]$RootWindowHandle)
    if ($null -eq $rootWindow -or $rootWindow.Current.ProcessId -ne $ProcessId) {
        throw 'The supplied root handle does not belong to the selected QuickBooks process.'
    }
    $candidateRoots = @($rootWindow)
}
else {
    $candidateRoots = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children, $processCondition))
}
$titleCondition = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::NameProperty, $WindowTitle)
$windowCondition = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Window)
$dialogCondition = [System.Windows.Automation.AndCondition]::new(
    [System.Windows.Automation.Condition[]]@($processCondition, $titleCondition, $windowCondition))
$matchingWindows = New-Object 'System.Collections.Generic.List[System.Windows.Automation.AutomationElement]'
$seenWindows = New-Object 'System.Collections.Generic.HashSet[string]'
function Add-MatchingDialog {
    param([System.Windows.Automation.AutomationElement]$Element)
    $current = $Element.Current
    if ($current.ProcessId -ne $ProcessId -or $current.Name -cne $WindowTitle -or
        $current.ControlType -ne [System.Windows.Automation.ControlType]::Window) { return }
    $key = if ($current.NativeWindowHandle -ne 0) { 'handle:' + $current.NativeWindowHandle } else { 'runtime:' + ($Element.GetRuntimeId() -join '.') }
    if ($seenWindows.Add($key)) { $matchingWindows.Add($Element) }
}
foreach ($rootWindow in $candidateRoots) {
    Add-MatchingDialog $rootWindow
    # Modal dialogs can be children of the main QB window in UIA, rather than
    # children of the desktop root. Never scan descendants of unrelated apps.
    foreach ($dialog in $rootWindow.FindAll([System.Windows.Automation.TreeScope]::Descendants, $dialogCondition)) {
        Add-MatchingDialog $dialog
    }
}
if ($matchingWindows.Count -ne 1) {
    throw "Expected exactly one QuickBooks window with the supplied title; found $($matchingWindows.Count). Observe the current dialog and retry."
}
$walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
$snapshotState = @{ nodes = (New-Object 'System.Collections.Generic.List[object]'); truncated = $false }
function Read-DialogNode {
    param([System.Windows.Automation.AutomationElement]$Element, [int]$Depth)
    if ($snapshotState.nodes.Count -ge $MaxNodes) { $snapshotState.truncated = $true; return }
    $current = $Element.Current
    # Never request ValuePattern or password/edit contents.
    $snapshotState.nodes.Add([ordered]@{
        depth = $Depth
        name = if ($current.IsPassword) { '[password control]' } else { $current.Name }
        automationId = $current.AutomationId
        controlType = $current.ControlType.ProgrammaticName
        enabled = $current.IsEnabled
        keyboardFocusable = $current.IsKeyboardFocusable
        hasKeyboardFocus = $current.HasKeyboardFocus
        offscreen = $current.IsOffscreen
    })
    $child = $walker.GetFirstChild($Element)
    if ($Depth -ge $MaxDepth) {
        if ($null -ne $child) { $snapshotState.truncated = $true }
        return
    }
    while ($null -ne $child) {
        Read-DialogNode -Element $child -Depth ($Depth + 1)
        if ($snapshotState.nodes.Count -ge $MaxNodes) { $snapshotState.truncated = $true; break }
        $child = $walker.GetNextSibling($child)
    }
}
try { Read-DialogNode -Element $matchingWindows[0] -Depth 0 }
catch { throw "The dialog changed or UI Automation could not read it. Observe the current window and retry. $($_.Exception.Message)" }
[ordered]@{
    observedAt = [datetime]::UtcNow.ToString('o')
    processId = $ProcessId
    windowTitle = $WindowTitle
    truncated = $snapshotState.truncated
    controls = @($snapshotState.nodes.ToArray())
} | ConvertTo-Json -Depth 8
