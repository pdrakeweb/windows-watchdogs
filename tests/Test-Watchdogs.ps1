<#
.SYNOPSIS
  Parser and decision-logic tests. Safe to run without Sunshine installed.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

foreach ($file in Get-ChildItem $root -Recurse -Filter *.ps1) {
    $tokens = $null
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) {
        throw "Parse failed for $($file.FullName): $($errors[0].Message)"
    }
    Write-Host "parse ok: $($file.Name)"
}

. (Join-Path $root 'src\SunshineStuckBusyWatchdog.ps1')

$now = [datetime]'2026-01-01T12:10:00'
$connected = [pscustomobject]@{ Event = 'CONNECTED'; Timestamp = $now.AddMinutes(-30) }
$disconnected = [pscustomobject]@{ Event = 'DISCONNECTED'; Timestamp = $now.AddMinutes(-5) }
$recentDisconnect = [pscustomobject]@{ Event = 'DISCONNECTED'; Timestamp = $now.AddSeconds(-30) }

$cases = @(
    @{ Name = 'FREE never restarts'; Actual = (Test-StuckBusyDecision -ServerState 'SUNSHINE_SERVER_FREE' -LatestClientEvent $disconnected -Now $now).Action; Expected = 'None' },
    @{ Name = 'BUSY connected is active'; Actual = (Test-StuckBusyDecision -ServerState 'SUNSHINE_SERVER_BUSY' -LatestClientEvent $connected -Now $now).Action; Expected = 'Active' },
    @{ Name = 'BUSY disconnected past grace restarts'; Actual = (Test-StuckBusyDecision -ServerState 'SUNSHINE_SERVER_BUSY' -LatestClientEvent $disconnected -Now $now).Action; Expected = 'Restart' },
    @{ Name = 'BUSY recent disconnect waits'; Actual = (Test-StuckBusyDecision -ServerState 'SUNSHINE_SERVER_BUSY' -LatestClientEvent $recentDisconnect -Now $now).Action; Expected = 'Wait' },
    @{ Name = 'BUSY disconnected with TCP is active'; Actual = (Test-StuckBusyDecision -ServerState 'SUNSHINE_SERVER_BUSY' -LatestClientEvent $disconnected -EstablishedRemoteConnections 1 -Now $now).Action; Expected = 'Active' },
    @{ Name = 'BUSY without log evidence is ambiguous'; Actual = (Test-StuckBusyDecision -ServerState 'SUNSHINE_SERVER_BUSY' -LatestClientEvent $null -Now $now).Action; Expected = 'Ambiguous' }
)

foreach ($case in $cases) {
    if ($case.Actual -ne $case.Expected) {
        throw "FAILED: $($case.Name): expected $($case.Expected), got $($case.Actual)"
    }
    Write-Host "decision ok: $($case.Name)"
}

$parsed = ConvertFrom-SunshineLogLine '[2026-01-01 12:00:00.123]: Info: CLIENT DISCONNECTED'
if (-not $parsed -or $parsed.Event -ne 'DISCONNECTED') { throw 'Log parser failed.' }
Write-Host 'log parser ok'
Write-Host 'All tests passed.'
