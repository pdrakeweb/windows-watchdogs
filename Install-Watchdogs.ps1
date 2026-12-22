<#
.SYNOPSIS
  Install the Sunshine stuck-BUSY watchdog and, optionally, the MultiSeat
  seat watchdog as SYSTEM scheduled tasks.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Install-Watchdogs.ps1 -Sunshine

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Install-Watchdogs.ps1 -Sunshine -MultiSeat -RunDryRun
#>
[CmdletBinding()]
param(
    [switch]$Sunshine,
    [switch]$MultiSeat,
    [string]$SunshineConfigPath = '',
    [switch]$RunDryRun
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this installer from an elevated PowerShell session.'
    }
}

function Install-MinuteTask {
    param(
        [string]$TaskName,
        [string]$ScriptPath,
        [string]$Description,
        [string]$ExtraArguments = ''
    )
    $arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`" $ExtraArguments".Trim()
    $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes 1) `
        -RepetitionDuration (New-TimeSpan -Days 3650)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 5) `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
        -StartWhenAvailable
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing) {
        # Preserve existing triggers/principal/settings (for example an
        # event trigger added for a seat watchdog); update only the action.
        Set-ScheduledTask -TaskName $TaskName -Action $action | Out-Null
    } else {
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Description $Description -Force | Out-Null
    }
}

Assert-Administrator
if (-not $Sunshine -and -not $MultiSeat) {
    throw 'Choose at least one watchdog: -Sunshine and/or -MultiSeat.'
}

$step = 0
$total = @($Sunshine, $MultiSeat | Where-Object { $_ }).Count

if ($Sunshine) {
    $step++
    Write-Host "[$step/$total] Installing Sunshine stuck-BUSY watchdog..."
    $installDir = 'C:\ProgramData\SunshineWatchdog'
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'src\SunshineStuckBusyWatchdog.ps1') `
        -Destination (Join-Path $installDir 'SunshineStuckBusyWatchdog.ps1') -Force

    $destinationConfig = Join-Path $installDir 'sunshine-watchdog.json'
    if ($SunshineConfigPath) {
        Copy-Item -LiteralPath $SunshineConfigPath -Destination $destinationConfig -Force
    } elseif (-not (Test-Path -LiteralPath $destinationConfig)) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'config\sunshine-watchdog.example.json') `
            -Destination $destinationConfig
    }

    # Config may contain a webhook secret; restrict it to SYSTEM/admins.
    & icacls.exe $destinationConfig /inheritance:r /grant:r 'SYSTEM:(F)' 'Administrators:(F)' | Out-Null

    Install-MinuteTask -TaskName 'Sunshine stuck BUSY watchdog' `
        -ScriptPath (Join-Path $installDir 'SunshineStuckBusyWatchdog.ps1') `
        -Description 'Restarts SunshineService only when BUSY persists after CLIENT DISCONNECTED with no established remote TCP. Rate-limited; protected workload is never restarted.' `
        -ExtraArguments "-ConfigPath `"$destinationConfig`" -Quiet"
    Write-Host "  Installed: $installDir"
    Write-Host "  Config:    $destinationConfig"
    Write-Host '  Task:      Sunshine stuck BUSY watchdog (SYSTEM, every minute)'

    if ($RunDryRun) {
        Write-Host '  Running dry-run check (no restart possible)...'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass `
            -File (Join-Path $installDir 'SunshineStuckBusyWatchdog.ps1') `
            -ConfigPath $destinationConfig -DryRun
        Write-Host "  Dry-run exit code: $LASTEXITCODE"
    }
}

if ($MultiSeat) {
    $step++
    Write-Host "[$step/$total] Installing MultiSeat seat watchdog..."
    $installDir = 'C:\ProgramData\SeatWatchdog'
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
    $destination = Join-Path $installDir 'seat-watchdog.ps1'
    if (Test-Path -LiteralPath $destination) {
        $backup = "$destination.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
        Copy-Item -LiteralPath $destination -Destination $backup
        Write-Host "  Backed up previous script: $backup"
    }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'src\MultiSeatSeatWatchdog.ps1') `
        -Destination $destination -Force
    Install-MinuteTask -TaskName 'MultiSeat seat watchdog' `
        -ScriptPath $destination `
        -Description 'Restarts MultiSeatService if an auto-start seat is left without a session or streamer for 60 s. Max 3 restarts per hour.'
    Write-Host "  Installed: $destination"
    Write-Host '  Task:      MultiSeat seat watchdog (SYSTEM, every minute)'

    if ($RunDryRun) {
        Write-Host '  Running dry-run check (no restart possible)...'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $destination -DryRun
        Write-Host "  Dry-run exit code: $LASTEXITCODE"
    }
}

Write-Host 'Done.'
