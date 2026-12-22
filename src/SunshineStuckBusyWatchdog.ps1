<#
.SYNOPSIS
  Restart Sunshine only when it is provably stuck in SUNSHINE_SERVER_BUSY
  after its client disconnected.

.DESCRIPTION
  Safety model:
  - BUSY alone is never enough; a connected client is expected to be BUSY.
  - The newest Sunshine client event since the host process started must be
    CLIENT DISCONNECTED, and the grace period must have elapsed.
  - Any established non-loopback TCP connection to the host Sunshine process
    blocks a restart.
  - Missing or ambiguous evidence blocks a restart.
  - Only the configured Sunshine service is restarted. An optional protected
    service/process/ports snapshot is checked before and after, but the
    protected workload is never restarted by this script.
  - Restarts are rate-limited and logged to a file and the Windows
    Application event log. An optional webhook can receive JSON alerts.

  Run from Task Scheduler as SYSTEM every minute, or manually with -DryRun.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'sunshine-watchdog.json'),
    [switch]$DryRun,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Get-DefaultConfig {
    [ordered]@{
        ServiceName          = 'SunshineService'
        ProcessPath          = 'C:\Program Files\Sunshine\Sunshine.exe'
        LogPath              = 'C:\Program Files\Sunshine\config\sunshine.log'
        ServerInfoUri        = 'http://127.0.0.1:47989/serverinfo'
        StateDirectory       = 'C:\ProgramData\SunshineWatchdog'
        GraceSeconds         = 120
        MaxRestartsPerHour   = 3
        CooldownMinutes      = 15
        RestartTimeoutSeconds = 60
        ControlPorts         = @(47984, 47989, 48010)
        ProtectedServiceName = ''
        ProtectedProcessPath = ''
        ProtectedPorts       = @()
        WebhookUri           = ''
        EventSource          = 'SunshineWatchdog'
    }
}

function Merge-Config {
    param([string]$Path)
    $config = Get-DefaultConfig
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        $loaded = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        foreach ($property in $loaded.PSObject.Properties) {
            $config[$property.Name] = $property.Value
        }
    }
    return $config
}

function ConvertFrom-SunshineLogLine {
    param([AllowEmptyString()][string]$Line)
    if ($Line -match '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)?)\].*\bCLIENT (CONNECTED|DISCONNECTED)\b') {
        return [pscustomobject]@{
            Timestamp = [datetime]::ParseExact(
                $matches[1].Substring(0, [Math]::Min(19, $matches[1].Length)),
                'yyyy-MM-dd HH:mm:ss',
                [Globalization.CultureInfo]::InvariantCulture)
            Event = $matches[2]
            Line = $Line
        }
    }
    return $null
}

function Get-LatestClientEvent {
    param(
        [Parameter(Mandatory)][string]$LogPath,
        [datetime]$NotBefore = [datetime]::MinValue
    )
    $candidates = @($LogPath) + (1..5 | ForEach-Object { "$LogPath.$_" })
    $latest = $null
    foreach ($candidate in $candidates) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        # Client events are sparse; reading the tail is enough and avoids
        # scanning a large log every minute.
        foreach ($line in (Get-Content -LiteralPath $candidate -Tail 5000 -ErrorAction SilentlyContinue)) {
            $event = ConvertFrom-SunshineLogLine $line
            if (-not $event) { continue }
            if ($event.Timestamp -lt $NotBefore) { continue }
            if (-not $latest -or $event.Timestamp -gt $latest.Timestamp) {
                $latest = $event
            }
        }
    }
    return $latest
}

function Get-ServerInfo {
    param([Parameter(Mandatory)][string]$Uri)
    $client = New-Object System.Net.WebClient
    try {
        $bytes = $client.DownloadData($Uri)
        $text = [Text.Encoding]::UTF8.GetString($bytes)
        [xml]$xml = $text
        return [pscustomobject]@{
            State = [string]$xml.root.state
            CurrentGame = [string]$xml.root.currentgame
            HostName = [string]$xml.root.hostname
        }
    } finally {
        $client.Dispose()
    }
}

