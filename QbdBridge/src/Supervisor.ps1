# Worker process and its supervisor.
#
# A QuickBooks SDK call cannot be cancelled from the calling thread, and a dialog
# in the QuickBooks window can block one forever. So the CLI and servers do
# not call QuickBooks themselves. They hand each call to a worker process and
# wait with a timeout. When a call times out, the supervisor ends the WORKER
# (never QuickBooks) and starts a fresh one for the next call.
#
# Wire format, one line each way, UTF-8:
#   request : JSON  { "id": "...", "tool": "...", "arguments": { ... } }
#   reply   : <id> <ok|err> <JSON>

$script:QbdWorker = $null
$script:QbdWorkerCallId = $null

function Start-QbdWorkerLoop {
    # Body of "qbd worker". Owns the QuickBooks session and keeps it warm for
    # sessionIdleSeconds when that setting is above zero.
    param($Config)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $reader = New-Object IO.StreamReader([Console]::OpenStandardInput(), $utf8)
    $writer = New-Object IO.StreamWriter([Console]::OpenStandardOutput(), $utf8)
    $writer.AutoFlush = $true
    $writer.NewLine = "`n"
    $keep = ($Config.sessionIdleSeconds -gt 0)
    try {
        while ($true) {
            $pending = $reader.ReadLineAsync()
            while (-not $pending.Wait(1000)) {
                $info = Get-QbdSessionInfo
                if ($info.open -and $info.idleSeconds -ge $Config.sessionIdleSeconds) { [void](Close-QbdSession -Config $Config) }
            }
            $line = $pending.Result
            if ($null -eq $line) { break }
            if (-not $line.Trim()) { continue }
            $id = '-'
            try {
                $message = ConvertFrom-QbdJson $line
                $id = [string](Get-QbdProp $message 'id' '-')
                $script:QbdWorkerCallId = $id
                $output = @(Invoke-QbdTool -Config $Config -Name ([string](Get-QbdProp $message 'tool')) -Arguments (Get-QbdProp $message 'arguments') -KeepSession $keep)
                $json = [string]$output[-1]
                $status = if ([bool](Get-QbdProp (ConvertFrom-QbdJson $json) 'ok' $false)) { 'ok' } else { 'err' }
                $writer.WriteLine("$id $status $json")
            }
            catch {
                $writer.WriteLine("$id err " + (ConvertTo-QbdJson ([ordered]@{ ok = $false; error = (ConvertTo-QbdErrorObject $_) })))
            }
            finally { $script:QbdWorkerCallId = $null }
        }
    }
    finally { [void](Close-QbdSession -Config $Config) }
}

function Stop-QbdWorker {
    # Ends the worker process. -Graceful closes its input first so it can end its
    # QuickBooks session cleanly.
    param([switch]$Graceful, [ValidateRange(0, 120)][int]$GracefulTimeoutSeconds = 120)
    $worker = $script:QbdWorker
    $script:QbdWorker = $null
    if ($null -eq $worker) { return }
    try {
        if ($Graceful -and -not $worker.Process.HasExited) {
            $worker.Input.Close()
            [void]$worker.Process.WaitForExit($GracefulTimeoutSeconds * 1000)
        }
        if (-not $worker.Process.HasExited) {
            $worker.Process.Kill()
            [void]$worker.Process.WaitForExit(5000)
        }
    }
    catch { }
    finally { $worker.Process.Dispose() }
}

function Start-QbdWorker {
    param([string]$ScriptPath)
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = (Get-Process -Id $PID).Path
    $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $ScriptPath + '" worker'
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($startInfo)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $input_ = New-Object IO.StreamWriter($process.StandardInput.BaseStream, $utf8)
    $input_.AutoFlush = $true
    $input_.NewLine = "`n"
    $script:QbdWorker = @{
        Process = $process
        Input   = $input_
        Output  = New-Object IO.StreamReader($process.StandardOutput.BaseStream, $utf8)
    }
}

