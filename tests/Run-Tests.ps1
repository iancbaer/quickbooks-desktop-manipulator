<#
.SYNOPSIS
Offline tests for QBD Bridge. They never start or contact QuickBooks.

.DESCRIPTION
Covers request building, policy, idempotency, response parsing and the MCP and
HTTP message handling, then runs the write-safety, authorization, CLI and live
accounting runner regression suites in separate processes. Base cases use nonexistent
company/interop paths; regression suites replace SDK/session code with stubs.
No QuickBooks installation is needed. Uses Windows PowerShell 5.1.

Exit code 0 when all tests pass, 1 otherwise.
#>
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$testHome = Join-Path ([IO.Path]::GetTempPath()) ('qbd-bridge-tests-' + [guid]::NewGuid().ToString('N'))
$env:QBD_BRIDGE_HOME = $testHome
Remove-Item Env:QBD_BRIDGE_TOKEN -ErrorAction SilentlyContinue
Import-Module (Join-Path $repoRoot 'QbdBridge\QbdBridge.psd1') -Force

$script:passed = 0
$script:failed = 0

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body; $script:passed++; Write-Host "  ok    $Name" }
    catch { $script:failed++; Write-Host "  FAIL  $Name`n        $($_.Exception.Message)" }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$What = 'value')
    if ("$Expected" -cne "$Actual") { throw "$What`n          expected: $Expected`n          actual:   $Actual" }
}

function Assert-True {
    param($Condition, [string]$What = 'condition')
    if (-not $Condition) { throw "Expected true: $What" }
}

function Assert-ErrorCode {
    # Runs the block and requires it to fail with the given bridge error code.
    param([string]$Code, [scriptblock]$Body)
    try { & $Body | Out-Null }
    catch {
        $actual = (ConvertTo-QbdErrorObject $_).code
        if ($actual -ne $Code) { throw "Expected error code '$Code' but got '$actual': $($_.Exception.Message)" }
        return
    }
    throw "Expected error code '$Code' but the call succeeded."
}

function Get-Inner {
    # The request XML without the outer QBXML element, for compact comparisons.
    param([System.Xml.XmlDocument]$Doc)
    return $Doc.DocumentElement.FirstChild.InnerXml
}

