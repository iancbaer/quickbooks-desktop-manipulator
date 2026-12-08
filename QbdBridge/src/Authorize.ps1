# One-time approval of the bridge inside a company file, plus the proof that
# unattended access works with QuickBooks closed.
#
# QuickBooks only lets its Admin user grant an application access, in a dialog
# inside QuickBooks. A person or separately authorized desktop agent approves it.
# After that the bridge logs in by itself. The bridge never sees or stores a
# QuickBooks password.

function Invoke-QbdCompanyProbe {
    # Smallest possible read: the company record. Returns the company name.
    param($Session)
    $envelope = '<?xml version="1.0" encoding="utf-8"?><?qbxml version="' + $Session.Version + '"?><QBXML><QBXMLMsgsRq onError="stopOnError"><CompanyQueryRq requestID="probe" /></QBXMLMsgsRq></QBXML>'
    $parsed = ConvertFrom-QbdResponse -Xml ($Session.Processor.ProcessRequest($Session.Ticket, $envelope))
    if (-not $parsed.ok) { throw (New-QbdError 'probe_failed' ('QuickBooks refused the company query: ' + $parsed.responses[0].statusMessage)) }
    $company = $parsed.responses[0].data['CompanyRet']
    if ($null -eq $company -or $company.Count -eq 0) { throw (New-QbdError 'probe_failed' 'The company query returned no company record.') }
    return [string]$company[0]['CompanyName']
}

function Invoke-QbdColdProof {
    # Opens the company by its exact path with unattended login and reads the company
    # record. With QuickBooks closed this is the real test of persistent access.
    param($Config, $Company)
    if ((Get-QbdQuickBooksProcesses).Count -gt 0) {
        throw (New-QbdError 'quickbooks_still_open' 'Close QuickBooks normally before verifying unattended access.' 'An open-company query does not prove persistent access. Close QuickBooks, then run qbd verify or qbd_authorization with action verify.')
    }
    $name = $null
    $session = Open-QbdSession -Config $Config -Company $Company
    try {
        # ColdStart is measured under the session lock. Another bridge process may
        # have opened QuickBooks while this caller was waiting for that lock.
        if (-not $session.ColdStart) { throw (New-QbdError 'quickbooks_still_open' 'QuickBooks was opened before the verification session started. Close it and verify again.') }
        Assert-QbdCompanyPath -Session $session -Company $Company
        $name = Invoke-QbdCompanyProbe $session
    }
    finally { $closed = Close-QbdSession -Config $Config }
    # Windows PowerShell 5.1 cannot wrap List[object] in @(...): its dynamic
    # array binder throws even for an empty list returned by Close-QbdSession.
    if ($closed.errors.Count -gt 0 -or $closed.quickBooksExited -ne $true) {
        $details = if ($closed.errors.Count -gt 0) { $closed.errors -join '; ' } else { 'none reported' }
        throw (New-QbdError 'verification_cleanup_failed' ("The unattended query succeeded, but clean shutdown was not proven. QuickBooks exited: $($closed.quickBooksExited). Cleanup errors: $details") 'Inspect QuickBooks for a dialog, close it normally, then verify again. This attempt is not recorded as Authorized.')
    }
    return [ordered]@{
        companyName      = $name
        qbxmlVersion     = $session.Version
        startedClosed    = $true
        cleanupErrors    = $closed.errors
        quickBooksExited = $closed.quickBooksExited
    }
}