function Test-StuckBusyDecision {
    param(
        [AllowEmptyString()][string]$ServerState,
        [AllowNull()]$LatestClientEvent,
        [int]$EstablishedRemoteConnections = 0,
        [datetime]$Now = (Get-Date),
        [int]$GraceSeconds = 120
    )
    if ($ServerState -ne 'SUNSHINE_SERVER_BUSY') {
        return [pscustomobject]@{ Action = 'None'; Reason = "server state is $ServerState" }
    }
    if (-not $LatestClientEvent) {
        return [pscustomobject]@{ Action = 'Ambiguous'; Reason = 'BUSY but no client event since host process start' }
    }
    if ($LatestClientEvent.Event -eq 'CONNECTED') {
        return [pscustomobject]@{ Action = 'Active'; Reason = 'BUSY with connected client' }
    }
    if ($LatestClientEvent.Event -ne 'DISCONNECTED') {
        return [pscustomobject]@{ Action = 'Ambiguous'; Reason = "unknown latest client event $($LatestClientEvent.Event)" }
    }
    if ($EstablishedRemoteConnections -gt 0) {
        return [pscustomobject]@{ Action = 'Active'; Reason = "BUSY after disconnect but $EstablishedRemoteConnections established remote TCP connection(s) remain" }
    }
    $age = ($Now - $LatestClientEvent.Timestamp).TotalSeconds
    if ($age -lt $GraceSeconds) {
        return [pscustomobject]@{ Action = 'Wait'; Reason = ("BUSY after disconnect for {0:n0}s; grace is {1}s" -f $age, $GraceSeconds) }
    }
    return [pscustomobject]@{ Action = 'Restart'; Reason = ("BUSY for {0:n0}s after CLIENT DISCONNECTED with no established remote TCP" -f $age) }
}

# Dot-sourcing loads functions for tests without running the watchdog.
if ($MyInvocation.InvocationName -eq '.') { return }

$config = Merge-Config $ConfigPath
$stateDir = [string]$config.StateDirectory
if (-not (Test-Path -LiteralPath $stateDir)) {
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
}
$logPath = Join-Path $stateDir 'watchdog.log'
$statePath = Join-Path $stateDir 'state.json'

function Write-WatchdogLog {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    if (-not $Quiet) { Write-Host $line }
    try {
        if ((Test-Path -LiteralPath $logPath) -and (Get-Item -LiteralPath $logPath).Length -gt 1MB) {
            for ($i = 3; $i -ge 1; $i--) {
                $src = if ($i -eq 1) { $logPath } else { "$logPath.$($i - 1)" }
                $dst = "$logPath.$i"
                if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination $dst -Force }
            }
        }
        Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
    } catch {
        Write-Warning "Could not write watchdog log: $_"
    }
}

function Write-WatchdogEvent {
    param([string]$Message, [int]$EventId, [string]$EntryType = 'Information')
    try {
        $source = [string]$config.EventSource
        if ($source -and -not [Diagnostics.EventLog]::SourceExists($source)) {
            New-EventLog -LogName Application -Source $source
        }
        if ($source) {
            Write-EventLog -LogName Application -Source $source -EventId $EventId `
                -EntryType $EntryType -Message $Message
        }
    } catch {
        Write-WatchdogLog "Event Log write failed: $_" 'WARN'
    }
}

function Send-WatchdogWebhook {
    param([string]$EventName, [string]$Message)
    $uri = [string]$config.WebhookUri
    if (-not $uri) { return }
    try {
        $payload = @{
            event = $EventName
            message = $Message
            computer = $env:COMPUTERNAME
            timestamp = (Get-Date).ToString('o')
        } | ConvertTo-Json -Compress
        Invoke-RestMethod -Method Post -Uri $uri -ContentType 'application/json' `
            -Body $payload -TimeoutSec 5 | Out-Null
    } catch {
        Write-WatchdogLog "Webhook alert failed: $_" 'WARN'
    }
}

function Alert {
    param([string]$EventName, [string]$Message, [int]$EventId, [string]$EntryType = 'Warning')
    Write-WatchdogLog $Message $(if ($EntryType -eq 'Error') { 'ERROR' } elseif ($EntryType -eq 'Warning') { 'WARN' } else { 'INFO' })
    Write-WatchdogEvent $Message $EventId $EntryType
    Send-WatchdogWebhook $EventName $Message
}

function Read-State {
    if (Test-Path -LiteralPath $statePath) {
        try { return Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } catch { }
    }
    return [pscustomobject]@{
        LastDecisionKey = ''
        LastAlertKey = ''
        LastAlertAt = $null
        RestartTimes = @()
    }
}

function Save-State {
    param($State)
    $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $statePath -Encoding UTF8
}

function Get-HostProcess {
    $matches = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ieq [string]$config.ProcessPath })
    if ($matches.Count -ne 1) { return $null }
    return $matches[0]
}

function Get-EstablishedRemoteConnectionCount {
    param([int]$ProcessId)
    $ports = @($config.ControlPorts | ForEach-Object { [int]$_ })
    $connections = @(Get-NetTCPConnection -OwningProcess $ProcessId -State Established -ErrorAction SilentlyContinue |
        Where-Object {
            $ports -contains $_.LocalPort -and
            $_.RemoteAddress -notin @('127.0.0.1', '::1', '0.0.0.0', '::')
        })
    return $connections.Count
}

