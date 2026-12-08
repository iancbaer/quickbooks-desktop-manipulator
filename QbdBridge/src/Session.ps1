# The only file that talks to QuickBooks. It drives the QuickBooks SDK request
# processor (QBXMLRP2) through the interop assembly that ships with QuickBooks.
#
# Rules carried over from the proven read-only extractor:
#   - same application name and same exact company path on every connection;
#   - unattended mode is required, so QuickBooks never waits on a login prompt;
#   - EndSession, CloseConnection and COM release always run, even after a failure;
#   - this code never terminates a QuickBooks process.

$script:QbdSession = $null
$script:QbdMutex = $null
$script:QbdInteropReady = $false

function Find-QbdInteropPath {
    param($Config)
    if ($Config.interopPath) {
        if (-not (Test-Path -LiteralPath $Config.interopPath -PathType Leaf)) {
            throw (New-QbdError 'interop_missing' "interopPath does not exist: $($Config.interopPath)")
        }
        return [string]$Config.interopPath
    }
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:CommonProgramFiles, ${env:CommonProgramFiles(x86)}) |
        Where-Object { $_ } | Select-Object -Unique
    $found = foreach ($root in $roots) {
        $intuit = Join-Path $root 'Intuit'
        if (Test-Path -LiteralPath $intuit) {
            Get-ChildItem -LiteralPath $intuit -Filter 'Interop.QBXMLRP2Lib.dll' -Recurse -Depth 3 -File -ErrorAction SilentlyContinue
        }
    }
    $best = $found | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($null -eq $best) {
        throw (New-QbdError 'interop_missing' 'Interop.QBXMLRP2Lib.dll was not found under the Intuit program folders.' 'It ships in the QuickBooks install folder and with the QuickBooks SDK. Set interopPath in the config to its full path.')
    }
    return $best.FullName
}

function Initialize-QbdInterop {
    param($Config)
    if ($script:QbdInteropReady) { return }
    $path = Find-QbdInteropPath $Config
    if (-not ('Interop.QBXMLRP2Lib.RequestProcessor2Class' -as [type])) { Add-Type -Path $path }
    if (-not ('QbdAuthHelper' -as [type])) {
        # AuthPreferences lives on IRequestProcessor4, which needs an explicit cast.
        Add-Type -ReferencedAssemblies $path -TypeDefinition @'
public static class QbdAuthHelper {
    public static void Configure(Interop.QBXMLRP2Lib.RequestProcessor2Class processor, bool readOnly, string personalData) {
        Interop.QBXMLRP2Lib.IRequestProcessor4 processor4 = (Interop.QBXMLRP2Lib.IRequestProcessor4)processor;
        Interop.QBXMLRP2Lib.IAuthPreferences preferences = processor4.AuthPreferences;
        try {
            preferences.PutIsReadOnly(readOnly);
            preferences.PutUnattendedModePref(Interop.QBXMLRP2Lib.QBXMLRPUnattendedModePrefType.umpRequired);
            preferences.PutPersonalDataPref((Interop.QBXMLRP2Lib.QBXMLRPPersonalDataPrefType)System.Enum.Parse(
                typeof(Interop.QBXMLRP2Lib.QBXMLRPPersonalDataPrefType), "pdp" + personalData));
        } finally {
            if (System.Runtime.InteropServices.Marshal.IsComObject(preferences))
                System.Runtime.InteropServices.Marshal.ReleaseComObject(preferences);
        }
    }
}
'@
    }
    $script:QbdInteropReady = $true
}

function Get-QbdQuickBooksProcesses {
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^QBW(32|64)?$' })
}

function Wait-QbdQuickBooksExit {
    # True when no QuickBooks desktop process remains. Never terminates anything.
    param([int]$TimeoutSeconds = 90)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        if ((Get-QbdQuickBooksProcesses).Count -eq 0) { return $true }
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { return $false }
        Start-Sleep -Milliseconds 500
    }
}

function Enter-QbdLock {
    # One bridge process at a time may hold a QuickBooks session for this Windows session.
    param($Config)
    if ($null -ne $script:QbdMutex) { return }
    $mutex = New-Object Threading.Mutex($false, 'Local\QbdBridge.QuickBooksSession')
    $held = $false
    try { $held = $mutex.WaitOne([int]$Config.lockWaitSeconds * 1000) }
    catch [Threading.AbandonedMutexException] { $held = $true }
    if (-not $held) {
        $mutex.Dispose()
        throw (New-QbdError 'busy' 'Another QBD Bridge process is using QuickBooks.' 'Retry shortly. If a bridge service keeps a warm session, send requests through that service or lower sessionIdleSeconds.')
    }
    $script:QbdMutex = $mutex
}

function Exit-QbdLock {
    if ($null -eq $script:QbdMutex) { return }
    try { $script:QbdMutex.ReleaseMutex() } catch { }
    $script:QbdMutex.Dispose()
    $script:QbdMutex = $null
}

