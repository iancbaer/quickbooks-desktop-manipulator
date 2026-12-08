# Configuration: one JSON file listing the company files the bridge may touch.
# Agents address companies by key only; they can never pass a file path.

function Get-QbdHome {
    if ($env:QBD_BRIDGE_HOME) { return $env:QBD_BRIDGE_HOME }
    return (Join-Path $env:LOCALAPPDATA 'QbdBridge')
}

function Get-QbdConfigPath {
    return (Join-Path (Get-QbdHome) 'config.json')
}

function Test-QbdMappedNetworkDrive {
    param([string]$Path)
    if ($Path -notmatch '^[A-Za-z]:') { return $false }
    try {
        $drive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($Path))
        return ($drive.DriveType -eq [IO.DriveType]::Network)
    }
    catch { return $false }
}

function ConvertTo-QbdConfig {
    # Validates raw config (parsed JSON) and applies defaults. Returns a hashtable.
    param($Raw, [string]$SourcePath = '')

    $config = [ordered]@{
        applicationName           = [string](Get-QbdProp $Raw 'applicationName' 'QBD Agent Bridge')
        appId                     = [string](Get-QbdProp $Raw 'appId' '')
        interopPath               = Get-QbdProp $Raw 'interopPath' $null
        sessionIdleSeconds        = [int](Get-QbdProp $Raw 'sessionIdleSeconds' 0)
        requestTimeoutSeconds     = [int](Get-QbdProp $Raw 'requestTimeoutSeconds' 900)
        shutdownTimeoutSeconds    = [int](Get-QbdProp $Raw 'shutdownTimeoutSeconds' 90)
        lockWaitSeconds           = [int](Get-QbdProp $Raw 'lockWaitSeconds' 30)
        defaultQbxmlVersion       = [string](Get-QbdProp $Raw 'defaultQbxmlVersion' '13.0')
        refuseIfQuickBooksRunning = [bool](Get-QbdProp $Raw 'refuseIfQuickBooksRunning' $false)
        maxRequestsPerCall        = [int](Get-QbdProp $Raw 'maxRequestsPerCall' 50)
        maxInlineChars            = [int](Get-QbdProp $Raw 'maxInlineChars' 400000)
        auditPayloads             = [string](Get-QbdProp $Raw 'auditPayloads' 'writes')
        httpPort                  = [int](Get-QbdProp (Get-QbdProp $Raw 'http') 'port' 8765)
        companies                 = [ordered]@{}
        home                      = Get-QbdHome
        configPath                = $SourcePath
    }

    if ([string]::IsNullOrWhiteSpace($config.applicationName)) { throw (New-QbdError 'invalid_config' 'applicationName must not be empty.') }
    if ($config.auditPayloads -notin @('none', 'writes', 'all')) { throw (New-QbdError 'invalid_config' 'auditPayloads must be none, writes or all.') }
    if ($config.defaultQbxmlVersion -notmatch '^\d+\.\d+$') { throw (New-QbdError 'invalid_config' 'defaultQbxmlVersion must look like 13.0.') }

    $companies = Get-QbdProp $Raw 'companies'
    if ($null -ne $companies) {
        foreach ($entry in (Get-QbdMapEntries $companies)) {
            $key = $entry.Key
            $item = $entry.Value
            if ($key -cnotmatch '^[a-z0-9][a-z0-9_-]{0,63}$') {
                throw (New-QbdError 'invalid_config' "Company key '$key' must be lowercase letters, digits, hyphen or underscore.")
            }
            $path = [string](Get-QbdProp $item 'path' '')
            if (-not $path -or -not [IO.Path]::IsPathRooted($path) -or ($path -notmatch '^([A-Za-z]:\\|\\\\)')) {
                throw (New-QbdError 'invalid_config' "Company '$key': path must be an absolute path to the company file.")
            }
            if ($path -notmatch '\.qbw$') { throw (New-QbdError 'invalid_config' "Company '$key': path must point to a .qbw company file.") }
            if (Test-QbdMappedNetworkDrive $path) {
                throw (New-QbdError 'invalid_config' "Company '$key': use the server UNC path, not a mapped drive letter. QuickBooks ties unattended login to the exact path used at approval.")
            }
            $access = [string](Get-QbdProp $item 'access' 'read')
            if ($access -notin @('read', 'readwrite')) { throw (New-QbdError 'invalid_config' "Company '$key': access must be read or readwrite.") }
            $fileMode = [string](Get-QbdProp $item 'fileMode' 'SingleUser')
            if ($fileMode -notin @('SingleUser', 'MultiUser')) { throw (New-QbdError 'invalid_config' "Company '$key': fileMode must be SingleUser or MultiUser.") }
            $personalData = [string](Get-QbdProp $item 'personalData' 'NotNeeded')
            if ($personalData -notin @('NotNeeded', 'Optional', 'Required')) { throw (New-QbdError 'invalid_config' "Company '$key': personalData must be NotNeeded, Optional or Required.") }

            $allow = Get-QbdProp $item 'allowRequests'
            $config.companies[$key] = [ordered]@{
                key           = $key
                path          = $path
                access        = $access
                fileMode      = $fileMode
                allowDelete   = [bool](Get-QbdProp $item 'allowDelete' $false)
                personalData  = $personalData
                denyRequests  = @(Get-QbdProp $item 'denyRequests' @() | ForEach-Object { [string]$_ })
                allowRequests = if ($null -eq $allow) { $null } else { @($allow | ForEach-Object { [string]$_ }) }
            }
        }
    }
    return $config
}

function Get-QbdConfig {
    param([string]$Path = (Get-QbdConfigPath))
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw (New-QbdError 'config_missing' "No config file at $Path." 'Run "qbd init", then edit the file to list your company files.')
    }
    $raw = ConvertFrom-QbdJson ([IO.File]::ReadAllText($Path))
    return (ConvertTo-QbdConfig -Raw $raw -SourcePath $Path)
}

function Get-QbdCompany {
    param($Config, [string]$Key)
    if (-not $Key) { throw (New-QbdError 'company_required' 'A company key is required.' 'Call qbd_list_companies to see the configured keys.') }
    if (-not $Config.companies.Contains($Key)) {
        throw (New-QbdError 'unknown_company' "No company with key '$Key' is configured." 'Call qbd_list_companies to see the configured keys.')
    }
    return $Config.companies[$Key]
}

function Initialize-QbdHome {
    # Creates the data folder and a starter config. Never overwrites an existing config.
    $home_ = Get-QbdHome
    [void][IO.Directory]::CreateDirectory($home_)
    $path = Get-QbdConfigPath
    $created = $false
    if (-not (Test-Path -LiteralPath $path)) {
        Copy-Item -LiteralPath (Join-Path (Split-Path $script:QbdModuleRoot -Parent) 'config\config.example.json') -Destination $path
        $created = $true
    }
    return [ordered]@{ home = $home_; configPath = $path; created = $created }
}
