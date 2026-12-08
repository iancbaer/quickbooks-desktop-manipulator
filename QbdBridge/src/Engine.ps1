# The engine: policy checks, idempotency, the QuickBooks call, audit, and the
# tool surface shared by the CLI, the MCP server and the HTTP API.

function Test-QbdRequestPolicy {
    # Throws when the company's policy does not allow these requests.
    param($Config, $Company, [string[]]$Names, [string]$Mode)
    if ($Names.Count -gt $Config.maxRequestsPerCall) {
        throw (New-QbdError 'too_many_requests' "A call may hold at most $($Config.maxRequestsPerCall) requests; this one has $($Names.Count).")
    }
    foreach ($name in $Names) {
        $kind = Get-QbdRequestKind $name
        if ($Mode -eq 'query' -and $kind -ne 'read') {
            throw (New-QbdError 'not_a_query' "$name changes data, so qbd_query refuses it." 'Use qbd_write for requests that add, change, void or delete.')
        }
        if ($kind -ne 'read' -and $Company.access -ne 'readwrite') {
            throw (New-QbdError 'read_only_company' "Company '$($Company.key)' is configured read-only, so $name is refused." 'An administrator must set access to readwrite in the config and rerun "qbd authorize" for this company.')
        }
        if ($kind -eq 'destructive' -and -not $Company.allowDelete) {
            throw (New-QbdError 'destructive_not_allowed' "$name deletes, voids or merges records and allowDelete is off for company '$($Company.key)'." 'An administrator must set allowDelete to true in the config.')
        }
        if ($Company.denyRequests -ccontains $name) {
            throw (New-QbdError 'request_denied' "$name is on the deny list for company '$($Company.key)'.")
        }
        if ($null -ne $Company.allowRequests -and $kind -ne 'read' -and ($Company.allowRequests -cnotcontains $name)) {
            throw (New-QbdError 'request_denied' "$name is not on the allow list for company '$($Company.key)'." ('Allowed write requests: ' + ($Company.allowRequests -join ', ')))
        }
    }
}