function Save-QbdEnrollmentRecord {
    param($Config, $Company, $Proof, [string]$Status, [string]$AuthorizedAt, [string]$VerificationAttemptId)
    if ($Status -eq 'Authorized' -and -not $Proof.startedClosed) { throw (New-QbdError 'cold_proof_required' 'Authorized status requires a successful proof started with QuickBooks closed.') }
    $record = [ordered]@{
        status          = $Status
        company         = $Company.key
        path            = $Company.path
        applicationName = $Config.applicationName
        appId           = $Config.appId
        access          = $Company.access
        personalData    = $Company.personalData
        fileMode        = $Company.fileMode
        companyName     = $Proof.companyName
        qbxmlVersion    = $Proof.qbxmlVersion
        authorizedAt    = $AuthorizedAt
        coldProofAt     = if ($Proof.startedClosed) { (Get-Date).ToUniversalTime().ToString('o') } else { $null }
        coldProofFromClosed = $Proof.startedClosed
        windowsUser     = "$env:USERDOMAIN\$env:USERNAME"
        computer        = $env:COMPUTERNAME
    }
    $lock = Enter-QbdEnrollmentLock $Config $Company.key
    try {
        if ($VerificationAttemptId) {
            $current = Get-QbdEnrollment $Config $Company.key
            if ((Get-QbdProp $current 'status') -ne 'VerificationPending' -or
                (Get-QbdProp $current 'verificationAttemptId') -cne $VerificationAttemptId) {
                throw (New-QbdError 'verification_superseded' 'A newer authorization attempt replaced this verification. Inspect current status before continuing.')
            }
        }
        Set-QbdEnrollment $Config $Company.key $record
    }
    finally { Exit-QbdEnrollmentLock $lock }
    return $record
}

function Set-QbdVerificationFailure {
    # The supervisor can finish a terminated worker's attempt, but must never
    # overwrite a newer verification or a completed proof from another process.
    param($Config, [string]$CompanyKey, [string]$AttemptId, $ErrorObject)
    $lock = Enter-QbdEnrollmentLock $Config $CompanyKey
    try {
        $current = Get-QbdEnrollment $Config $CompanyKey
        if (-not $AttemptId -or (Get-QbdProp $current 'status') -ne 'VerificationPending' -or
            (Get-QbdProp $current 'verificationAttemptId') -cne $AttemptId) { return $false }
        $record = [ordered]@{}
        foreach ($entry in (Get-QbdMapEntries $current)) { $record[$entry.Key] = $entry.Value }
        $record.status = 'VerificationFailed'
        $record.verificationFailedAt = (Get-Date).ToUniversalTime().ToString('o')
        $record.verificationError = $ErrorObject
        Set-QbdEnrollment $Config $CompanyKey $record
        return $true
    }
    finally { Exit-QbdEnrollmentLock $lock }
}

function Assert-QbdCompanyPath {
    param($Session, $Company)
    $openPath = [string]$Session.Processor.GetCurrentCompanyFileName($Session.Ticket)
    if ($openPath.Trim() -ine ([string]$Company.path).Trim()) {
        throw (New-QbdError 'wrong_company_open' 'The QuickBooks session does not match the configured company path.' 'Open the exact path returned by qbd_authorization action status, then request authorization again.')
    }
}

function Test-QbdEnrollmentCurrent {
    param($Config, $Company, $Enrollment)
    if ($null -eq $Enrollment -or (Get-QbdProp $Enrollment 'status') -ne 'Authorized' -or -not (Get-QbdProp $Enrollment 'coldProofFromClosed' $false)) { return $false }
    foreach ($field in 'path', 'access', 'personalData', 'fileMode') {
        if ([string](Get-QbdProp $Enrollment $field) -ine [string]$Company[$field]) { return $false }
    }
    return ([string](Get-QbdProp $Enrollment 'applicationName') -ceq [string]$Config.applicationName -and
        [string](Get-QbdProp $Enrollment 'appId' '') -ceq [string]$Config.appId -and
        [string](Get-QbdProp $Enrollment 'windowsUser') -ieq "$env:USERDOMAIN\$env:USERNAME" -and
        [string](Get-QbdProp $Enrollment 'computer') -ieq [string]$env:COMPUTERNAME)
}