function Get-ProtectedSnapshot {
    $snapshot = [ordered]@{}
    if ($config.ProtectedServiceName) {
        $svc = Get-CimInstance Win32_Service -Filter "Name='$($config.ProtectedServiceName)'" -ErrorAction SilentlyContinue
        $snapshot.Service = if ($svc) { "$($svc.State)/$($svc.ProcessId)" } else { 'missing' }
    }
    if ($config.ProtectedProcessPath) {
        $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ieq [string]$config.ProtectedProcessPath } |
            Sort-Object ProcessId |
            ForEach-Object { "$($_.ProcessId)@$($_.SessionId)" })
        $snapshot.Processes = $procs -join ','
    }
    if (@($config.ProtectedPorts).Count -gt 0) {
        $ports = @($config.ProtectedPorts | ForEach-Object { [int]$_ })
        $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $ports -contains $_.LocalPort } |
            Sort-Object LocalPort, OwningProcess |
            ForEach-Object { "$($_.LocalPort)/$($_.OwningProcess)" })
        $snapshot.Listeners = $listeners -join ','
    }
    return ($snapshot | ConvertTo-Json -Compress)
}

function Get-Observation {
    $service = Get-Service -Name ([string]$config.ServiceName) -ErrorAction SilentlyContinue
    if (-not $service) {
        return [pscustomobject]@{ Decision = [pscustomobject]@{ Action = 'Ambiguous'; Reason = 'Sunshine service not found' } }
    }
    if ($service.Status -ne 'Running') {
        return [pscustomobject]@{ Decision = [pscustomobject]@{ Action = 'Ambiguous'; Reason = "Sunshine service is $($service.Status); not restarting a service that may have been stopped deliberately" } }
    }
    $hostProcess = Get-HostProcess
    if (-not $hostProcess) {
        return [pscustomobject]@{ Decision = [pscustomobject]@{ Action = 'Ambiguous'; Reason = 'expected exactly one host Sunshine process at configured ProcessPath' } }
    }
    $processStart = [datetime]$hostProcess.CreationDate
    try {
        $serverInfo = Get-ServerInfo ([string]$config.ServerInfoUri)
    } catch {
        return [pscustomobject]@{ Decision = [pscustomobject]@{ Action = 'Ambiguous'; Reason = "serverinfo unavailable: $($_.Exception.Message)" } }
    }
    $latest = Get-LatestClientEvent -LogPath ([string]$config.LogPath) -NotBefore $processStart.AddSeconds(-2)
    $remoteCount = Get-EstablishedRemoteConnectionCount ([int]$hostProcess.ProcessId)
    $decision = Test-StuckBusyDecision -ServerState $serverInfo.State `
        -LatestClientEvent $latest -EstablishedRemoteConnections $remoteCount `
        -GraceSeconds ([int]$config.GraceSeconds)
    return [pscustomobject]@{
        Decision = $decision
        ServerInfo = $serverInfo
        LatestClientEvent = $latest
        HostProcess = $hostProcess
        RemoteConnections = $remoteCount
    }
}

$mutex = New-Object System.Threading.Mutex($false, 'Global\SunshineStuckBusyWatchdog')
if (-not $mutex.WaitOne(0)) {
    Write-WatchdogLog 'Another watchdog instance is running; exiting.'
    exit 0
}

