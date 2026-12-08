# Local HTTP API for callers that are not MCP clients (scripts, workflow tools).
# Listens on the loopback interface only and requires a bearer token.

function Get-QbdTokenPath { return (Join-Path (Get-QbdHome) 'http-token.bin') }

function New-QbdHttpToken {
    # Creates a new token, stores it encrypted for this Windows user, and returns it.
    Add-Type -AssemblyName System.Security
    $bytes = New-Object byte[] 32
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    $token = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $protected = [System.Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($token), $null, 'CurrentUser')
    [void][IO.Directory]::CreateDirectory((Get-QbdHome))
    [IO.File]::WriteAllBytes((Get-QbdTokenPath), $protected)
    return $token
}

function Get-QbdHttpToken {
    # The QBD_BRIDGE_TOKEN environment variable wins; otherwise the stored token.
    if ($env:QBD_BRIDGE_TOKEN) { return $env:QBD_BRIDGE_TOKEN }
    $path = Get-QbdTokenPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    Add-Type -AssemblyName System.Security
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($path), $null, 'CurrentUser')
    return [Text.Encoding]::UTF8.GetString($bytes)
}

function Test-QbdTokenMatch {
    # Constant-time comparison.
    param([string]$Expected, [string]$Presented)
    if ($null -eq $Presented) { return $false }
    $a = [Text.Encoding]::UTF8.GetBytes($Expected)
    $b = [Text.Encoding]::UTF8.GetBytes($Presented)
    $difference = $a.Length -bxor $b.Length
    for ($i = 0; $i -lt $a.Length; $i++) { $difference = $difference -bor ($a[$i] -bxor $b[$i % [Math]::Max(1, $b.Length)]) }
    return ($difference -eq 0 -and $b.Length -gt 0)
}

function Send-QbdHttpReply {
    param($Context, [int]$Status, [string]$Json)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Json)
    $Context.Response.StatusCode = $Status
    $Context.Response.ContentType = 'application/json; charset=utf-8'
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.Close()
}

function Get-QbdHttpReply {
    # Routes one request. Returns @{ Status; Json }.
    #   GET  /health          no token needed; says only that the bridge is up
    #   GET  /tools           tool list with input schemas
    #   POST /tools/<name>    body = the tool's arguments as JSON
    param($Config, [string]$ScriptPath, [string]$Token, [string]$Method, [string]$Path, [string]$Authorization, [string]$Origin, [string]$Body)
    $fail = { param($status, $code, $message) @{ Status = $status; Json = (ConvertTo-QbdJson ([ordered]@{ ok = $false; error = [ordered]@{ code = $code; message = $message } })) } }

    # A browser page must never be able to drive the bridge.
    if ($Origin) { return (& $fail 403 'forbidden' 'Requests from web pages are not accepted.') }
    if ($Method -eq 'GET' -and $Path -eq '/health') { return @{ Status = 200; Json = (ConvertTo-QbdJson ([ordered]@{ ok = $true; name = 'qbd-bridge'; version = $script:QbdVersion })) } }

    $presented = if ($Authorization -match '^Bearer\s+(.+)$') { $Matches[1].Trim() } else { $null }
    if (-not (Test-QbdTokenMatch -Expected $Token -Presented $presented)) { return (& $fail 401 'unauthorized' 'Send the bridge token as "Authorization: Bearer <token>".') }

    if ($Method -eq 'GET' -and $Path -eq '/tools') { return @{ Status = 200; Json = (ConvertTo-QbdJson ([ordered]@{ ok = $true; tools = @(Get-QbdToolDefinitions) })) } }
    if ($Method -eq 'POST' -and $Path -match '^/tools/([a-z_]+)$') {
        $tool = $Matches[1]
        try { $arguments = ConvertFrom-QbdJson $Body }
        catch { return (& $fail 400 'invalid_json' $_.Exception.Message) }
        $outcome = Invoke-QbdFrontEndTool -Config $Config -ScriptPath $ScriptPath -Tool $tool -Arguments $arguments
        $status = if ($outcome.Ok) { 200 } elseif ($outcome.Json -match '"code":"(timeout|worker_exited|quickbooks_sdk_error|outcome_unknown|busy)"') { 502 } else { 400 }
        return @{ Status = $status; Json = $outcome.Json }
    }
    return (& $fail 404 'not_found' 'Use GET /health, GET /tools or POST /tools/<name>.')
}

function Start-QbdHttpServer {
    param($Config, [string]$ScriptPath, [int]$Port = 0)
    $token = Get-QbdHttpToken
    if (-not $token) { throw (New-QbdError 'token_missing' 'No HTTP token exists.' 'Run "qbd token-new" once, or set the QBD_BRIDGE_TOKEN environment variable.') }
    if ($Port -le 0) { $Port = $Config.httpPort }
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$Port/")
    $listener.Start()
    [Console]::Error.WriteLine("qbd: listening on http://127.0.0.1:$Port/ (loopback only). Press Ctrl+C to stop.")
    try {
        while ($listener.IsListening) {
            $pending = $listener.BeginGetContext($null, $null)
            while (-not $pending.AsyncWaitHandle.WaitOne(1000)) { }
            $context = $listener.EndGetContext($pending)
            try {
                $request = $context.Request
                $body = ''
                if ($request.HasEntityBody) {
                    $reader = New-Object IO.StreamReader($request.InputStream, [Text.Encoding]::UTF8)
                    try { $body = $reader.ReadToEnd() } finally { $reader.Close() }
                }
                $reply = Get-QbdHttpReply -Config $Config -ScriptPath $ScriptPath -Token $token -Method $request.HttpMethod -Path $request.Url.AbsolutePath `
                    -Authorization $request.Headers['Authorization'] -Origin $request.Headers['Origin'] -Body $body
                Send-QbdHttpReply -Context $context -Status $reply.Status -Json $reply.Json
            }
            catch {
                try { Send-QbdHttpReply -Context $context -Status 500 -Json (ConvertTo-QbdJson ([ordered]@{ ok = $false; error = (ConvertTo-QbdErrorObject $_) })) } catch { }
            }
        }
    }
    finally {
        $listener.Close()
        Stop-QbdWorker -Graceful
    }
}
