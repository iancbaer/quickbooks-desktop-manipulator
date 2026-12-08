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

function Get-QbdIdempotencyRecord {
    param($Config, [string]$CompanyKey, [string]$Key)
    $path = Get-QbdIdempotencyPath $Config $CompanyKey $Key
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return (ConvertFrom-QbdJson ([IO.File]::ReadAllText($path)))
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
    Write-QbdTextFile -Path (Get-QbdIdempotencyPath $Config $CompanyKey $Key) -Text (ConvertTo-QbdJson $record)
}

function Remove-QbdIdempotencyRecord {
    param($Config, [string]$CompanyKey, [string]$Key)
    $path = Get-QbdIdempotencyPath $Config $CompanyKey $Key
    if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
}

function Get-QbdEnrollment {
    param($Config, [string]$CompanyKey)
    $path = Join-Path $Config.home "enrollment\$CompanyKey.json"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return (ConvertFrom-QbdJson ([IO.File]::ReadAllText($path)))
}

function Set-QbdEnrollment {
    param($Config, [string]$CompanyKey, [System.Collections.IDictionary]$Record)
    Write-QbdTextFile -Path (Join-Path $Config.home "enrollment\$CompanyKey.json") -Text (ConvertTo-QbdJson $Record)
}
