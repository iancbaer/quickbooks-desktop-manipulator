<#
.SYNOPSIS
Read-only native window inventory for one running QuickBooks Desktop process.

.DESCRIPTION
Lists top-level and child window handles, classes, titles, visibility, enabled
state, and parent/owner handles, including windows hidden from the desktop UI.
Enumeration has node, depth, visit-count, and elapsed-time limits. Child control
text is not read: only top-level windows and dialog/form windows have titles.
Never reads edit values, sends messages or input, shows/closes windows, starts or
stops a process, changes permissions, or contacts the QuickBooks SDK.
Output is JSON on stdout only and may include the company name in window titles.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateRange(1, 2147483647)][int]$ProcessId,
    [ValidateRange(1, 2000)][int]$MaxNodes = 300,
    [ValidateRange(1, 50)][int]$MaxDepth = 12,
    [ValidateRange(100, 10000)][int]$TimeoutMilliseconds = 5000
)
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this diagnostic with Windows PowerShell 5.1.' }
$targetProcess = Get-Process -Id $ProcessId -ErrorAction Stop
if ($targetProcess.ProcessName -notmatch '^QBW(32|64)?$') { throw 'The selected process is not QuickBooks Desktop.' }
$processStartedAt = $targetProcess.StartTime.ToUniversalTime()

if (-not ('QbdBridge.Diagnostics.NativeWindowInventory' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace QbdBridge.Diagnostics {
    public sealed class NativeWindowRecord {
        public long Handle;
        public long ParentHandle;
        public long OwnerHandle;
        public string ClassName;
        public string Title;
        public bool TitleRead;
        public bool Visible;
        public bool Enabled;
        public bool TopLevel;
        public int Depth;
    }
    public sealed class NativeWindowSnapshot {
        public List<NativeWindowRecord> Windows = new List<NativeWindowRecord>();
        public int Visited;
        public bool Truncated;
        public long DurationMilliseconds;
    }
    public static class NativeWindowInventory {
        private delegate bool EnumProc(IntPtr window, IntPtr parameter);
        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc callback, IntPtr parameter);
        [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr parent, EnumProc callback, IntPtr parameter);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr window, StringBuilder text, int maxCount);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr window, StringBuilder text, int maxCount);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] private static extern bool IsWindowEnabled(IntPtr window);
        [DllImport("user32.dll")] private static extern IntPtr GetParent(IntPtr window);
        [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr window, uint command);

        public static NativeWindowSnapshot Read(int processId, int maxNodes, int maxDepth, int timeoutMilliseconds) {
            var result = new NativeWindowSnapshot();
            var roots = new List<IntPtr>();
            var seen = new HashSet<IntPtr>();
            var timer = Stopwatch.StartNew();
            int maxVisits = Math.Min(100000, Math.Max(1000, maxNodes * 50));
            Func<bool> canVisit = delegate {
                if (result.Windows.Count >= maxNodes || result.Visited >= maxVisits || timer.ElapsedMilliseconds >= timeoutMilliseconds) {
                    result.Truncated = true;
                    return false;
                }
                result.Visited++;
                return true;
            };
            Action<IntPtr, bool, int> add = delegate(IntPtr window, bool topLevel, int depth) {
                if (!seen.Add(window)) return;
                var classText = new StringBuilder(256);
                GetClassName(window, classText, classText.Capacity);
                string className = classText.ToString();
                // Read caption metadata only. Never request control text, edit
                // values, WM_GETTEXT, UIA ValuePattern, or password contents.
                bool editableClass = className.IndexOf("edit", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    className.IndexOf("combo", StringComparison.OrdinalIgnoreCase) >= 0;
                bool readTitle = !editableClass && (topLevel || className == "#32770" || className.Equals("MauiForm", StringComparison.OrdinalIgnoreCase));
                var title = new StringBuilder(1024);
                if (readTitle) GetWindowText(window, title, title.Capacity);
                result.Windows.Add(new NativeWindowRecord {
                    Handle = window.ToInt64(), ParentHandle = GetParent(window).ToInt64(),
                    OwnerHandle = GetWindow(window, 4).ToInt64(), ClassName = className,
                    Title = readTitle ? title.ToString() : null, TitleRead = readTitle,
                    Visible = IsWindowVisible(window), Enabled = IsWindowEnabled(window),
                    TopLevel = topLevel, Depth = depth
                });
            };
            EnumProc rootCallback = delegate(IntPtr window, IntPtr unused) {
                if (!canVisit()) return false;
                uint owner;
                GetWindowThreadProcessId(window, out owner);
                if (owner == (uint)processId) { roots.Add(window); add(window, true, 0); }
                return true;
            };
            EnumWindows(rootCallback, IntPtr.Zero);
            foreach (IntPtr root in roots) {
                if (result.Truncated) break;
                EnumProc childCallback = delegate(IntPtr window, IntPtr unused) {
                    if (!canVisit()) return false;
                    uint owner;
                    GetWindowThreadProcessId(window, out owner);
                    if (owner != (uint)processId) return true;
                    int depth = 1;
                    IntPtr ancestor = GetParent(window);
                    while (ancestor != IntPtr.Zero && ancestor != root && depth <= maxDepth) {
                        depth++;
                        ancestor = GetParent(ancestor);
                    }
                    if (depth > maxDepth) { result.Truncated = true; return true; }
                    add(window, false, depth);
                    return true;
                };
                EnumChildWindows(root, childCallback, IntPtr.Zero);
            }
            result.DurationMilliseconds = timer.ElapsedMilliseconds;
            return result;
        }
    }
}
'@
}
$snapshot = [QbdBridge.Diagnostics.NativeWindowInventory]::Read($ProcessId, $MaxNodes, $MaxDepth, $TimeoutMilliseconds)
$currentProcess = Get-Process -Id $ProcessId -ErrorAction Stop
if ($currentProcess.StartTime.ToUniversalTime() -ne $processStartedAt -or $currentProcess.ProcessName -notmatch '^QBW(32|64)?$') {
    throw 'The selected process changed during inspection. Refresh the process inventory and retry.'
}
[ordered]@{
    observedAt = [datetime]::UtcNow.ToString('o')
    processId = $ProcessId
    processName = $currentProcess.ProcessName
    processStartedAt = $processStartedAt.ToString('o')
    truncated = $snapshot.Truncated
    visited = $snapshot.Visited
    durationMilliseconds = $snapshot.DurationMilliseconds
    parentNote = 'For a top-level owned window, ParentHandle can be its owner; OwnerHandle explicitly reports GW_OWNER.'
    windows = @($snapshot.Windows.ToArray())
} | ConvertTo-Json -Depth 6