try {
    $state = Read-State
    $observation = Get-Observation
    $decision = $observation.Decision
    $decisionKey = "$($decision.Action)|$($decision.Reason)"

    if ($decision.Action -in @('None', 'Active')) {
        if ($state.LastDecisionKey -and $state.LastDecisionKey -notlike "$($decision.Action)|*") {
            Write-WatchdogLog "Recovered/healthy: $($decision.Reason)"
        } elseif (-not $Quiet) {
            Write-Host ("{0:yyyy-MM-dd HH:mm:ss} [INFO] {1}" -f (Get-Date), $decision.Reason)
        }
        $state.LastDecisionKey = $decisionKey
        Save-State $state
        exit 0
    }

    if ($decision.Action -eq 'Wait') {
        if ($state.LastDecisionKey -ne $decisionKey) {
            Write-WatchdogLog $decision.Reason
        }
        $state.LastDecisionKey = $decisionKey
        Save-State $state
        exit 0
    }

    if ($decision.Action -eq 'Ambiguous') {
        $alertKey = "ambiguous|$($decision.Reason)"
        $lastAlert = if ($state.LastAlertAt) { [datetime]$state.LastAlertAt } else { [datetime]::MinValue }
        if ($state.LastAlertKey -ne $alertKey -or (Get-Date) - $lastAlert -gt [timespan]::FromHours(1)) {
            Alert 'sunshine_watchdog_ambiguous' "Sunshine watchdog cannot prove a stuck BUSY state; no restart. $($decision.Reason)" 1005 'Warning'
            $state.LastAlertKey = $alertKey
            $state.LastAlertAt = (Get-Date).ToString('o')
        }
        $state.LastDecisionKey = $decisionKey
        Save-State $state
        exit 2
    }

    if ($decision.Action -ne 'Restart') {
        Alert 'sunshine_watchdog_unknown' "Unknown watchdog decision: $decisionKey" 1005 'Error'
        exit 2
    }

    $now = Get-Date
    $restartTimes = @($state.RestartTimes | Where-Object { $_ -and ([datetime]$_) -gt $now.AddHours(-1) })
    $state.RestartTimes = $restartTimes
    if ($restartTimes.Count -ge [int]$config.MaxRestartsPerHour) {
        $alertKey = 'rate-limit'
        $lastAlert = if ($state.LastAlertAt) { [datetime]$state.LastAlertAt } else { [datetime]::MinValue }
        if ($state.LastAlertKey -ne $alertKey -or $now - $lastAlert -gt [timespan]::FromHours(1)) {
            Alert 'sunshine_watchdog_rate_limited' "Sunshine appears stuck BUSY but restart rate limit reached ($($restartTimes.Count)/hour); no restart." 1004 'Error'
            $state.LastAlertKey = $alertKey
            $state.LastAlertAt = $now.ToString('o')
        }
        Save-State $state
        exit 2
    }
    if ($restartTimes.Count -gt 0) {
        $lastRestart = [datetime]($restartTimes | Sort-Object | Select-Object -Last 1)
        if ($now - $lastRestart -lt [timespan]::FromMinutes([int]$config.CooldownMinutes)) {
            Write-WatchdogLog "Stuck BUSY detected but cooldown is active until $($lastRestart.AddMinutes([int]$config.CooldownMinutes)); no restart." 'WARN'
            Save-State $state
            exit 2
        }
    }

    # Final recheck immediately before acting. This closes the race where a
    # client reconnects between the first observation and the restart.
    $recheck = Get-Observation
    if ($recheck.Decision.Action -ne 'Restart') {
        Write-WatchdogLog "Restart cancelled on recheck: $($recheck.Decision.Reason)"
        $state.LastDecisionKey = "$($recheck.Decision.Action)|$($recheck.Decision.Reason)"
        Save-State $state
        exit 0
    }

    $protectedBefore = Get-ProtectedSnapshot
    $message = "Sunshine stuck BUSY detected. $($recheck.Decision.Reason). Restarting only $($config.ServiceName)."
    if ($DryRun) {
        Write-WatchdogLog "DRY RUN: $message Protected snapshot: $protectedBefore"
        exit 0
    }

    Alert 'sunshine_watchdog_restarting' $message 1001 'Warning'
    $state.RestartTimes = @($restartTimes) + $now.ToString('o')
    Save-State $state

    Restart-Service -Name ([string]$config.ServiceName) -Force -ErrorAction Stop

    $deadline = (Get-Date).AddSeconds([int]$config.RestartTimeoutSeconds)
    $recovered = $false
    $lastReason = ''
    do {
        Start-Sleep -Seconds 2
        try {
            $after = Get-Observation
            $lastReason = $after.Decision.Reason
            if ($after.Decision.Action -in @('None', 'Active')) {
                $recovered = $true
                break
            }
        } catch {
            $lastReason = $_.Exception.Message
        }
    } while ((Get-Date) -lt $deadline)

    $protectedAfter = Get-ProtectedSnapshot
    if ($protectedBefore -ne $protectedAfter) {
        Alert 'sunshine_watchdog_protected_changed' "Protected workload snapshot changed during Sunshine restart. Before: $protectedBefore After: $protectedAfter" 1006 'Error'
    } else {
        Write-WatchdogLog "Protected workload snapshot unchanged: $protectedAfter"
    }

    if ($recovered) {
        Alert 'sunshine_watchdog_recovered' "Sunshine service restarted and recovered: $lastReason" 1003 'Information'
        $state.LastDecisionKey = "Recovered|$lastReason"
        Save-State $state
        exit 0
    }

    Alert 'sunshine_watchdog_restart_failed' "Sunshine service was restarted but did not recover within $($config.RestartTimeoutSeconds)s. Last observation: $lastReason" 1004 'Error'
    exit 3
} catch {
    try { Alert 'sunshine_watchdog_error' "Sunshine watchdog error; no further action. $_" 1004 'Error' } catch { }
    exit 3
} finally {
    try { $mutex.ReleaseMutex() } catch { }
    $mutex.Dispose()
}
