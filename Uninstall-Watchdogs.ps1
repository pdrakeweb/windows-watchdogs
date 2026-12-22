<#
.SYNOPSIS
  Remove watchdog scheduled tasks. Files are kept unless -RemoveFiles is used.
#>
[CmdletBinding()]
param(
    [switch]$Sunshine,
    [switch]$MultiSeat,
    [switch]$RemoveFiles
)
$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this uninstaller from an elevated PowerShell session.'
}
if (-not $Sunshine -and -not $MultiSeat) { throw 'Choose -Sunshine and/or -MultiSeat.' }

if ($Sunshine) {
    Write-Host '[1/2] Removing Sunshine watchdog task...'
    Unregister-ScheduledTask -TaskName 'Sunshine stuck BUSY watchdog' -Confirm:$false -ErrorAction SilentlyContinue
    if ($RemoveFiles) {
        Remove-Item -LiteralPath 'C:\ProgramData\SunshineWatchdog' -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if ($MultiSeat) {
    Write-Host '[2/2] Removing MultiSeat watchdog task...'
    Unregister-ScheduledTask -TaskName 'MultiSeat seat watchdog' -Confirm:$false -ErrorAction SilentlyContinue
    if ($RemoveFiles) {
        Remove-Item -LiteralPath 'C:\ProgramData\SeatWatchdog' -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Write-Host 'Done.'