function Invoke-QbdCompanyRequest {
    # Runs one QBXML message set against one company. Returns a result object.
    param(
        $Config,
        [string]$CompanyKey,
        [System.Xml.XmlDocument]$Doc,
        [ValidateSet('query', 'write')][string]$Mode,
        [string]$Tool,
        [string]$IdempotencyKey,
        [bool]$DryRun = $false,
        [bool]$IncludeRawReport = $false,
        [bool]$KeepSession = $false
    )
    $company = Get-QbdCompany $Config $CompanyKey
    $names = @(Get-QbdRequestNames $Doc)
    if ($names.Count -eq 0) { throw (New-QbdError 'invalid_request' 'The message set holds no requests.') }
    Test-QbdRequestPolicy -Config $Config -Company $company -Names $names -Mode $Mode
    $kinds = @($names | ForEach-Object { Get-QbdRequestKind $_ })
    $changesData = @($kinds | Where-Object { $_ -ne 'read' }).Count -gt 0
    $kind = if ($kinds -contains 'destructive') { 'destructive' } elseif ($changesData) { 'write' } else { 'read' }
    $requestSha = Get-QbdSha256 $Doc.DocumentElement.OuterXml

    if ($DryRun) {
        return [ordered]@{
            ok = $true; dryRun = $true; company = $CompanyKey; kind = $kind; requests = $names
            note = 'Nothing was sent to QuickBooks. The qbxml version shown is the configured default; the live call uses the highest version the company file supports.'
            qbxml = Format-QbdEnvelope $Doc $Config.defaultQbxmlVersion
        }
    }

    $idempotencyLock = $null
    try {
        if ($changesData) {
            if ([string]::IsNullOrWhiteSpace($IdempotencyKey)) {
                throw (New-QbdError 'idempotency_key_required' 'A call that changes data needs an idempotencyKey.' 'Choose a unique key for this business action, for example "invoice-2026-0042". Reuse the same key when retrying the same action.')
            }
            $idempotencyLock = Enter-QbdIdempotencyLock $Config $CompanyKey $IdempotencyKey
            $existing = Get-QbdIdempotencyRecord $Config $CompanyKey $IdempotencyKey
            if ($null -ne $existing) {
                if ($existing.requestSha256 -ne $requestSha) {
                    throw (New-QbdError 'idempotency_key_reused' "idempotencyKey '$IdempotencyKey' was already used for a different request." 'Use a new key for a new action.')
                }
                if ($existing.state -eq 'complete') {
                    $original = ConvertFrom-QbdJson $existing.resultJson
                    $replay = [ordered]@{
                        ok = [bool](Get-QbdProp $original 'ok' $false); replayed = $true; company = $CompanyKey; kind = $kind
                        note = 'This exact request already completed under this idempotencyKey. Nothing was sent again; original is the first result.'
                        idempotencyKey = $IdempotencyKey; completedAt = $existing.updatedAt
                        original = $original
                    }
                    $originalWarnings = Get-QbdProp $original 'warnings'
                    if ($null -ne $originalWarnings) { $replay.warnings = $originalWarnings }
                    return $replay
                }
                throw (New-QbdError 'outcome_unknown' "An earlier attempt with idempotencyKey '$IdempotencyKey' was sent but its result was never recorded. QuickBooks may or may not have applied it." 'Query QuickBooks to see whether the record exists. If it does not, an administrator can run "qbd idempotency-clear" for this key and you can retry.')
            }
            Set-QbdIdempotencyRecord $Config $CompanyKey $IdempotencyKey $requestSha 'pending' $null
        }

        $callId = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssfffZ') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $sent = $false
        $envelope = $null
        $responseXml = $null
        $coldStart = $null
        $failure = $null
        try {
            $session = Open-QbdSession -Config $Config -Company $company
            $coldStart = $session.ColdStart
            $envelope = Format-QbdEnvelope $Doc $session.Version
            $sent = $true
            $responseXml = $session.Processor.ProcessRequest($session.Ticket, $envelope)
            $session.LastUsed = Get-Date
        }
        catch { $failure = $_ }

        $savePayload = ($Config.auditPayloads -eq 'all') -or ($Config.auditPayloads -eq 'writes' -and $changesData)
        if ($null -ne $failure) {
            $errorObject = ConvertTo-QbdErrorObject $failure
            # Not sent, or rejected by the QuickBooks XML parser: nothing was applied, so a retry is safe.
            $nothingApplied = (-not $sent) -or ((Get-QbdProp $errorObject 'hresult') -eq '0x80040400')
            if ($changesData -and $nothingApplied) { Remove-QbdIdempotencyRecord $Config $CompanyKey $IdempotencyKey }
            $payload = if ($savePayload -and $envelope) { Save-QbdAuditPayload $Config $CompanyKey $callId $envelope $null } else { $null }
            Write-QbdAudit $Config ([ordered]@{
                    callId = $callId; tool = $Tool; company = $CompanyKey; kind = $kind; requests = $names; requestSha256 = $requestSha
                    idempotencyKey = $IdempotencyKey; ok = $false; sent = $sent; error = $errorObject; payload = $payload
                    durationMs = [int]$timer.ElapsedMilliseconds
                })
            [void](Close-QbdSession -Config $Config)
            if ($changesData -and -not $nothingApplied) {
                $unknown = New-QbdError 'outcome_unknown' ("The request was sent but QuickBooks did not return a result: " + $errorObject.message) 'QuickBooks may or may not have applied it. Query QuickBooks before retrying. The idempotencyKey stays locked until an administrator clears it.'
                throw $unknown
            }
            throw $failure
        }

        try { $parsed = ConvertFrom-QbdResponse -Xml $responseXml -IncludeRawReport $IncludeRawReport }
        catch {
            # QuickBooks answered but the answer could not be read. Keep the raw text; for a
            # write the idempotency record stays pending so a retry cannot double-apply.
            $unreadable = $_
            $payload = Save-QbdAuditPayload $Config $CompanyKey $callId $envelope $responseXml
            Write-QbdAudit $Config ([ordered]@{
                    callId = $callId; tool = $Tool; company = $CompanyKey; kind = $kind; requests = $names; requestSha256 = $requestSha
                    idempotencyKey = $IdempotencyKey; ok = $false; sent = $true; error = (ConvertTo-QbdErrorObject $unreadable); payload = $payload
                    durationMs = [int]$timer.ElapsedMilliseconds
                })
            [void](Close-QbdSession -Config $Config)
            throw $unreadable
        }
        $result = [ordered]@{
            ok = $parsed.ok; company = $CompanyKey; kind = $kind; callId = $callId
            qbxmlVersion = $session.Version; responses = $parsed.responses
        }
        if ($changesData) { $result.idempotencyKey = $IdempotencyKey }
        $warnings = New-Object 'System.Collections.Generic.List[object]'
        if (-not $parsed.ok -and $names.Count -gt 1) {
            $warnings.Add('At least one request failed. QuickBooks does not roll back a message set: requests that succeeded before the failure stay applied. Check each response.')
        }
        if ($warnings.Count) { $result.warnings = $warnings }

        if ($changesData) { Set-QbdIdempotencyRecord $Config $CompanyKey $IdempotencyKey $requestSha 'complete' (ConvertTo-QbdJson $result) }
        $payload = if ($savePayload) { Save-QbdAuditPayload $Config $CompanyKey $callId $envelope $responseXml } else { $null }
        Write-QbdAudit $Config ([ordered]@{
                callId = $callId; tool = $Tool; company = $CompanyKey; kind = $kind; requests = $names; requestSha256 = $requestSha
                idempotencyKey = $IdempotencyKey; ok = $parsed.ok; sent = $true; payload = $payload
                statuses = @($parsed.responses | ForEach-Object { '' + $_.type + ':' + $_.statusCode })
                durationMs = [int]$timer.ElapsedMilliseconds
            })

        if (-not $KeepSession) {
            $closed = Close-QbdSession -Config $Config
            foreach ($message in $closed.errors) { $warnings.Add("Session cleanup: $message") }
            if ($closed.quickBooksExited -eq $false) {
                $warnings.Add('QuickBooks was still running after the session closed. It was left alone; a dialog may be open in its window.')
            }
        }
        if ($warnings.Count) { $result.warnings = $warnings }
        $result.durationMs = [int]$timer.ElapsedMilliseconds
        return $result
    }
    finally { Exit-QbdIdempotencyLock $idempotencyLock }
}