$config = ConvertTo-QbdConfig -Raw (ConvertFrom-Json @'
{
  "interopPath": "C:\\qbd-bridge-tests\\does-not-exist\\Interop.QBXMLRP2Lib.dll",
  "maxRequestsPerCall": 3,
  "companies": {
    "ro":  { "path": "C:\\qbd-bridge-tests\\does-not-exist\\ro.qbw" },
    "rw":  { "path": "C:\\qbd-bridge-tests\\does-not-exist\\rw.qbw", "access": "readwrite" },
    "del": { "path": "C:\\qbd-bridge-tests\\does-not-exist\\del.qbw", "access": "readwrite", "allowDelete": true },
    "narrow": { "path": "C:\\qbd-bridge-tests\\does-not-exist\\n.qbw", "access": "readwrite", "allowRequests": ["InvoiceAddRq"], "denyRequests": ["PayrollSummaryReportQueryRq"] }
  }
}
'@)

Write-Host 'Request building'
Test-Case 'keeps the caller field order and numbers requests' {
    $doc = New-QbdRequestDocument -Requests (ConvertFrom-Json '[{"type":"CustomerQueryRq","body":{"MaxReturned":5,"ActiveStatus":"All"}},{"type":"CompanyQueryRq"}]')
    Assert-Equal '<CustomerQueryRq requestID="1"><MaxReturned>5</MaxReturned><ActiveStatus>All</ActiveStatus></CustomerQueryRq><CompanyQueryRq requestID="2" />' (Get-Inner $doc)
    Assert-Equal 'stopOnError' $doc.DocumentElement.FirstChild.GetAttribute('onError')
}
Test-Case 'lists repeat the element; attributes, booleans, decimals and empty values' {
    $doc = New-QbdRequestDocument -Requests @(ConvertFrom-Json '{"type":"XRq","requestID":"a","attributes":{"iterator":"Start"},"body":{"Line":[{"Amount":10.50},{"Amount":2}],"Flag":true,"Gone":null,"Clear":"","Ref":{"@useMacro":"m","FullName":"A & B"}}}')
    Assert-Equal '<XRq requestID="a" iterator="Start"><Line><Amount>10.50</Amount></Line><Line><Amount>2</Amount></Line><Flag>true</Flag><Clear></Clear><Ref useMacro="m"><FullName>A &amp; B</FullName></Ref></XRq>' (Get-Inner $doc)
}
Test-Case 'a single-item list survives a JSON round trip' {
    $json = ConvertTo-QbdJson ([ordered]@{ requests = @(ConvertFrom-Json '{"type":"AccountQueryRq","body":{"ListID":["80000001-1"]}}') })
    $back = ConvertFrom-QbdJson $json
    $doc = New-QbdRequestDocument -Requests @($back.requests)
    Assert-Equal '<AccountQueryRq requestID="1"><ListID>80000001-1</ListID></AccountQueryRq>' (Get-Inner $doc)
}
Test-Case 'rejects bad request and element names' {
    Assert-ErrorCode 'invalid_request' { New-QbdRequestDocument -Requests @(ConvertFrom-Json '{"type":"CustomerQuery"}') }
    Assert-ErrorCode 'invalid_request' { New-QbdRequestDocument -Requests @(ConvertFrom-Json '{"type":"XRq","body":{"bad name":1}}') }
    Assert-ErrorCode 'invalid_request' { New-QbdRequestDocument -Requests @(ConvertFrom-Json '{"type":"XRq"}') -OnError 'rollbackOnError' }
}
Test-Case 'raw QBXML is reduced to one message set' {
    $doc = ConvertFrom-QbdRawRequest '<?xml version="1.0"?><?qbxml version="6.0"?><QBXML><QBXMLMsgsRq><InvoiceAddRq><InvoiceAdd/></InvoiceAddRq></QBXMLMsgsRq></QBXML>'
    Assert-Equal 'InvoiceAddRq' ((Get-QbdRequestNames $doc) -join ',')
    Assert-Equal 'stopOnError' $doc.DocumentElement.FirstChild.GetAttribute('onError')
    Assert-True ($doc.OuterXml -notmatch 'qbxml version') 'caller processing instructions are dropped'
}
Test-Case 'raw QBXML with a DTD or another message set is refused' {
    Assert-ErrorCode 'invalid_request' { ConvertFrom-QbdRawRequest '<!DOCTYPE QBXML [<!ENTITY x SYSTEM "file:///c:/windows/win.ini">]><QBXML><QBXMLMsgsRq><AccountQueryRq>&x;</AccountQueryRq></QBXMLMsgsRq></QBXML>' }
    Assert-ErrorCode 'invalid_request' { ConvertFrom-QbdRawRequest '<QBXML><QBXMLSubscriptionMsgsRq/></QBXML>' }
    Assert-ErrorCode 'invalid_request' { ConvertFrom-QbdRawRequest 'not xml' }
}
Test-Case 'the envelope carries the version and escapes non-ASCII text' {
    $doc = New-QbdRequestDocument -Requests @(@{ type = 'CustomerAddRq'; body = [ordered]@{ CustomerAdd = [ordered]@{ Name = ('Caf' + [char]0xE9) } } })
    $text = Format-QbdEnvelope $doc '16.0'
    Assert-True ($text.StartsWith('<?xml version="1.0" encoding="utf-8"?><?qbxml version="16.0"?><QBXML>')) 'header'
    Assert-True ($text.Contains('<Name>Caf&#233;</Name>')) 'numeric reference'
}

Write-Host 'Classification and policy'
Test-Case 'only QueryRq names are reads' {
    Assert-Equal 'read' (Get-QbdRequestKind 'GeneralDetailReportQueryRq')
    Assert-Equal 'write' (Get-QbdRequestKind 'InvoiceAddRq')
    Assert-Equal 'write' (Get-QbdRequestKind 'SomethingNewRq')
    Assert-Equal 'destructive' (Get-QbdRequestKind 'TxnDelRq')
    Assert-Equal 'destructive' (Get-QbdRequestKind 'TxnVoidRq')
    Assert-Equal 'destructive' (Get-QbdRequestKind 'ListMergeRq')
}
Test-Case 'policy blocks writes, deletes and unlisted requests' {
    Assert-ErrorCode 'not_a_query' { Test-QbdRequestPolicy $config $config.companies['rw'] @('InvoiceAddRq') 'query' }
    Assert-ErrorCode 'read_only_company' { Test-QbdRequestPolicy $config $config.companies['ro'] @('InvoiceAddRq') 'write' }
    Assert-ErrorCode 'destructive_not_allowed' { Test-QbdRequestPolicy $config $config.companies['rw'] @('TxnDelRq') 'write' }
    Assert-ErrorCode 'request_denied' { Test-QbdRequestPolicy $config $config.companies['narrow'] @('BillAddRq') 'write' }
    Assert-ErrorCode 'request_denied' { Test-QbdRequestPolicy $config $config.companies['narrow'] @('PayrollSummaryReportQueryRq') 'query' }
    Assert-ErrorCode 'too_many_requests' { Test-QbdRequestPolicy $config $config.companies['rw'] @('AQueryRq', 'BQueryRq', 'CQueryRq', 'DQueryRq') 'query' }
    Test-QbdRequestPolicy $config $config.companies['ro'] @('CustomerQueryRq') 'query'
    Test-QbdRequestPolicy $config $config.companies['del'] @('TxnDelRq') 'write'
    Test-QbdRequestPolicy $config $config.companies['narrow'] @('InvoiceAddRq', 'CustomerQueryRq') 'write'
}

Write-Host 'Configuration'
Test-Case 'defaults are safe' {
    Assert-Equal 'read' $config.companies['ro'].access
    Assert-Equal 'False' $config.companies['rw'].allowDelete
    Assert-Equal 'SingleUser' $config.companies['ro'].fileMode
    Assert-Equal 'NotNeeded' $config.companies['ro'].personalData
    Assert-Equal 'QBD Agent Bridge' $config.applicationName
}
Test-Case 'bad companies are refused' {
    Assert-ErrorCode 'invalid_config' { ConvertTo-QbdConfig (ConvertFrom-Json '{"companies":{"Bad Key":{"path":"C:\\a\\b.qbw"}}}') }
    Assert-ErrorCode 'invalid_config' { ConvertTo-QbdConfig (ConvertFrom-Json '{"companies":{"a":{"path":"relative\\b.qbw"}}}') }
    Assert-ErrorCode 'invalid_config' { ConvertTo-QbdConfig (ConvertFrom-Json '{"companies":{"a":{"path":"C:\\a\\b.txt"}}}') }
    Assert-ErrorCode 'invalid_config' { ConvertTo-QbdConfig (ConvertFrom-Json '{"companies":{"a":{"path":"C:\\a\\b.qbw","access":"admin"}}}') }
    Assert-ErrorCode 'unknown_company' { Get-QbdCompany $config 'nope' }
}
Test-Case 'the example config is valid' {
    $example = ConvertTo-QbdConfig (ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $repoRoot 'config\config.example.json'))))
    Assert-Equal 2 $example.companies.Count
}

