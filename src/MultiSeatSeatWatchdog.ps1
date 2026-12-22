<#
.SYNOPSIS
  Restart MultiSeatService when an auto-start seat is stranded.

.DESCRIPTION
  A seat is stranded when its configured account has no Active Windows
  session, or when no Sunshine/Apollo streamer is listening in that session.
  The condition must persist for the grace period. Restarts are rate-limited.

  This script never restarts the host Sunshine service. Run as SYSTEM from
  Task Scheduler, or manually with -DryRun.
#>
[CmdletBinding()]
param(
    [string]$PresetsPath = 'C:\ProgramData\MultiSeat\seat-presets.json',
    [string]$StateDirectory = 'C:\ProgramData\SeatWatchdog',
    [string]$ServiceName = 'MultiSeatService',
    [int]$GraceSeconds = 60,
    [int]$MaxRestartsPerHour = 3,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

function Get-StrandedSeats {
    param([string[]]$Accounts)
    $sessions = @{}
    foreach ($line in (quser 2>$null | Select-Object -Skip 1)) {
        if ($line -match '^\s*>?(\S+)\s+(\S+)?\s+(\d+)\s+(Active|Disc)') {
            $sessions[$matches[1].ToLowerInvariant()] = @{
                Id = [int]$matches[3]
                State = $matches[4]
            }
        }
    }
    $listeningSessions = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        ForEach-Object {
            $process = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
            if ($process -and $process.ProcessName -eq 'sunshine') { $process.SessionId }
        } | Sort-Object -Unique)

    $stranded = @()
    foreach ($account in $Accounts) {
        $session = $sessions[$account.ToLowerInvariant()]
        if (-not $session -or $session.State -ne 'Active' -or $listeningSessions -notcontains $session.Id) {
            $stranded += $account
        }
    }
    return $stranded
}

if ($MyInvocation.InvocationName -eq '.') { return }

if (-not (Test-Path -LiteralPath $StateDirectory)) {
    New-Item -ItemType Directory -Path $StateDirectory -Force | Out-Null
}
$logPath = Join-Path $StateDirectory 'watchdog.log'
$statePath = Join-Path $StateDirectory 'restarts.txt'
function Write-WatchdogLog {
    param([string]$Message)
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Host $line
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

$mutex = New-Object System.Threading.Mutex($false, 'Global\MultiSeatSeatWatchdog')
if (-not $mutex.WaitOne(0)) { exit 0 }
try {
    $presets = Get-Content -LiteralPath $PresetsPath -Raw -ErrorAction Stop | ConvertFrom-Json
    $accounts = @($presets | Where-Object AutoStart | ForEach-Object AccountName)
    if ($accounts.Count -eq 0) { exit 0 }
    if ((Get-Service $ServiceName -ErrorAction SilentlyContinue).Status -ne 'Running') {
        Write-WatchdogLog "$ServiceName is not running; leaving recovery to service recovery settings."
        exit 0
    }

    $stranded = @(Get-StrandedSeats $accounts)
    if ($stranded.Count -eq 0) { exit 0 }
    Write-WatchdogLog "Possibly stranded seat(s): $($stranded -join ', '); waiting $GraceSeconds s for built-in recovery."
    if (-not $DryRun) { Start-Sleep -Seconds $GraceSeconds }

    $stranded = @(Get-StrandedSeats $accounts)
    if ($stranded.Count -eq 0) {
        Write-WatchdogLog 'Seat(s) recovered without a restart.'
        exit 0
    }

    $recent = @()
    if (Test-Path -LiteralPath $statePath) {
        $recent = @(Get-Content -LiteralPath $statePath |
            Where-Object { $_ -and ([datetime]$_) -gt (Get-Date).AddHours(-1) })
    }
    if ($recent.Count -ge $MaxRestartsPerHour) {
        Write-WatchdogLog "Still stranded ($($stranded -join ', ')) but $MaxRestartsPerHour restarts already occurred in the last hour; no restart."
        exit 2
    }
    if ($DryRun) {
        Write-WatchdogLog "DRY RUN: would restart $ServiceName for stranded seat(s): $($stranded -join ', ')"
        exit 0
    }

    Write-WatchdogLog "Still stranded after $GraceSeconds s: $($stranded -join ', '); restarting $ServiceName."
    Restart-Service $ServiceName -Force -ErrorAction Stop
    (@($recent) + (Get-Date).ToString('o')) | Set-Content -LiteralPath $statePath -Encoding UTF8
    Write-WatchdogLog "$ServiceName status: $((Get-Service $ServiceName).Status)"
} catch {
    Write-WatchdogLog "Error: $_"
    exit 3
} finally {
    try { $mutex.ReleaseMutex() } catch { }
    $mutex.Dispose()
}