function Get-QbdRequestDocumentFromArguments {
    # A call supplies either "requests" (JSON) or "qbxml" (raw text), never both.
    param($Arguments)
    $requests = Get-QbdProp $Arguments 'requests'
    $raw = Get-QbdProp $Arguments 'qbxml'
    if ($null -ne $requests -and $raw) { throw (New-QbdError 'invalid_request' 'Send either requests or qbxml, not both.') }
    if ($raw) { return (ConvertFrom-QbdRawRequest ([string]$raw)) }
    if ($null -eq $requests) { throw (New-QbdError 'invalid_request' 'Send requests (a list of { type, body }) or qbxml (raw QBXML text).') }
    return (New-QbdRequestDocument -Requests @($requests) -OnError ([string](Get-QbdProp $Arguments 'onError' 'stopOnError')))
}

function Get-QbdToolNames {
    return @('qbd_list_companies', 'qbd_list_operations', 'qbd_query', 'qbd_write', 'qbd_operation', 'qbd_session', 'qbd_authorization')
}

function Test-QbdToolNeedsQuickBooks {
    param([string]$Name)
    return ($Name -in @('qbd_query', 'qbd_write', 'qbd_operation', 'qbd_session', 'qbd_authorization'))
}

function Invoke-QbdToolCore {
    param($Config, [string]$Name, $Arguments, [bool]$KeepSession)
    switch ($Name) {
        'qbd_list_companies' {
            $list = New-Object 'System.Collections.Generic.List[object]'
            foreach ($key in $Config.companies.Keys) {
                $company = $Config.companies[$key]
                $enrollment = Get-QbdEnrollment $Config $key
                $list.Add([ordered]@{
                        company = $key; file = [IO.Path]::GetFileName($company.path); access = $company.access
                        allowDelete = $company.allowDelete; fileMode = $company.fileMode
                        authorized = Test-QbdEnrollmentCurrent $Config $company $enrollment
                        authorizedAccess = Get-QbdProp $enrollment 'access'
                        companyName = Get-QbdProp $enrollment 'companyName'
                    })
            }
            return [ordered]@{ ok = $true; applicationName = $Config.applicationName; companies = $list }
        }
        'qbd_list_operations' {
            return [ordered]@{
                ok = $true
                note = 'Fields may be sent in any order; the bridge puts them in QBXML order. Reference fields such as CustomerRef take { "FullName": "..." } or { "ListID": "..." }. Line fields take a list.'
                operations = Get-QbdOperationCatalog
            }
        }
        'qbd_query' {
            $doc = Get-QbdRequestDocumentFromArguments $Arguments
            return (Invoke-QbdCompanyRequest -Config $Config -CompanyKey ([string](Get-QbdProp $Arguments 'company')) -Doc $doc -Mode query -Tool $Name `
                    -DryRun ([bool](Get-QbdProp $Arguments 'dryRun' $false)) -IncludeRawReport ([bool](Get-QbdProp $Arguments 'includeRawReport' $false)) -KeepSession $KeepSession)
        }
        'qbd_write' {
            $doc = Get-QbdRequestDocumentFromArguments $Arguments
            return (Invoke-QbdCompanyRequest -Config $Config -CompanyKey ([string](Get-QbdProp $Arguments 'company')) -Doc $doc -Mode write -Tool $Name `
                    -IdempotencyKey ([string](Get-QbdProp $Arguments 'idempotencyKey' '')) -DryRun ([bool](Get-QbdProp $Arguments 'dryRun' $false)) -KeepSession $KeepSession)
        }
        'qbd_operation' {
            $request = New-QbdOperationRequest -Operation ([string](Get-QbdProp $Arguments 'operation')) -Data (Get-QbdProp $Arguments 'data') -RequestId (Get-QbdProp $Arguments 'requestID')
            $doc = New-QbdRequestDocument -Requests @($request)
            return (Invoke-QbdCompanyRequest -Config $Config -CompanyKey ([string](Get-QbdProp $Arguments 'company')) -Doc $doc -Mode write -Tool $Name `
                    -IdempotencyKey ([string](Get-QbdProp $Arguments 'idempotencyKey' '')) -DryRun ([bool](Get-QbdProp $Arguments 'dryRun' $false)) `
                    -IncludeRawReport ([bool](Get-QbdProp $Arguments 'includeRawReport' $false)) -KeepSession $KeepSession)
        }
        'qbd_authorization' {
            return (Invoke-QbdAuthorizationAction -Config $Config -CompanyKey ([string](Get-QbdProp $Arguments 'company')) -Action ([string](Get-QbdProp $Arguments 'action' 'status')))
        }
        'qbd_session' {
            $action = [string](Get-QbdProp $Arguments 'action' 'status')
            if ($action -eq 'close') {
                $closed = Close-QbdSession -Config $Config
                return [ordered]@{ ok = $true; closed = $closed.hadSession; cleanupErrors = $closed.errors; quickBooksExited = $closed.quickBooksExited }
            }
            if ($action -ne 'status') { throw (New-QbdError 'invalid_request' 'action must be status or close.') }
            return [ordered]@{ ok = $true; session = Get-QbdSessionInfo; quickBooksRunning = ((Get-QbdQuickBooksProcesses).Count -gt 0) }
        }
        default { throw (New-QbdError 'unknown_tool' "Unknown tool '$Name'." ('Tools: ' + ((Get-QbdToolNames) -join ', '))) }
    }
}