Write-Host 'Named operations'
Test-Case 'fields are put into QBXML order' {
    $request = New-QbdOperationRequest 'customer.add' (ConvertFrom-Json '{"Email":"a@example.com","BillAddress":{"City":"Town","Addr1":"1 Main"},"TermsRef":{"FullName":"Net 30"},"Name":"Acme"}')
    $doc = New-QbdRequestDocument -Requests @($request)
    Assert-Equal '<CustomerAddRq requestID="1"><CustomerAdd><Name>Acme</Name><BillAddress><Addr1>1 Main</Addr1><City>Town</City></BillAddress><Email>a@example.com</Email><TermsRef><FullName>Net 30</FullName></TermsRef></CustomerAdd></CustomerAddRq>' (Get-Inner $doc)
}
Test-Case 'journal entry lines are ordered and repeated' {
    $request = New-QbdOperationRequest 'journal_entry.add' (ConvertFrom-Json '{"JournalCreditLine":[{"Amount":"100.00","AccountRef":{"FullName":"Rent Income"}}],"JournalDebitLine":[{"Memo":"m","Amount":"100.00","AccountRef":{"FullName":"Checking"}}],"TxnDate":"2026-01-31"}')
    $doc = New-QbdRequestDocument -Requests @($request)
    Assert-Equal '<JournalEntryAddRq requestID="1"><JournalEntryAdd><TxnDate>2026-01-31</TxnDate><JournalDebitLine><AccountRef><FullName>Checking</FullName></AccountRef><Amount>100.00</Amount><Memo>m</Memo></JournalDebitLine><JournalCreditLine><AccountRef><FullName>Rent Income</FullName></AccountRef><Amount>100.00</Amount></JournalCreditLine></JournalEntryAdd></JournalEntryAddRq>' (Get-Inner $doc)
}
Test-Case 'queries have no wrapper and keep iterator attributes' {
    $request = New-QbdOperationRequest 'invoice.query' (ConvertFrom-Json '{"IncludeLineItems":true,"@iterator":"Start","TxnDateRangeFilter":{"ToTxnDate":"2026-01-31","FromTxnDate":"2026-01-01"},"MaxReturned":100}')
    $doc = New-QbdRequestDocument -Requests @($request)
    Assert-Equal '<InvoiceQueryRq requestID="1" iterator="Start"><MaxReturned>100</MaxReturned><TxnDateRangeFilter><FromTxnDate>2026-01-01</FromTxnDate><ToTxnDate>2026-01-31</ToTxnDate></TxnDateRangeFilter><IncludeLineItems>true</IncludeLineItems></InvoiceQueryRq>' (Get-Inner $doc)
}
Test-Case 'reports never display in the QuickBooks window by default' {
    $request = New-QbdOperationRequest 'report.general_detail' (ConvertFrom-Json '{"ReportBasis":"Cash","IncludeColumn":["Date","Amount"],"ReportPeriod":{"ToReportDate":"2026-01-31","FromReportDate":"2026-01-01"},"GeneralDetailReportType":"GeneralLedger"}')
    $doc = New-QbdRequestDocument -Requests @($request)
    Assert-Equal '<GeneralDetailReportQueryRq requestID="1"><GeneralDetailReportType>GeneralLedger</GeneralDetailReportType><DisplayReport>false</DisplayReport><ReportPeriod><FromReportDate>2026-01-01</FromReportDate><ToReportDate>2026-01-31</ToReportDate></ReportPeriod><IncludeColumn>Date</IncludeColumn><IncludeColumn>Amount</IncludeColumn><ReportBasis>Cash</ReportBasis></GeneralDetailReportQueryRq>' (Get-Inner $doc)
}
Test-Case 'unknown fields and operations are errors, not silent drops' {
    Assert-ErrorCode 'unknown_field' { New-QbdOperationRequest 'customer.add' (ConvertFrom-Json '{"Name":"A","Emial":"x"}') }
    Assert-ErrorCode 'unknown_field' { New-QbdOperationRequest 'customer.add' (ConvertFrom-Json '{"Name":"A","BillAddress":{"Zip":"1"}}') }
    Assert-ErrorCode 'unknown_operation' { New-QbdOperationRequest 'customer.explode' $null }
}
Test-Case 'every operation points at an order table and the catalog lists them all' {
    $catalog = @(Get-QbdOperationCatalog)
    Assert-True ($catalog.Count -ge 35) 'catalog size'
    foreach ($item in $catalog) {
        Assert-True ($item.qbxml -match 'Rq$') "$($item.operation) request name"
        if ($item.operation -match '\.(add|update)$') { Assert-Equal 'write' $item.kind "$($item.operation) kind" }
        if ($item.operation -match '\.(query|get)$' -or $item.operation -like 'report.*') { Assert-Equal 'read' $item.kind "$($item.operation) kind" }
    }
}