function Get-QbdAuthorizationStatus {
    # Local metadata only: no SDK connection or consent dialog.
    param($Config, [string]$CompanyKey)
    $company = Get-QbdCompany $Config $CompanyKey
    $enrollment = Get-QbdEnrollment $Config $CompanyKey
    $authorized = Test-QbdEnrollmentCurrent $Config $company $enrollment
    return [ordered]@{
        ok = $true; company = $CompanyKey; authorized = $authorized
        status = if ($authorized) { 'Authorized' } elseif ($enrollment) { 'VerificationRequired' } else { 'NotAuthorized' }
        identity = [ordered]@{ applicationName = $Config.applicationName; appId = $Config.appId; path = $company.path; access = $company.access; personalData = $company.personalData; fileMode = $company.fileMode }
        enrollment = $enrollment
        nextAction = if ($authorized) { 'Ready. Re-run verify with QuickBooks closed whenever fresh proof is needed.' } else { 'If already approved, close QuickBooks normally and call verify. Otherwise open the exact configured path as QuickBooks Admin, then call request. Approve the Application Certificate for this application with always/unattended access, close QuickBooks normally, then call verify.' }
        approvalInstructions = 'Choose Yes, always; allow access even if QuickBooks is not running and select the intended QuickBooks user. If the Application permission dialog has a disabled yes field, click Learn more about permissions of applications that integrates with QuickBooks, read the Intuit page, return to QuickBooks, type yes, then Continue and Confirm (older versions may say Done). Grant personal-data access only if configured and authorized. The bridge does not enter passwords or click permission dialogs.'
    }
}

function Invoke-QbdAuthorizationRequest {
    # No console prompts. The SDK waits for QuickBooks' normal certificate dialog;
    # callers use the supervised tool so this wait is bounded by the request timeout.
    param($Config, [string]$CompanyKey)
    $company = Get-QbdCompany $Config $CompanyKey
    if ((Get-QbdQuickBooksProcesses).Count -eq 0) { throw (New-QbdError 'quickbooks_not_running' 'Open the configured company as QuickBooks Admin before requesting authorization.' 'Use qbd_authorization action status for the exact path and approval instructions.') }
    # An explicit path asks the SDK to reject a different open company before
    # requesting access. Do not attach to whichever company happens to be open.
    # The ordinary-operation closed-only preference cannot apply to the initial
    # grant, which explicitly requires Admin to have the company open.
    $authorizationConfig = [ordered]@{}
    foreach ($entry in (Get-QbdMapEntries $Config)) { $authorizationConfig[$entry.Key] = $entry.Value }
    $authorizationConfig.refuseIfQuickBooksRunning = $false
    $session = Open-QbdSession -Config $authorizationConfig -Company $company
    try {
        Assert-QbdCompanyPath -Session $session -Company $company
        $name = Invoke-QbdCompanyProbe $session
        $proof = [ordered]@{ companyName = $name; qbxmlVersion = $session.Version; startedClosed = $false }
        $record = Save-QbdEnrollmentRecord -Config $Config -Company $company -Proof $proof -Status 'PendingVerification' -AuthorizedAt ((Get-Date).ToUniversalTime().ToString('o'))
    }
    finally { [void](Close-QbdSession -Config $Config -SkipExitWait) }
    $record.ok = $true
    $record.authorized = $false
    $record.nextAction = 'Close QuickBooks normally, then call qbd_authorization with action verify (or qbd verify). Approval in an open company is not proof of unattended access.'
    return $record
}

function Invoke-QbdAuthorizationAction {
    param($Config, [string]$CompanyKey, [string]$Action = 'status')
    switch ($Action) {
        'status' { return (Get-QbdAuthorizationStatus -Config $Config -CompanyKey $CompanyKey) }
        'request' { return (Invoke-QbdAuthorizationRequest -Config $Config -CompanyKey $CompanyKey) }
        'verify' {
            $record = Invoke-QbdVerification -Config $Config -CompanyKey $CompanyKey
            $record.ok = $true
            $record.authorized = $true
            return $record
        }
        default { throw (New-QbdError 'invalid_request' 'Authorization action must be status, request or verify.') }
    }
}

