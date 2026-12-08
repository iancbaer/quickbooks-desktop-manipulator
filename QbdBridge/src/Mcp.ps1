# Model Context Protocol server over stdio (newline-delimited JSON-RPC 2.0).
# This is how an AI agent normally uses the bridge.

function Get-QbdToolDefinitions {
    $company = @{ type = 'string'; description = 'Company key from qbd_list_companies.' }
    $requests = @{
        type = 'array'
        description = 'QBXML requests as JSON. Each item: { "type": "CustomerQueryRq", "body": { ... }, "requestID": "optional" }. Body keys are QBXML element names IN QBXML ORDER; a list repeats the element; "@name" sets an attribute.'
        items = @{ type = 'object' }
    }
    $qbxml = @{ type = 'string'; description = 'Alternative to requests: raw QBXML text with one QBXMLMsgsRq element.' }
    $dryRun = @{ type = 'boolean'; description = 'Build and policy-check the request and return the QBXML without sending it.' }
    $saveAs = @{ type = 'string'; description = 'Write the full result to a JSON file with this name in the bridge exports folder and return a summary. Large results are saved automatically.' }
    $idempotencyKey = @{ type = 'string'; description = 'Required when the call changes data. A unique name for this business action. Retrying with the same key never applies the change twice.' }

    return @(
        [ordered]@{
            name = 'qbd_list_companies'
            description = 'List the QuickBooks Desktop company files this bridge may access, whether each is read-only or read/write, and whether it has been authorized.'
            inputSchema = @{ type = 'object'; properties = @{} }
        }
        [ordered]@{
            name = 'qbd_authorization'
            description = 'Coordinate one company approval. status returns the exact configured identity and instructions without connecting to QuickBooks. request triggers the normal Application Certificate after the company is opened as Admin; approve it in QuickBooks under the user''s authorization. verify requires QuickBooks fully closed and proves unattended access. Never marks an open-company approval as verified.'
            inputSchema = @{
                type = 'object'
                properties = @{ company = $company; action = @{ type = 'string'; enum = @('status', 'request', 'verify'); description = 'Default status. request waits for the QuickBooks certificate dialog and returns PendingVerification. Close QuickBooks normally before verify.' } }
                required = @('company')
            }
        }
        [ordered]@{
            name = 'qbd_list_operations'
            description = 'List the named operations for qbd_operation with their fields. Use these for common reads and writes; field order is handled for you.'
            inputSchema = @{ type = 'object'; properties = @{} }
        }
        [ordered]@{
            name = 'qbd_operation'
            description = 'Run one named operation (for example customer.query, invoice.add, journal_entry.add, report.general_detail) against a company. Operations that change data need an idempotencyKey and a read/write company.'
            inputSchema = @{
                type = 'object'
                properties = [ordered]@{
                    company = $company
                    operation = @{ type = 'string'; description = 'Operation name from qbd_list_operations.' }
                    data = @{ type = 'object'; description = 'Fields for the operation, in any order.' }
                    idempotencyKey = $idempotencyKey; dryRun = $dryRun; saveAs = $saveAs
                }
                required = @('company', 'operation')
            }
        }
        [ordered]@{
            name = 'qbd_query'
            description = 'Read from a company with any QBXML query or report request. Refuses every request that is not a query.'
            inputSchema = @{
                type = 'object'
                properties = [ordered]@{
                    company = $company; requests = $requests; qbxml = $qbxml; saveAs = $saveAs
                    includeRawReport = @{ type = 'boolean'; description = 'For report queries, also return the raw report structure next to the flattened rows.' }
                }
                required = @('company')
            }
        }
        [ordered]@{
            name = 'qbd_write'
            description = 'Send any QBXML requests that add, change, void or delete records. Needs a read/write company and an idempotencyKey. QuickBooks does not roll back a multi-request call: check every response. Use dryRun first when unsure.'
            inputSchema = @{
                type = 'object'
                properties = [ordered]@{
                    company = $company; requests = $requests; qbxml = $qbxml; idempotencyKey = $idempotencyKey; dryRun = $dryRun
                    onError = @{ type = 'string'; enum = @('stopOnError', 'continueOnError'); description = 'Default stopOnError.' }
                }
                required = @('company')
            }
        }
        [ordered]@{
            name = 'qbd_session'
            description = 'Show or close the bridge session with QuickBooks. Closing releases the company file.'
            inputSchema = @{
                type = 'object'
                properties = @{ action = @{ type = 'string'; enum = @('status', 'close') } }
            }
        }
    )
}

function Get-QbdMcpReply {
    # Handles one JSON-RPC message. Returns the reply object, or $null for a notification.
    param($Config, [string]$ScriptPath, $Message)
    $id = Get-QbdProp $Message 'id'
    $method = [string](Get-QbdProp $Message 'method' '')
    $isRequest = ($null -ne $Message) -and ($null -ne $Message.PSObject.Properties['id'])
    if (-not $isRequest) { return $null }

    $result = $null
    $rpcError = $null
    switch ($method) {
        'initialize' {
            $requested = [string](Get-QbdProp (Get-QbdProp $Message 'params') 'protocolVersion' '')
            $supported = @('2025-06-18', '2025-03-26', '2024-11-05')
            $result = [ordered]@{
                protocolVersion = if ($supported -contains $requested) { $requested } else { $supported[0] }
                capabilities = @{ tools = @{} }
                serverInfo = [ordered]@{ name = 'qbd-bridge'; version = $script:QbdVersion }
                instructions = 'Reads and writes QuickBooks Desktop company files. Start with qbd_list_companies. Prefer qbd_operation; use qbd_query and qbd_write for anything it does not cover. Every change needs an idempotencyKey. Query before you write, and read each response status after you write.'
            }
        }
        'ping' { $result = @{} }
        'tools/list' { $result = @{ tools = @(Get-QbdToolDefinitions) } }
        'tools/call' {
            $params = Get-QbdProp $Message 'params'
            $outcome = Invoke-QbdFrontEndTool -Config $Config -ScriptPath $ScriptPath -Tool ([string](Get-QbdProp $params 'name')) -Arguments (Get-QbdProp $params 'arguments')
            $result = [ordered]@{ content = @([ordered]@{ type = 'text'; text = $outcome.Json }); isError = (-not $outcome.Ok) }
        }
        default { $rpcError = [ordered]@{ code = -32601; message = "Method not found: $method" } }
    }
    $reply = [ordered]@{ jsonrpc = '2.0'; id = $id }
    if ($null -ne $rpcError) { $reply.error = $rpcError } else { $reply.result = $result }
    return $reply
}

function Start-QbdMcpServer {
    param($Config, [string]$ScriptPath)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $reader = New-Object IO.StreamReader([Console]::OpenStandardInput(), $utf8)
    $writer = New-Object IO.StreamWriter([Console]::OpenStandardOutput(), $utf8)
    $writer.AutoFlush = $true
    $writer.NewLine = "`n"
    try {
        while ($true) {
            $line = $reader.ReadLine()
            if ($null -eq $line) { break }
            if (-not $line.Trim()) { continue }
            $reply = $null
            try {
                $message = ConvertFrom-Json -InputObject $line
                $reply = Get-QbdMcpReply -Config $Config -ScriptPath $ScriptPath -Message $message
            }
            catch {
                $reply = [ordered]@{ jsonrpc = '2.0'; id = $null; error = [ordered]@{ code = -32700; message = 'Parse error: ' + $_.Exception.Message } }
            }
            if ($null -ne $reply) { $writer.WriteLine((ConvertTo-QbdJson $reply)) }
        }
    }
    finally { Stop-QbdWorker -Graceful }
}
