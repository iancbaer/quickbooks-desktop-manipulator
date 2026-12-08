# One-time approval of the bridge inside a company file, plus the proof that
# unattended access works with QuickBooks closed.
#
# QuickBooks only lets its Admin user grant an application access, in a dialog
# inside QuickBooks. The bridge requests the grant; a person approves it once.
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
    $wasRunning = ((Get-QbdQuickBooksProcesses).Count -gt 0)
    $name = $null
    $session = Open-QbdSession -Config $Config -Company $Company
    try { $name = Invoke-QbdCompanyProbe $session }
    finally { $closed = Close-QbdSession -Config $Config }
    return [ordered]@{
        companyName      = $name
        qbxmlVersion     = $session.Version
        startedClosed    = (-not $wasRunning)
        cleanupErrors    = $closed.errors
        quickBooksExited = $closed.quickBooksExited
    }
}

function Save-QbdEnrollmentRecord {
    param($Config, $Company, $Proof, [string]$Status, [string]$AuthorizedAt)
    $record = [ordered]@{
        status          = $Status
        company         = $Company.key
        path            = $Company.path
        applicationName = $Config.applicationName
        access          = $Company.access
        personalData    = $Company.personalData
        fileMode        = $Company.fileMode
        companyName     = $Proof.companyName
        qbxmlVersion    = $Proof.qbxmlVersion
        authorizedAt    = $AuthorizedAt
        coldProofAt     = (Get-Date).ToUniversalTime().ToString('o')
        coldProofFromClosed = $Proof.startedClosed
        windowsUser     = "$env:USERDOMAIN\$env:USERNAME"
        computer        = $env:COMPUTERNAME
    }
    Set-QbdEnrollment $Config $Company.key $record
    return $record
}

function Invoke-QbdVerification {
    # "qbd verify": repeat the cold proof for a company that is already approved.
    param($Config, [string]$CompanyKey)
    $company = Get-QbdCompany $Config $CompanyKey
    $proof = Invoke-QbdColdProof -Config $Config -Company $company
    $previous = Get-QbdEnrollment $Config $CompanyKey
    $authorizedAt = [string](Get-QbdProp $previous 'authorizedAt' '')
    return (Save-QbdEnrollmentRecord -Config $Config -Company $company -Proof $proof -Status 'Authorized' -AuthorizedAt $authorizedAt)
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
    Write-Host '  - click Continue, confirm, then Done.'
    Write-Host 'Look for the window in the taskbar if it does not come to the front.'
    Write-Host ''

    $session = Open-QbdSession -Config $Config -Company $company -UseOpenCompany
    try {
        $openPath = [string]$session.Processor.GetCurrentCompanyFileName($session.Ticket)
        if ($openPath.Trim() -ine ([string]$company.path).Trim()) {
            throw (New-QbdError 'wrong_company_open' "QuickBooks has a different file open than the one configured.`n  open:       $openPath`n  configured: $($company.path)" 'Open the configured path exactly (same server name, same folders), or correct the path in the config, then run authorize again.')
        }
        $name = Invoke-QbdCompanyProbe $session
        Write-Host "Approved for company: $name"
    }
    finally { [void](Close-QbdSession -Config $Config -SkipExitWait) }
    $authorizedAt = (Get-Date).ToUniversalTime().ToString('o')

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
    $proof = Invoke-QbdColdProof -Config $Config -Company $company
    $record = Save-QbdEnrollmentRecord -Config $Config -Company $company -Proof $proof -Status 'Authorized' -AuthorizedAt $authorizedAt
    Write-Host "Unattended access works for '$($proof.companyName)'."
    if ($proof.quickBooksExited -eq $false) { Write-Host 'Note: QuickBooks did not exit by itself afterwards. Check its window for a dialog.' }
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
            $status = [ordered]@{ company = $key; fileFound = $exists; access = $company.access; authorized = ($null -ne $enrollment -and $enrollment.status -eq 'Authorized') }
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
