<#
.SYNOPSIS
Offline authorization regressions. All SDK/session/process functions are mocked.
#>
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$testRoot = Join-Path $repoRoot 'work'
$testHome = Join-Path $testRoot ('authorization-tests-' + [guid]::NewGuid().ToString('N'))
$env:QBD_BRIDGE_HOME = $testHome
$module = Import-Module (Join-Path $repoRoot 'QbdBridge\QbdBridge.psd1') -Force -PassThru
$script:passed = 0
$script:failed = 0
function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body; $script:passed++; Write-Host "  ok    $Name" }
    catch { $script:failed++; Write-Host "  FAIL  $Name`n        $($_.Exception.Message)" }
}
function Assert-Equal {
    param($Expected, $Actual)
    if ("$Expected" -cne "$Actual") { throw "Expected '$Expected', got '$Actual'." }
}
function Assert-ErrorCode {
    param([string]$Code, [scriptblock]$Body)
    try { & $Body | Out-Null }
    catch {
        $actual = (ConvertTo-QbdErrorObject $_).code
        if ($actual -ne $Code) { throw "Expected '$Code', got '$actual': $($_.Exception.Message)" }
        return
    }
    throw "Expected '$Code', but call succeeded."
}
try {
    & $module {
        param($testHome)
        $config = ConvertTo-QbdConfig (ConvertFrom-QbdJson '{"companies":{"sandbox":{"path":"C:\\QbdTest\\Test Company.qbw","access":"readwrite"}}}')
        $script:testRunning = $false
        $script:testColdStart = $true
        $script:testOpenCount = 0
        $script:testCloseCount = 0
        $script:testUseOpen = $false
        $script:testCleanupErrors = @()
        $script:testExited = $true
        $script:testPath = $config.companies['sandbox'].path
        $script:testNativeCloseSession = ${function:Close-QbdSession}
        function script:Get-QbdQuickBooksProcesses { if ($script:testRunning) { return @('mock-process') }; return @() }
        function script:Open-QbdSession {
            param($Config, $Company, [switch]$UseOpenCompany)
            $script:testOpenCount++
            $script:testUseOpen = [bool]$UseOpenCompany
            $script:testClosedOnlyAtOpen = $Config.refuseIfQuickBooksRunning
            $script:testEnrollmentAtOpen = Get-QbdEnrollment $Config $Company.key
            $processor = [pscustomobject]@{ Path = $script:testPath }
            $processor | Add-Member -MemberType ScriptMethod -Name GetCurrentCompanyFileName -Value { param($ticket) return $this.Path }
            $processor | Add-Member -MemberType ScriptMethod -Name ProcessRequest -Value {
                param($ticket, $xml)
                return '<QBXML><QBXMLMsgsRs><CompanyQueryRs requestID="probe" statusCode="0" statusSeverity="Info" statusMessage="OK"><CompanyRet><CompanyName>Test Company</CompanyName></CompanyRet></CompanyQueryRs></QBXMLMsgsRs></QBXML>'
            }
            return @{ Processor = $processor; Ticket = 'mock'; Version = '16.0'; ColdStart = $script:testColdStart }
        }
        function script:Close-QbdSession {
            param($Config, [switch]$SkipExitWait)
            $script:testCloseCount++
            # Obtain the actual production report without a session or SDK.
            # Preserve its List[object] rather than hiding the PS5.1 binder bug
            # behind an array-shaped mock.
            $report = & $script:testNativeCloseSession -Config $Config -SkipExitWait
            foreach ($message in $script:testCleanupErrors) { $report.errors.Add($message) }
            $report.hadSession = $true
            $report.quickBooksExited = $script:testExited
            return $report
        }
        Test-Case 'status returns exact configured identity without opening a session' {
            $result = Invoke-QbdAuthorizationAction $config 'sandbox' 'status'
            Assert-Equal $true $result.ok
            Assert-Equal $false $result.authorized
            Assert-Equal 'NotAuthorized' $result.status
            Assert-Equal $config.companies['sandbox'].path $result.identity.path
            Assert-Equal 0 $script:testOpenCount
        }
        Test-Case 'request requires QuickBooks already open as Admin' {
            Assert-ErrorCode 'quickbooks_not_running' { Invoke-QbdAuthorizationAction $config 'sandbox' 'request' }
            Assert-Equal 0 $script:testOpenCount
        }
        Test-Case 'request targets the configured file and records only pending verification' {
            $script:testRunning = $true
            $script:testColdStart = $false
            $result = Invoke-QbdAuthorizationAction $config 'sandbox' 'request'
            Assert-Equal 'PendingVerification' $result.status
            Assert-Equal $false $result.authorized
            Assert-Equal $false $result.coldProofFromClosed
            Assert-Equal '' $result.coldProofAt
            Assert-Equal $false $script:testUseOpen
            Assert-Equal $false (Get-QbdAuthorizationStatus $config 'sandbox').authorized
        }
        Test-Case 'verify refuses an open company before making an SDK call' {
            $before = $script:testOpenCount
            Assert-ErrorCode 'quickbooks_still_open' { Invoke-QbdAuthorizationAction $config 'sandbox' 'verify' }
            Assert-Equal $before $script:testOpenCount
            Assert-Equal 'VerificationFailed' (Get-QbdEnrollment $config 'sandbox').status
        }
        Test-Case 'closed proof checks actual session cold start, not only the earlier process snapshot' {
            $script:testRunning = $false
            $script:testColdStart = $false
            Assert-ErrorCode 'quickbooks_still_open' { Invoke-QbdAuthorizationAction $config 'sandbox' 'verify' }
            Assert-Equal 'VerificationFailed' (Get-QbdEnrollment $config 'sandbox').status
        }
        Test-Case 'wrong SDK company path is rejected in request and verification' {
            $before = (Get-QbdEnrollment $config 'sandbox').authorizedAt
            $script:testPath = 'C:\QbdTest\Wrong Company.qbw'
            $script:testRunning = $true
            Assert-ErrorCode 'wrong_company_open' { Invoke-QbdAuthorizationAction $config 'sandbox' 'request' }
            $script:testRunning = $false
            $script:testColdStart = $true
            Assert-ErrorCode 'wrong_company_open' { Invoke-QbdAuthorizationAction $config 'sandbox' 'verify' }
            Assert-Equal $before (Get-QbdEnrollment $config 'sandbox').authorizedAt
            $script:testPath = $config.companies['sandbox'].path
        }
        Test-Case 'successful closed exact-path proof preserves approval time and authorizes the company' {
            $before = (Get-QbdEnrollment $config 'sandbox').authorizedAt
            $result = Invoke-QbdAuthorizationAction $config 'sandbox' 'verify'
            Assert-Equal $true $result.ok
            Assert-Equal $true $result.authorized
            Assert-Equal 'Authorized' $result.status
            Assert-Equal $true $result.coldProofFromClosed
            Assert-Equal 'VerificationPending' $script:testEnrollmentAtOpen.status
            Assert-Equal '' (Get-QbdProp $script:testEnrollmentAtOpen 'verificationError')
            Assert-Equal '' (Get-QbdProp $script:testEnrollmentAtOpen 'verificationFailedAt')
            Assert-Equal $false ([string]::IsNullOrWhiteSpace($script:testEnrollmentAtOpen.verificationAttemptId))
            Assert-Equal $false (Test-QbdEnrollmentCurrent $config $config.companies['sandbox'] $script:testEnrollmentAtOpen)
            Assert-Equal $before $result.authorizedAt
            Assert-Equal $true (Get-QbdAuthorizationStatus $config 'sandbox').authorized
            $listed = ConvertFrom-QbdJson (Invoke-QbdTool $config 'qbd_list_companies' $null)
            Assert-Equal $true $listed.companies[0].authorized
        }
        Test-Case 'cold proof accepts the production generic cleanup list and serializes it as an array' {
            $nativeReport = & $script:testNativeCloseSession -Config $config -SkipExitWait
            Assert-Equal $true ($nativeReport.errors -is [System.Collections.Generic.List[object]])
            Assert-Equal 0 $nativeReport.errors.Count
            $proof = Invoke-QbdColdProof $config $config.companies['sandbox']
            Assert-Equal $true $proof.startedClosed
            Assert-Equal 0 $proof.cleanupErrors.Count
            Assert-Equal $true (ConvertTo-QbdJson $proof).Contains('"cleanupErrors":[]')
        }
        Test-Case 'changed approval identities never reuse a prior authorization flag' {
            $company = $config.companies['sandbox']
            foreach ($field in 'path', 'access', 'personalData', 'fileMode', 'applicationName', 'appId', 'windowsUser', 'computer') {
                $record = Get-QbdEnrollment $config 'sandbox'
                $record.$field = 'changed'
                Assert-Equal $false (Test-QbdEnrollmentCurrent $config $company $record)
            }
            $record = Get-QbdEnrollment $config 'sandbox'
            $record.coldProofFromClosed = $false
            Assert-Equal $false (Test-QbdEnrollmentCurrent $config $company $record)
        }
        Test-Case 'authorization action is exposed through the common tool dispatcher and MCP schema' {
            $result = ConvertFrom-QbdJson (Invoke-QbdTool $config 'qbd_authorization' (ConvertFrom-QbdJson '{"company":"sandbox","action":"status"}'))
            Assert-Equal $true $result.authorized
            $definition = @(Get-QbdToolDefinitions | Where-Object name -eq 'qbd_authorization')
            Assert-Equal 1 $definition.Count
            Assert-Equal 'status,request,verify' ($definition[0].inputSchema.properties.action.enum -join ',')
            Assert-ErrorCode 'invalid_request' { Invoke-QbdAuthorizationAction $config 'sandbox' 'approve-without-proof' }
        }
        Test-Case 'enrollment writer rejects Authorized without a cold proof' {
            Assert-ErrorCode 'cold_proof_required' { Save-QbdEnrollmentRecord $config $config.companies['sandbox'] @{ startedClosed = $false } 'Authorized' '' }
        }
        Test-Case 'cleanup errors invalidate prior authorization and retain failure diagnostics' {
            $script:testCleanupErrors = @('EndSession: mock cleanup failure')
            Assert-ErrorCode 'verification_cleanup_failed' { Invoke-QbdAuthorizationAction $config 'sandbox' 'verify' }
            $record = Get-QbdEnrollment $config 'sandbox'
            Assert-Equal 'VerificationFailed' $record.status
            Assert-Equal 'verification_cleanup_failed' $record.verificationError.code
            Assert-Equal $true $record.verificationError.message.Contains('mock cleanup failure')
            Assert-Equal $false (Get-QbdAuthorizationStatus $config 'sandbox').authorized
            $script:testCleanupErrors = @()
        }
        Test-Case 'QuickBooks remaining open after query cannot pass verification' {
            $script:testExited = $false
            Assert-ErrorCode 'verification_cleanup_failed' { Invoke-QbdAuthorizationAction $config 'sandbox' 'verify' }
            Assert-Equal $false (Get-QbdAuthorizationStatus $config 'sandbox').authorized
            Assert-Equal $true (Get-QbdEnrollment $config 'sandbox').verificationError.message.Contains('QuickBooks exited: False')
            $script:testExited = $true
        }
        Test-Case 'successful re-verification replaces failure state with fresh clean proof' {
            $result = Invoke-QbdAuthorizationAction $config 'sandbox' 'verify'
            Assert-Equal $true $result.authorized
            Assert-Equal 'Authorized' $result.status
            Assert-Equal $true (Get-QbdAuthorizationStatus $config 'sandbox').authorized
            Assert-Equal '' (Get-QbdProp (Get-QbdEnrollment $config 'sandbox') 'verificationError')
        }
        Test-Case 'late timeout cannot replace a completed proof or a newer pending attempt' {
            $errorObject = @{ code = 'timeout'; message = 'Old worker timed out.' }
            Assert-Equal $false (Set-QbdVerificationFailure $config 'sandbox' 'old-attempt' $errorObject)
            Assert-Equal $true (Get-QbdAuthorizationStatus $config 'sandbox').authorized
            Set-QbdEnrollment $config 'sandbox' ([ordered]@{ status = 'VerificationPending'; verificationAttemptId = 'new-attempt' })
            Assert-Equal $false (Set-QbdVerificationFailure $config 'sandbox' 'old-attempt' $errorObject)
            Assert-Equal 'VerificationPending' (Get-QbdEnrollment $config 'sandbox').status
            Assert-Equal 'new-attempt' (Get-QbdEnrollment $config 'sandbox').verificationAttemptId
            Assert-Equal $true (Set-QbdVerificationFailure $config 'sandbox' 'new-attempt' $errorObject)
            Assert-Equal 'VerificationFailed' (Get-QbdEnrollment $config 'sandbox').status
            Assert-Equal 'timeout' (Get-QbdEnrollment $config 'sandbox').verificationError.code
            Assert-Equal $false (Get-QbdAuthorizationStatus $config 'sandbox').authorized
        }
        Test-Case 'late successful proof cannot overwrite a newer verification attempt' {
            Set-QbdEnrollment $config 'sandbox' ([ordered]@{ status = 'VerificationPending'; verificationAttemptId = 'new-attempt' })
            $proof = @{ startedClosed = $true; companyName = 'Test Company'; qbxmlVersion = '16.0' }
            Assert-ErrorCode 'verification_superseded' { Save-QbdEnrollmentRecord $config $config.companies['sandbox'] $proof 'Authorized' '' 'old-attempt' }
            Assert-Equal 'new-attempt' (Get-QbdEnrollment $config 'sandbox').verificationAttemptId
            Assert-Equal $false (Get-QbdAuthorizationStatus $config 'sandbox').authorized
            [void](Invoke-QbdAuthorizationAction $config 'sandbox' 'verify')
        }
        Test-Case 'approval allows the open Admin company without relaxing the ordinary closed-only preference' {
            $config.refuseIfQuickBooksRunning = $true
            $script:testRunning = $true
            $script:testColdStart = $false
            $result = Invoke-QbdAuthorizationAction $config 'sandbox' 'request'
            Assert-Equal 'PendingVerification' $result.status
            Assert-Equal $false $script:testClosedOnlyAtOpen
            Assert-Equal $true $config.refuseIfQuickBooksRunning
        }
        Test-Case 'complex-password SDK error retains its HRESULT and gives an actionable password-safe hint' {
            $message = "Quickbooks can't return sensitive information, if company file is not protected with a complex password"
            $exception = [System.Runtime.InteropServices.COMException]::new($message, [Convert]::ToInt32('80040440', 16))
            $wrapped = [System.Reflection.TargetInvocationException]::new($exception)
            $errorRecord = [System.Management.Automation.ErrorRecord]::new($wrapped, 'mock-sdk', [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
            $result = ConvertTo-QbdErrorObject $errorRecord
            Assert-Equal 'quickbooks_sdk_error' $result.code
            Assert-Equal '0x80040440' $result.hresult
            Assert-Equal $message $result.message
            Assert-Equal $true $result.hint.Contains('Sensitive Data Protection Setup')
            Assert-Equal $true $result.hint.Contains('qbd verify')
            Assert-Equal $true $result.hint.Contains('Do not send the password to the bridge or logs')
            Assert-Equal $true $result.hint.Contains('NotNeeded')
            Assert-Equal 'NotNeeded' $config.companies['sandbox'].personalData
        }
    } $testHome
}
finally {
    $resolvedRoot = [IO.Path]::GetFullPath($testRoot).TrimEnd('\') + '\'
    $resolvedHome = [IO.Path]::GetFullPath($testHome)
    if (-not $resolvedHome.StartsWith($resolvedRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Refusing cleanup outside test work directory.' }
    if (Test-Path -LiteralPath $resolvedHome) { Remove-Item -LiteralPath $resolvedHome -Recurse -Force }
}
Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