function Invoke-QbdVerification {
    # "qbd verify": repeat the cold proof for a company that is already approved.
    param($Config, [string]$CompanyKey)
    $company = Get-QbdCompany $Config $CompanyKey
    $attemptId = if ($script:QbdWorkerCallId) { $script:QbdWorkerCallId } else { [guid]::NewGuid().ToString('N') }
    # Write before any blocking SDK call. If the worker is terminated on timeout,
    # an older success must not remain advertised as a fresh/current proof.
    $lock = Enter-QbdEnrollmentLock $Config $CompanyKey
    try {
        $previous = Get-QbdEnrollment $Config $CompanyKey
        $record = [ordered]@{ company = $CompanyKey; path = $company.path; applicationName = $Config.applicationName }
        if ($previous) {
            foreach ($entry in (Get-QbdMapEntries $previous)) { $record[$entry.Key] = $entry.Value }
        }
        $record.Remove('verificationFailedAt')
        $record.Remove('verificationError')
        $record.status = 'VerificationPending'
        $record.verificationAttemptId = $attemptId
        $record.verificationStartedAt = (Get-Date).ToUniversalTime().ToString('o')
        Set-QbdEnrollment $Config $CompanyKey $record
    }
    finally { Exit-QbdEnrollmentLock $lock }
    try { $proof = Invoke-QbdColdProof -Config $Config -Company $company }
    catch {
        $failure = $_
        # Retain earlier proof as historical evidence, but never let a failed
        # fresh verification continue advertising that enrollment as current.
        [void](Set-QbdVerificationFailure $Config $CompanyKey $attemptId (ConvertTo-QbdErrorObject $failure))
        throw $failure
    }
    $authorizedAt = [string](Get-QbdProp $previous 'authorizedAt' '')
    return (Save-QbdEnrollmentRecord -Config $Config -Company $company -Proof $proof -Status 'Authorized' -AuthorizedAt $authorizedAt -VerificationAttemptId $attemptId)
}

function Invoke-QbdAuthorization {
    # "qbd authorize": interactive. Run it at the computer, with the QuickBooks Admin.
    param($Config, [string]$CompanyKey)
    $company = Get-QbdCompany $Config $CompanyKey
    $accessText = if ($company.access -eq 'readwrite') { 'READ and WRITE' } else { 'read-only' }

    Write-Host ''
    Write-Host "Authorizing '$($Config.applicationName)' for company '$CompanyKey' ($accessText)."
    Write-Host ''
    Write-Host 'Step 1 of 3. In QuickBooks:'
    Write-Host "  a. Open this exact file:  $($company.path)"
    Write-Host '     Use File > Open and browse to that same path. Do not use a mapped drive letter.'
    Write-Host '  b. Log in as the QuickBooks Admin user, in single-user mode.'
    Write-Host '  c. Wait for the Home screen and close any pop-up windows.'
    [void](Read-Host 'Press Enter when the company is open')
    if ((Get-QbdQuickBooksProcesses).Count -eq 0) { throw (New-QbdError 'quickbooks_not_running' 'QuickBooks is not running. Open the company file first.') }

    Write-Host ''
    Write-Host 'Step 2 of 3. QuickBooks will now show an "Application Certificate" window. In it:'
    Write-Host '  - choose "Yes, always; allow access even if QuickBooks is not running";'
    Write-Host '  - pick the QuickBooks user the bridge should log in as;'
    if ($company.personalData -ne 'NotNeeded') { Write-Host '  - tick the box that allows access to personal data;' }
    Write-Host '  - if Application permission shows a disabled yes field, click its'
    Write-Host '    "Learn more about permissions of applications that integrates with QuickBooks" link;'
    Write-Host '    read the Intuit page, return to QuickBooks, then type yes in the now-enabled field;'
    Write-Host '  - click Continue, then Confirm (older versions may say Done).'
    Write-Host 'Look for the window in the taskbar if it does not come to the front.'
    Write-Host ''

    $requested = Invoke-QbdAuthorizationRequest -Config $Config -CompanyKey $CompanyKey
    Write-Host "Approved for company: $($requested.companyName)"

    Write-Host ''
    Write-Host 'Step 3 of 3. Close QuickBooks now (File > Exit). The bridge will then prove it can'
    Write-Host 'open the company by itself. It will not close QuickBooks for you.'
    $waited = 0
    while ((Get-QbdQuickBooksProcesses).Count -gt 0) {
        Start-Sleep -Seconds 2
        $waited += 2
        if ($waited % 30 -eq 0) { Write-Host '  still waiting for QuickBooks to close...' }
        if ($waited -ge 1800) { throw (New-QbdError 'quickbooks_still_open' 'QuickBooks was not closed within 30 minutes. The approval is saved in QuickBooks; run "qbd verify" after closing it.') }
    }
    Write-Host 'QuickBooks is closed. Opening the company unattended...'
    $record = Invoke-QbdVerification -Config $Config -CompanyKey $CompanyKey
    Write-Host "Unattended access works for '$($record.companyName)' and QuickBooks exited cleanly."
    return $record
}