Write-Host 'Response parsing'
Test-Case 'statuses, lists and attributes' {
    $parsed = ConvertFrom-QbdResponse '<?xml version="1.0" ?><QBXML><QBXMLMsgsRs><CustomerQueryRs requestID="1" statusCode="0" statusSeverity="Info" statusMessage="Status OK" iteratorRemainingCount="7" iteratorID="{abc}"><CustomerRet><ListID>1</ListID><Name>A</Name><BillAddress><City>Town</City></BillAddress><DataExtRet><DataExtName>x</DataExtName></DataExtRet></CustomerRet></CustomerQueryRs><InvoiceQueryRs requestID="2" statusCode="1" statusSeverity="Info" statusMessage="No match" /></QBXMLMsgsRs></QBXML>'
    Assert-True $parsed.ok 'ok'
    Assert-Equal 2 $parsed.responses.Count
    $first = $parsed.responses[0]
    Assert-Equal 0 $first.statusCode
    Assert-Equal '7' $first.iteratorRemainingCount
    Assert-Equal 'Town' $first.data['CustomerRet'][0]['BillAddress']['City']
    Assert-Equal 'x' $first.data['CustomerRet'][0]['DataExtRet'][0]['DataExtName']
    Assert-Equal 1 $parsed.responses[1].statusCode
    $json = ConvertTo-QbdJson $parsed
    Assert-True ($json.Contains('"CustomerRet":[{"ListID":"1"')) 'a single record is still a JSON list'
    Assert-True ($json.Contains('"data":{}')) 'an empty response has an empty data object'
}
Test-Case 'an Error severity makes the result not ok' {
    $parsed = ConvertFrom-QbdResponse '<QBXML><QBXMLMsgsRs><InvoiceAddRs requestID="1" statusCode="3140" statusSeverity="Error" statusMessage="There is an invalid reference to QuickBooks Customer." /></QBXMLMsgsRs></QBXML>'
    Assert-True (-not $parsed.ok) 'not ok'
    Assert-Equal 3140 $parsed.responses[0].statusCode
    Assert-ErrorCode 'invalid_response' { ConvertFrom-QbdResponse '<QBXML><Other/></QBXML>' }
}
Test-Case 'reports are flattened to named columns' {
    $parsed = ConvertFrom-QbdResponse '<QBXML><QBXMLMsgsRs><GeneralDetailReportQueryRs requestID="1" statusCode="0" statusSeverity="Info" statusMessage="Status OK"><ReportRet><ReportTitle>General Ledger</ReportTitle><ReportBasis>Cash</ReportBasis><ColDesc colID="1" dataType="STRTYPE"><ColTitle titleRow="1" /><ColType>Blank</ColType></ColDesc><ColDesc colID="2" dataType="DATETYPE"><ColTitle titleRow="1" value="Date" /><ColType>Date</ColType></ColDesc><ColDesc colID="3" dataType="AMTTYPE"><ColTitle titleRow="1" value="Amount" /><ColType>Amount</ColType></ColDesc><ReportData><TextRow rowNumber="1" value="Checking" /><DataRow rowNumber="2"><RowData rowType="account" value="Checking" /><ColData colID="2" value="2026-01-05" /><ColData colID="3" value="-12.50" /></DataRow><TotalRow rowNumber="3"><ColData colID="1" value="TOTAL" /><ColData colID="3" value="-12.50" /></TotalRow></ReportData></ReportRet></GeneralDetailReportQueryRs></QBXMLMsgsRs></QBXML>'
    $report = $parsed.responses[0].report
    Assert-Equal 'Column 1,Date,Amount' ($report.columns -join ',')
    Assert-Equal 3 $report.rowCount
    Assert-Equal 'DataRow' $report.rows[1].rowType
    Assert-Equal 'Checking' $report.rows[1].label
    Assert-Equal '-12.50' $report.rows[1].cells['Amount']
    Assert-Equal 'TOTAL' $report.rows[2].cells['Column 1']
    Assert-True (-not $parsed.responses[0].Contains('data')) 'raw report omitted unless asked'
}