function Get-QbdResultSummary {
    # Small stand-in for a result that was written to a file.
    param($Result, [string]$Path, [int]$Chars)
    $summary = [ordered]@{ ok = $Result.ok; company = $Result.company; savedTo = $Path; chars = $Chars }
    $responses = New-Object 'System.Collections.Generic.List[object]'
    foreach ($response in @(Get-QbdProp $Result 'responses' @())) {
        $item = [ordered]@{ type = $response.type; requestID = $response.requestID; statusCode = $response.statusCode; statusSeverity = $response.statusSeverity; statusMessage = $response.statusMessage }
        if ($response.Contains('retCount')) { $item.retCount = $response.retCount }
        if ($response.Contains('iteratorRemainingCount')) { $item.iteratorRemainingCount = $response.iteratorRemainingCount; $item.iteratorID = $response.iteratorID }
        if ($response.Contains('report')) { $item.reportRowCount = $response.report.rowCount; $item.reportColumns = $response.report.columns }
        $responses.Add($item)
    }
    $summary.responses = $responses
    if ($Result.Contains('warnings')) { $summary.warnings = $Result.warnings }
    return $summary
}

function Invoke-QbdTool {
    # Runs a tool and returns its result as JSON text. Large results, and any result
    # with saveAs, are written under <home>\exports and replaced by a short summary.
    param($Config, [string]$Name, $Arguments, [bool]$KeepSession = $false)
    $saveAs = [string](Get-QbdProp $Arguments 'saveAs' '')
    if ($saveAs -and $saveAs -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$') {
        throw (New-QbdError 'invalid_request' 'saveAs must be a simple file name: letters, digits, dot, hyphen, underscore.')
    }
    $result = Invoke-QbdToolCore -Config $Config -Name $Name -Arguments $Arguments -KeepSession $KeepSession
    $json = ConvertTo-QbdJson $result
    $isDryRun = [bool](Get-QbdProp $result 'dryRun' $false)
    if (-not $isDryRun -and ($saveAs -or $json.Length -gt $Config.maxInlineChars) -and $result.Contains('responses')) {
        if (-not $saveAs) { $saveAs = [string]$result.callId }
        if ($saveAs -notmatch '\.json$') { $saveAs += '.json' }
        $path = Join-Path $Config.home ("exports\$($result.company)\$saveAs")
        Write-QbdTextFile -Path $path -Text $json
        $json = ConvertTo-QbdJson (Get-QbdResultSummary -Result $result -Path $path -Chars $json.Length)
    }
    return $json
}