function Get-QbdDoctorReport {
    # Environment checks that do not start or contact QuickBooks.
    param([string]$ConfigPath = (Get-QbdConfigPath))
    $report = [ordered]@{
        bridgeVersion     = $script:QbdVersion
        powershellEdition = [string]$PSVersionTable.PSEdition
        powershellVersion = [string]$PSVersionTable.PSVersion
        processBits       = [IntPtr]::Size * 8
        home              = Get-QbdHome
        configPath        = $ConfigPath
        configValid       = $false
        quickBooksRunning = ((Get-QbdQuickBooksProcesses).Count -gt 0)
        httpTokenPresent  = [bool]($env:QBD_BRIDGE_TOKEN -or (Test-Path -LiteralPath (Get-QbdTokenPath)))
    }
    $problems = New-Object 'System.Collections.Generic.List[object]'
    $config = $null
    try { $config = Get-QbdConfig -Path $ConfigPath; $report.configValid = $true }
    catch { $problems.Add('Config: ' + $_.Exception.Message) }
    try {
        $interop = Find-QbdInteropPath $(if ($config) { $config } else { @{ interopPath = $null } })
        $report.interopPath = $interop
    }
    catch { $problems.Add('Interop: ' + $_.Exception.Message) }
    if ($config) {
        $companies = New-Object 'System.Collections.Generic.List[object]'
        foreach ($key in $config.companies.Keys) {
            $company = $config.companies[$key]
            $enrollment = Get-QbdEnrollment $config $key
            $exists = Test-Path -LiteralPath $company.path -PathType Leaf
            if (-not $exists) { $problems.Add("Company '$key': file not found at $($company.path)") }
            $status = [ordered]@{ company = $key; fileFound = $exists; access = $company.access; authorized = (Test-QbdEnrollmentCurrent $config $company $enrollment) }
            if ($enrollment) {
                if ($enrollment.access -ne $company.access) { $problems.Add("Company '$key': approved as $($enrollment.access) but configured as $($company.access). Run authorize again.") }
                if ($enrollment.path -ne $company.path) { $problems.Add("Company '$key': path changed since approval. Run authorize again.") }
                if ($enrollment.applicationName -ne $config.applicationName) { $problems.Add("Company '$key': applicationName changed since approval. Run authorize again.") }
                if ($enrollment.windowsUser -ne "$env:USERDOMAIN\$env:USERNAME") { $problems.Add("Company '$key': approved under Windows user $($enrollment.windowsUser); unattended login may not carry over to this user.") }
            }
            $companies.Add($status)
        }
        $report.companies = $companies
    }
    if ($PSVersionTable.PSEdition -ne 'Desktop') { $problems.Add('Run under Windows PowerShell 5.1 (qbd.cmd does this). PowerShell 7 is not supported.') }
    $report.problems = $problems
    $report.ok = ($problems.Count -eq 0)
    return $report
}