Write-Host 'Engine guards (all return before any QuickBooks call)'
$writeArguments = ConvertFrom-Json '{"company":"rw","requests":[{"type":"CustomerAddRq","body":{"CustomerAdd":{"Name":"Acme"}}}],"idempotencyKey":"k-1"}'
Test-Case 'dry run returns the QBXML and sends nothing' {
    $result = ConvertFrom-QbdJson (Invoke-QbdTool -Config $config -Name 'qbd_write' -Arguments (ConvertFrom-Json '{"company":"rw","dryRun":true,"requests":[{"type":"CustomerAddRq","body":{"CustomerAdd":{"Name":"Acme"}}}]}'))
    Assert-True $result.dryRun 'dryRun'
    Assert-Equal 'write' $result.kind
    Assert-True ($result.qbxml.Contains('<CustomerAdd><Name>Acme</Name></CustomerAdd>')) 'qbxml'
}
Test-Case 'a change without an idempotency key is refused' {
    Assert-ErrorCode 'idempotency_key_required' { Invoke-QbdTool -Config $config -Name 'qbd_write' -Arguments (ConvertFrom-Json '{"company":"rw","requests":[{"type":"CustomerAddRq"}]}') }
    Assert-ErrorCode 'idempotency_key_required' { Invoke-QbdTool -Config $config -Name 'qbd_operation' -Arguments (ConvertFrom-Json '{"company":"rw","operation":"class.add","data":{"Name":"A"}}') }
}
Test-Case 'policy is enforced through the tools' {
    Assert-ErrorCode 'not_a_query' { Invoke-QbdTool -Config $config -Name 'qbd_query' -Arguments (ConvertFrom-Json '{"company":"rw","qbxml":"<QBXML><QBXMLMsgsRq><TxnDelRq/></QBXMLMsgsRq></QBXML>"}') }
    Assert-ErrorCode 'read_only_company' { Invoke-QbdTool -Config $config -Name 'qbd_operation' -Arguments (ConvertFrom-Json '{"company":"ro","operation":"class.add","data":{"Name":"A"},"idempotencyKey":"x"}') }
    Assert-ErrorCode 'destructive_not_allowed' { Invoke-QbdTool -Config $config -Name 'qbd_operation' -Arguments (ConvertFrom-Json '{"company":"rw","operation":"transaction.delete","data":{"TxnDelType":"Invoice","TxnID":"1"},"idempotencyKey":"x"}') }
    Assert-ErrorCode 'unknown_company' { Invoke-QbdTool -Config $config -Name 'qbd_query' -Arguments (ConvertFrom-Json '{"company":"zzz","requests":[{"type":"CompanyQueryRq"}]}') }
    Assert-ErrorCode 'invalid_request' { Invoke-QbdTool -Config $config -Name 'qbd_query' -Arguments (ConvertFrom-Json '{"company":"ro"}') }
    Assert-ErrorCode 'unknown_tool' { Invoke-QbdTool -Config $config -Name 'qbd_nope' -Arguments $null }
}
Test-Case 'a missing company file stops the call and frees the key for a retry' {
    Assert-ErrorCode 'company_file_missing' { Invoke-QbdTool -Config $config -Name 'qbd_write' -Arguments $writeArguments }
    Assert-True ($null -eq (Get-QbdIdempotencyRecord $config 'rw' 'k-1')) 'no record is left when nothing was sent'
    Assert-True (-not (Get-QbdSessionInfo).open) 'no session is left open'
}
Test-Case 'a completed key replays the first result; a pending key reports unknown outcome' {
    $doc = New-QbdRequestDocument -Requests @($writeArguments.requests)
    $sha = Get-QbdSha256 $doc.DocumentElement.OuterXml
    Set-QbdIdempotencyRecord $config 'rw' 'k-1' $sha 'complete' '{"ok":true,"responses":[{"type":"CustomerAddRs","statusCode":0}]}'
    $replay = ConvertFrom-QbdJson (Invoke-QbdTool -Config $config -Name 'qbd_write' -Arguments $writeArguments)
    Assert-True $replay.replayed 'replayed'
    Assert-Equal 'CustomerAddRs' $replay.original.responses[0].type

    Set-QbdIdempotencyRecord $config 'rw' 'k-1' 'some-other-request' 'complete' '{}'
    Assert-ErrorCode 'idempotency_key_reused' { Invoke-QbdTool -Config $config -Name 'qbd_write' -Arguments $writeArguments }

    Set-QbdIdempotencyRecord $config 'rw' 'k-1' $sha 'pending' $null
    Assert-ErrorCode 'outcome_unknown' { Invoke-QbdTool -Config $config -Name 'qbd_write' -Arguments $writeArguments }
    Remove-QbdIdempotencyRecord $config 'rw' 'k-1'
}
Test-Case 'the audit log recorded the failed attempt without the request body' {
    $log = Get-ChildItem -LiteralPath (Join-Path $testHome 'audit') -Filter '*.jsonl' | Select-Object -First 1
    $entry = ConvertFrom-Json (@(Get-Content -LiteralPath $log.FullName)[-1])
    Assert-Equal 'rw' $entry.company
    Assert-Equal 'False' $entry.sent
    Assert-Equal 'company_file_missing' $entry.error.code
}