function Get-QbdSessionInfo {
    if ($null -eq $script:QbdSession) { return [ordered]@{ open = $false } }
    return [ordered]@{
        open         = $true
        company      = $script:QbdSession.CompanyKey
        qbxmlVersion = $script:QbdSession.Version
        openedAt     = $script:QbdSession.OpenedAt.ToUniversalTime().ToString('o')
        idleSeconds  = [int]((Get-Date) - $script:QbdSession.LastUsed).TotalSeconds
    }
}

function Open-QbdSession {
    # Returns the open session for the company, reusing a warm one when it matches.
    # -UseOpenCompany attaches to whatever company a person has open in QuickBooks;
    # only the authorization wizard uses it.
    param($Config, $Company, [switch]$UseOpenCompany)

    if ($null -ne $script:QbdSession) {
        if (-not $UseOpenCompany -and -not $script:QbdSession.UseOpenCompany -and $script:QbdSession.CompanyKey -eq $Company.key) {
            $script:QbdSession.LastUsed = Get-Date
            return $script:QbdSession
        }
        [void](Close-QbdSession -Config $Config)
    }

    Enter-QbdLock $Config
    $state = @{
        Processor      = $null
        Ticket         = $null
        ConnectionOpen = $false
        CompanyKey     = $Company.key
        Version        = $null
        ColdStart      = ((Get-QbdQuickBooksProcesses).Count -eq 0)
        UseOpenCompany = [bool]$UseOpenCompany
        OpenedAt       = Get-Date
        LastUsed       = Get-Date
    }
    $script:QbdSession = $state
    try {
        if (-not $UseOpenCompany) {
            if (-not (Test-Path -LiteralPath $Company.path -PathType Leaf)) {
                throw (New-QbdError 'company_file_missing' "Company file not found: $($Company.path)")
            }
            if ($Config.refuseIfQuickBooksRunning -and -not $state.ColdStart) {
                throw (New-QbdError 'quickbooks_running' 'QuickBooks is already running and refuseIfQuickBooksRunning is set.' 'Close QuickBooks normally, then retry.')
            }
        }
        Initialize-QbdInterop $Config
        $processor = New-Object Interop.QBXMLRP2Lib.RequestProcessor2Class
        $state.Processor = $processor
        [QbdAuthHelper]::Configure($processor, ($Company.access -ne 'readwrite'), [string]$Company.personalData)
        # Connection type 1 = local QuickBooks Desktop, no UI launch.
        $processor.OpenConnection2([string]$Config.appId, [string]$Config.applicationName, 1)
        $state.ConnectionOpen = $true
        # File mode 0 = single user, 1 = multi user, 2 = whatever is already open.
        if ($UseOpenCompany) { $state.Ticket = $processor.BeginSession('', 2) }
        else {
            $mode = if ($Company.fileMode -eq 'MultiUser') { 1 } else { 0 }
            $state.Ticket = $processor.BeginSession([string]$Company.path, $mode)
        }
        $versions = @($processor.QBXMLVersionsForSession($state.Ticket))
        $state.Version = ($versions | ForEach-Object { [version]$_ } | Sort-Object -Descending | Select-Object -First 1).ToString(2)
    }
    catch {
        $failure = $_
        [void](Close-QbdSession -Config $Config)
        throw $failure
    }
    return $state
}

function Close-QbdSession {
    # Ends the session, closes the connection and releases COM. Each step runs even
    # when an earlier one failed. Returns what happened; never throws.
    param($Config, [switch]$SkipExitWait)
    $report = [ordered]@{ hadSession = $false; errors = (New-Object 'System.Collections.Generic.List[object]'); quickBooksExited = $null }
    $state = $script:QbdSession
    $script:QbdSession = $null
    try {
        if ($null -eq $state) { return $report }
        $report.hadSession = $true
        $processor = $state.Processor
        if ($null -ne $processor) {
            if ($state.Ticket) {
                try { [void]$processor.EndSession($state.Ticket) } catch { $report.errors.Add('EndSession: ' + $_.Exception.Message) }
            }
            if ($state.ConnectionOpen) {
                try { [void]$processor.CloseConnection() } catch { $report.errors.Add('CloseConnection: ' + $_.Exception.Message) }
            }
            try { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($processor) } catch { $report.errors.Add('ReleaseComObject: ' + $_.Exception.Message) }
            # QuickBooks started for us should exit by itself once the session is released.
            if ($state.ColdStart -and -not $state.UseOpenCompany -and -not $SkipExitWait) {
                $timeout = if ($Config) { [int]$Config.shutdownTimeoutSeconds } else { 90 }
                $report.quickBooksExited = Wait-QbdQuickBooksExit -TimeoutSeconds $timeout
            }
        }
    }
    finally { Exit-QbdLock }
    return $report
}
