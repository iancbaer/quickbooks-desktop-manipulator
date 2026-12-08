# Shared helpers: property access, JSON, structured errors.

function Get-QbdProp {
    # Reads a property from a hashtable or a ConvertFrom-Json object; $Default when absent.
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}

function Test-QbdMap {
    param($Value)
    return (($Value -is [System.Collections.IDictionary]) -or ($Value -is [System.Management.Automation.PSCustomObject]))
}

function Get-QbdMapEntries {
    # Key/value pairs in their original order. Values stay intact (arrays are not unrolled).
    param($Map)
    $entries = New-Object 'System.Collections.Generic.List[object]'
    if ($Map -is [System.Collections.IDictionary]) {
        foreach ($key in @($Map.Keys)) { $entries.Add([pscustomobject]@{ Key = [string]$key; Value = $Map[$key] }) }
    }
    else {
        foreach ($property in $Map.PSObject.Properties) { $entries.Add([pscustomobject]@{ Key = $property.Name; Value = $property.Value }) }
    }
    return $entries.ToArray()
}

function Test-QbdList {
    param($Value)
    return (($Value -is [System.Collections.IEnumerable]) -and ($Value -isnot [string]) -and -not (Test-QbdMap $Value) -and ($Value -isnot [System.Xml.XmlNode]))
}

function ConvertTo-QbdJson {
    # Compact JSON on one line, ASCII only, so it survives any pipe or console code page.
    param($InputObject)
    $json = ConvertTo-Json -InputObject $InputObject -Depth 64 -Compress
    return [regex]::Replace($json, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}

function ConvertFrom-QbdJson {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { return ConvertFrom-Json -InputObject $Text }
    catch { throw (New-QbdError 'invalid_json' ("The JSON could not be parsed: " + $_.Exception.Message)) }
}

function New-QbdError {
    # Exception carrying a stable error code and an optional hint for the calling agent.
    param([string]$Code, [string]$Message, [string]$Hint)
    $exception = New-Object System.InvalidOperationException($Message)
    $exception.Data['QbdCode'] = $Code
    if ($Hint) { $exception.Data['QbdHint'] = $Hint }
    return $exception
}

# QuickBooks SDK HRESULTs with advice that helps an unattended caller. The message
# QuickBooks itself returned is always passed through unchanged next to the hint.
$script:QbdHResultHints = @{
    '0x80040400' = 'QuickBooks could not parse the QBXML. Nothing was processed. Check element names and element order against the QBXML reference; order matters.'
    '0x80040408' = 'QuickBooks could not be started. Confirm QuickBooks is installed for this Windows user and that this process has the same bitness as the QuickBooks request processor.'
    '0x8004040A' = 'QuickBooks already has a different company file open. Close it, or call the company that is open.'
    '0x80040410' = 'The company file is open in a different mode (single-user or multi-user) than this company is configured for. Change fileMode in the config or close the other session.'
    '0x80040414' = 'A dialog box is open in QuickBooks and blocks SDK access. Someone must dismiss it in the QuickBooks window.'
    '0x80040418' = 'This application has never been approved in this company file. Run "qbd authorize" for the company with the QuickBooks Admin present.'
    '0x8004041A' = 'This application does not have permission for this company file. Run "qbd authorize", or check Edit > Preferences > Integrated Applications in QuickBooks.'
    '0x8004041C' = 'Likely cause: the application is approved but not allowed to log in automatically. In QuickBooks, open Integrated Applications > Properties for this application and allow automatic login, or rerun "qbd authorize".'
    '0x80040420' = 'The QuickBooks user denied access. Rerun "qbd authorize" and approve the request.'
    '0x80040422' = 'This company needs single-user access but another application is already sharing the file.'
    '0x80040440' = 'QuickBooks requires a complex company-file password before unattended SDK login. The application certificate may already be approved. Open the exact company as Admin and have its authorized user complete the normal Sensitive Data Protection Setup, then close QuickBooks normally and run qbd verify. Do not send the password to the bridge or logs. Keep personalData set to NotNeeded unless that access is separately required and authorized.'
}

function ConvertTo-QbdErrorObject {
    # Turns an ErrorRecord into the error object returned to callers.
    param($ErrorRecord)
    $exception = $ErrorRecord.Exception
    while ($exception.InnerException -and (
            ($exception -is [System.Management.Automation.MethodInvocationException]) -or
            ($exception -is [System.Reflection.TargetInvocationException]) -or
            ($exception -is [System.Management.Automation.RuntimeException] -and -not $exception.Data.Contains('QbdCode')))) {
        $exception = $exception.InnerException
    }
    $errorObject = [ordered]@{ code = 'error'; message = $exception.Message }
    if ($exception.Data.Contains('QbdCode')) { $errorObject.code = [string]$exception.Data['QbdCode'] }
    if ($exception.Data.Contains('QbdHint')) { $errorObject.hint = [string]$exception.Data['QbdHint'] }
    if ($exception -is [System.Runtime.InteropServices.COMException]) {
        $hresult = '0x{0:X8}' -f $exception.ErrorCode
        $errorObject.code = 'quickbooks_sdk_error'
        $errorObject.hresult = $hresult
        if ($script:QbdHResultHints.ContainsKey($hresult)) { $errorObject.hint = $script:QbdHResultHints[$hresult] }
    }
    return $errorObject
}

function Get-QbdSha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Write-QbdTextFile {
    # UTF-8 without BOM; creates the folder when needed.
    param([string]$Path, [string]$Text, [switch]$Append)
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $encoding = New-Object System.Text.UTF8Encoding($false)
    if ($Append) { [IO.File]::AppendAllText($Path, $Text, $encoding) }
    else { [IO.File]::WriteAllText($Path, $Text, $encoding) }
}