Write-Host 'MCP and HTTP message handling'
Test-Case 'MCP initialize, tools/list and notifications' {
    $init = Get-QbdMcpReply -Config $config -ScriptPath 'unused' -Message (ConvertFrom-Json '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}')
    Assert-Equal '2024-11-05' $init.result.protocolVersion
    Assert-Equal 1 $init.id
    $list = Get-QbdMcpReply -Config $config -ScriptPath 'unused' -Message (ConvertFrom-Json '{"jsonrpc":"2.0","id":"b","method":"tools/list"}')
    Assert-Equal ((Get-QbdToolNames | Sort-Object) -join ',') ((@($list.result.tools | ForEach-Object { $_.name }) | Sort-Object) -join ',')
    $json = ConvertTo-QbdJson $list
    Assert-True ($json.Contains('"inputSchema":{')) 'schemas serialize'
    Assert-True ($null -eq (Get-QbdMcpReply -Config $config -ScriptPath 'unused' -Message (ConvertFrom-Json '{"jsonrpc":"2.0","method":"notifications/initialized"}'))) 'no reply to a notification'
    $unknown = Get-QbdMcpReply -Config $config -ScriptPath 'unused' -Message (ConvertFrom-Json '{"jsonrpc":"2.0","id":3,"method":"resources/list"}')
    Assert-Equal -32601 $unknown.error.code
}
Test-Case 'MCP tools/call answers local tools without a worker' {
    $reply = Get-QbdMcpReply -Config $config -ScriptPath 'unused' -Message (ConvertFrom-Json '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"qbd_list_companies","arguments":{}}}')
    Assert-True (-not $reply.result.isError) 'not an error'
    $payload = ConvertFrom-QbdJson $reply.result.content[0].text
    Assert-Equal 4 @($payload.companies).Count
    Assert-Equal 'False' $payload.companies[0].authorized
    $bad = Get-QbdMcpReply -Config $config -ScriptPath 'unused' -Message (ConvertFrom-Json '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"qbd_nope"}}')
    Assert-True $bad.result.isError 'unknown tool is a tool error'
}
Test-Case 'HTTP needs the token and refuses browser origins' {
    $call = { param($method, $path, $auth, $origin) Get-QbdHttpReply -Config $config -ScriptPath 'unused' -Token 'secret-token' -Method $method -Path $path -Authorization $auth -Origin $origin -Body '{}' }
    Assert-Equal 200 (& $call 'GET' '/health' $null $null).Status
    Assert-Equal 401 (& $call 'GET' '/tools' $null $null).Status
    Assert-Equal 401 (& $call 'GET' '/tools' 'Bearer wrong-token' $null).Status
    Assert-Equal 401 (& $call 'GET' '/tools' 'Bearer secret-toke' $null).Status
    Assert-Equal 403 (& $call 'GET' '/tools' 'Bearer secret-token' 'https://example.com').Status
    Assert-Equal 200 (& $call 'GET' '/tools' 'Bearer secret-token' $null).Status
    Assert-Equal 200 (& $call 'POST' '/tools/qbd_list_operations' 'Bearer secret-token' $null).Status
    Assert-Equal 404 (& $call 'GET' '/nope' 'Bearer secret-token' $null).Status
}
Test-Case 'the HTTP token is stored encrypted and read back' {
    $token = New-QbdHttpToken
    Assert-True ($token.Length -ge 40) 'length'
    Assert-Equal $token (Get-QbdHttpToken)
    $stored = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes((Get-QbdTokenPath)))
    Assert-True (-not $stored.Contains($token)) 'not stored in clear text'
}

$temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
$resolvedHome = [IO.Path]::GetFullPath($testHome)
if (-not $resolvedHome.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase) -or
    [IO.Path]::GetFileName($resolvedHome) -notlike 'qbd-bridge-tests-*') { throw 'Unsafe base-test cleanup path.' }
if (Test-Path -LiteralPath $resolvedHome) { Remove-Item -LiteralPath $resolvedHome -Recurse -Force }
Write-Host ''
Write-Host "Base tests: $script:passed passed, $script:failed failed"

# Each suite owns module mocks and may call exit. Isolate it in a child process
# so failures never skip the remaining suites or contaminate their module state.
$suitePassed = 0
$suiteFailed = 0
$powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
foreach ($suite in 'Write-Safety.Tests.ps1', 'Authorization.Tests.ps1', 'Cli-Timeout.Tests.ps1', 'Live-Accounting.Tests.ps1') {
    Write-Host ''
    Write-Host $suite
    try {
        $suitePath = Join-Path $PSScriptRoot $suite
        if (-not (Test-Path -LiteralPath $suitePath -PathType Leaf)) { throw "Required test suite is missing: $suite" }
        & $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $suitePath
        if ($LASTEXITCODE -ne 0) { throw "Suite exited with code $LASTEXITCODE." }
        $suitePassed++
    }
    catch { $suiteFailed++; Write-Host "  FAIL  $suite`: $($_.Exception.Message)" }
}
Write-Host ''
Write-Host "Offline results: $script:passed base checks passed, $script:failed failed; $suitePassed regression suites passed, $suiteFailed failed."
if ($script:failed -gt 0 -or $suiteFailed -gt 0) { exit 1 }