function Invoke-QbdWorkerCall {
    # Sends one tool call to the worker. Returns @{ Ok; Json }.
    param($Config, [string]$ScriptPath, [string]$Tool, $Arguments)
    if ($null -ne $script:QbdWorker -and $script:QbdWorker.Process.HasExited) { Stop-QbdWorker }
    if ($null -eq $script:QbdWorker) { Start-QbdWorker -ScriptPath $ScriptPath }
    $worker = $script:QbdWorker
    $id = [guid]::NewGuid().ToString('N')
    $worker.Input.WriteLine((ConvertTo-QbdJson ([ordered]@{ id = $id; tool = $Tool; arguments = $Arguments })))

    $deadline = (Get-Date).AddSeconds([int]$Config.requestTimeoutSeconds)
    while ($true) {
        $pending = $worker.Output.ReadLineAsync()
        $remaining = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
        if (-not $pending.Wait($remaining)) {
            Stop-QbdWorker
            $error_ = [ordered]@{
                code    = 'timeout'
                message = "QuickBooks did not answer within $($Config.requestTimeoutSeconds) seconds. The bridge worker was restarted; QuickBooks itself was not touched."
                hint    = 'A dialog may be open in the QuickBooks window. If this call changed data, its outcome is unknown: query QuickBooks before retrying.'
            }
            Complete-QbdInterruptedVerification $Config $Tool $Arguments $id $error_
            return @{ Ok = $false; Json = (ConvertTo-QbdJson ([ordered]@{ ok = $false; error = $error_ })) }
        }
        $line = $pending.Result
        if ($null -eq $line) {
            Stop-QbdWorker
            $error_ = [ordered]@{ code = 'worker_exited'; message = 'The bridge worker process ended before answering.'; hint = 'If this call changed data, query QuickBooks before retrying.' }
            Complete-QbdInterruptedVerification $Config $Tool $Arguments $id $error_
            return @{ Ok = $false; Json = (ConvertTo-QbdJson ([ordered]@{ ok = $false; error = $error_ })) }
        }
        $parts = $line.Split(' ', 3)
        if ($parts.Count -eq 3 -and $parts[0] -eq $id) { return @{ Ok = ($parts[1] -eq 'ok'); Json = $parts[2] } }
        # Anything else is stray output from the worker; ignore it and keep reading.
    }
}

function Complete-QbdInterruptedVerification {
    param($Config, [string]$Tool, $Arguments, [string]$AttemptId, $ErrorObject)
    if ($Tool -ne 'qbd_authorization' -or (Get-QbdProp $Arguments 'action' 'status') -ne 'verify') { return }
    try {
        [void](Set-QbdVerificationFailure $Config ([string](Get-QbdProp $Arguments 'company')) $AttemptId $ErrorObject)
    }
    catch {
        # Keep the original timeout/exit response even if metadata cannot be saved.
        $ErrorObject.hint += ' Authorization failure metadata could not be saved; inspect enrollment status before retrying.'
    }
}

function Invoke-QbdFrontEndTool {
    # Used by the CLI and servers. Tools that need QuickBooks go to the worker; the rest run here.
    param($Config, [string]$ScriptPath, [string]$Tool, $Arguments)
    if ((Get-QbdToolNames) -notcontains $Tool) {
        $error_ = [ordered]@{ code = 'unknown_tool'; message = "Unknown tool '$Tool'."; hint = 'Tools: ' + ((Get-QbdToolNames) -join ', ') }
        return @{ Ok = $false; Json = (ConvertTo-QbdJson ([ordered]@{ ok = $false; error = $error_ })) }
    }
    $authorizationStatus = $Tool -eq 'qbd_authorization' -and ([string](Get-QbdProp $Arguments 'action' 'status') -eq 'status')
    if ((Test-QbdToolNeedsQuickBooks $Tool) -and -not $authorizationStatus) {
        return (Invoke-QbdWorkerCall -Config $Config -ScriptPath $ScriptPath -Tool $Tool -Arguments $Arguments)
    }
    try {
        $json = Invoke-QbdTool -Config $Config -Name $Tool -Arguments $Arguments
        return @{ Ok = [bool](Get-QbdProp (ConvertFrom-QbdJson $json) 'ok' $false); Json = $json }
    }
    catch { return @{ Ok = $false; Json = (ConvertTo-QbdJson ([ordered]@{ ok = $false; error = (ConvertTo-QbdErrorObject $_) })) } }
}
