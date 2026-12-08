# Audit log and idempotency records. Both live in the data folder, outside the
# source tree, because they hold accounting data.

function Write-QbdAudit {
    # One JSON line per call. Never lets a logging failure break the call itself.
    param($Config, [System.Collections.IDictionary]$Entry)
    try {
        $record = [ordered]@{ time = (Get-Date).ToUniversalTime().ToString('o'); user = "$env:USERDOMAIN\$env:USERNAME"; computer = $env:COMPUTERNAME }
        foreach ($key in $Entry.Keys) { $record[$key] = $Entry[$key] }
        $path = Join-Path $Config.home ('audit\' + (Get-Date).ToUniversalTime().ToString('yyyy-MM') + '.jsonl')
        Write-QbdTextFile -Path $path -Text ((ConvertTo-QbdJson $record) + "`n") -Append
    }
    catch { [Console]::Error.WriteLine('qbd: audit log write failed: ' + $_.Exception.Message) }
}

function Save-QbdAuditPayload {
    # Keeps the exact request and response XML for a call. Returns the file stem.
    param($Config, [string]$CompanyKey, [string]$CallId, [string]$RequestXml, [string]$ResponseXml)
    try {
        $stem = Join-Path $Config.home ("audit\payloads\$CompanyKey\$CallId")
        if ($RequestXml) { Write-QbdTextFile -Path "$stem.request.xml" -Text $RequestXml }
        if ($ResponseXml) { Write-QbdTextFile -Path "$stem.response.xml" -Text $ResponseXml }
        return $stem
    }
    catch {
        [Console]::Error.WriteLine('qbd: audit payload write failed: ' + $_.Exception.Message)
        return $null
    }
}

function Get-QbdIdempotencyPath {
    param($Config, [string]$CompanyKey, [string]$Key)
    return (Join-Path $Config.home ("idempotency\$CompanyKey\" + (Get-QbdSha256 $Key) + '.json'))
}

function Enter-QbdIdempotencyLock {
    # Serialize the entire check/claim/send/record cycle, independently of a warm
    # QuickBooks session. The path scopes the key to its data folder; Global also
    # protects callers running in another Windows logon session. Mutex ownership
    # is reentrant, so journal helpers can safely run inside an engine-held lock.
    param($Config, [string]$CompanyKey, [string]$Key, [int]$TimeoutMilliseconds = -1)
    $path = [IO.Path]::GetFullPath((Get-QbdIdempotencyPath $Config $CompanyKey $Key)).ToLowerInvariant()
    $mutex = New-Object Threading.Mutex($false, ('Global\QbdBridge.Idempotency.' + (Get-QbdSha256 $path)))
    if ($TimeoutMilliseconds -lt 0) { $TimeoutMilliseconds = [Math]::Max(0, [int]$Config.lockWaitSeconds * 1000) }
    $held = $false
    try {
        try { $held = $mutex.WaitOne($TimeoutMilliseconds) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) {
            throw (New-QbdError 'idempotency_busy' "Another call is using idempotencyKey '$Key'." 'Wait for that call to finish, then retry with the same key. Do not clear an active key.')
        }
        return $mutex
    }
    catch { $mutex.Dispose(); throw }
}

function Exit-QbdIdempotencyLock {
    param([Threading.Mutex]$Lock)
    if ($null -eq $Lock) { return }
    try { $Lock.ReleaseMutex() }
    finally { $Lock.Dispose() }
}

function Get-QbdIdempotencyRecord {
    param($Config, [string]$CompanyKey, [string]$Key)
    $lock = Enter-QbdIdempotencyLock $Config $CompanyKey $Key
    try {
        $path = Get-QbdIdempotencyPath $Config $CompanyKey $Key
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        $record = ConvertFrom-QbdJson ([IO.File]::ReadAllText($path))
        if ($null -eq $record) {
            throw (New-QbdError 'idempotency_record_invalid' "The record for idempotencyKey '$Key' is empty." 'Its outcome cannot be established. Query QuickBooks before an administrator clears the key; do not resend under a new key.')
        }
        return $record
    }
    finally { Exit-QbdIdempotencyLock $lock }
}

function Set-QbdIdempotencyRecord {
    # state: pending (sent or about to be sent, outcome not recorded) or complete.
    param($Config, [string]$CompanyKey, [string]$Key, [string]$RequestSha256, [string]$State, [string]$ResultJson)
    $record = [ordered]@{
        key           = $Key
        requestSha256 = $RequestSha256
        state         = $State
        updatedAt     = (Get-Date).ToUniversalTime().ToString('o')
        resultJson    = $ResultJson
    }
    $lock = Enter-QbdIdempotencyLock $Config $CompanyKey $Key
    try {
        # Never truncate the existing pending record while recording completion.
        # A killed worker leaves either the old pending record or the full result.
        $path = Get-QbdIdempotencyPath $Config $CompanyKey $Key
        $temporaryPath = $path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            Write-QbdTextFile -Path $temporaryPath -Text (ConvertTo-QbdJson $record)
            if ([IO.File]::Exists($path)) { [IO.File]::Replace($temporaryPath, $path, [NullString]::Value) }
            else { [IO.File]::Move($temporaryPath, $path) }
        }
        finally { if ([IO.File]::Exists($temporaryPath)) { [IO.File]::Delete($temporaryPath) } }
    }
    finally { Exit-QbdIdempotencyLock $lock }
}

function Remove-QbdIdempotencyRecord {
    param($Config, [string]$CompanyKey, [string]$Key)
    # Administrative clear must not erase a claim belonging to an in-flight call.
    # Engine cleanup is reentrant and can remove its own unsent request safely.
    $lock = Enter-QbdIdempotencyLock $Config $CompanyKey $Key -TimeoutMilliseconds 0
    try {
        $path = Get-QbdIdempotencyPath $Config $CompanyKey $Key
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
    }
    finally { Exit-QbdIdempotencyLock $lock }
}

function Enter-QbdEnrollmentLock {
    # Protect short metadata updates, never the blocking SDK call itself.
    param($Config, [string]$CompanyKey)
    [void](Get-QbdCompany $Config $CompanyKey)
    $path = [IO.Path]::GetFullPath((Join-Path $Config.home "enrollment\$CompanyKey.json")).ToLowerInvariant()
    $mutex = New-Object Threading.Mutex($false, ('Global\QbdBridge.Enrollment.' + (Get-QbdSha256 $path)))
    try {
        try { $held = $mutex.WaitOne([Math]::Max(0, [int]$Config.lockWaitSeconds * 1000)) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw (New-QbdError 'enrollment_busy' 'Another process is updating company authorization metadata. Retry after it completes.') }
        return $mutex
    }
    catch { $mutex.Dispose(); throw }
}

function Exit-QbdEnrollmentLock {
    param([Threading.Mutex]$Lock)
    try { $Lock.ReleaseMutex() }
    finally { $Lock.Dispose() }
}

function Get-QbdEnrollment {
    param($Config, [string]$CompanyKey)
    $lock = Enter-QbdEnrollmentLock $Config $CompanyKey
    try {
        $path = Join-Path $Config.home "enrollment\$CompanyKey.json"
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        return (ConvertFrom-QbdJson ([IO.File]::ReadAllText($path)))
    }
    finally { Exit-QbdEnrollmentLock $lock }
}

function Set-QbdEnrollment {
    param($Config, [string]$CompanyKey, [System.Collections.IDictionary]$Record)
    $lock = Enter-QbdEnrollmentLock $Config $CompanyKey
    try {
        $path = Join-Path $Config.home "enrollment\$CompanyKey.json"
        $temporaryPath = $path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            Write-QbdTextFile -Path $temporaryPath -Text (ConvertTo-QbdJson $Record)
            if ([IO.File]::Exists($path)) { [IO.File]::Replace($temporaryPath, $path, [NullString]::Value) }
            else { [IO.File]::Move($temporaryPath, $path) }
        }
        finally { if ([IO.File]::Exists($temporaryPath)) { [IO.File]::Delete($temporaryPath) } }
    }
    finally { Exit-QbdEnrollmentLock $lock }
}
