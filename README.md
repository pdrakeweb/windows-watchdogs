# Windows Watchdogs

Source: https://github.com/pdrakeweb/windows-watchdogs

Small, conservative PowerShell watchdogs for Windows streaming hosts.

## Sunshine stuck-BUSY watchdog

Sunshine can remain in `SUNSHINE_SERVER_BUSY` after a Moonlight client
disconnects. BUSY alone is not a fault: a connected client is supposed to
make the server BUSY. This watchdog therefore restarts Sunshine only when
all of the following are true:

1. `serverinfo` reports `SUNSHINE_SERVER_BUSY`.
2. The newest `CLIENT CONNECTED` / `CLIENT DISCONNECTED` log event since the
   host Sunshine process started is `CLIENT DISCONNECTED`.
3. The disconnect is older than the grace period (default 120 seconds).
4. The host Sunshine process has no established non-loopback TCP connection
   on its control ports.
5. A final recheck immediately before the restart still proves the same
   state.
6. Restart rate limits and cooldown allow another restart.

Missing logs, an unavailable `serverinfo` endpoint, an unexpected process
count, or any other ambiguous evidence blocks the restart and writes an
alert instead.

Only the configured Sunshine service is restarted. An optional protected
service, process, and listening-port snapshot can be configured for a second
streaming seat or another workload that must not be disturbed. The watchdog
records that snapshot before and after the Sunshine restart and alerts if it
changed; it never restarts the protected workload.

### Logging and alerts

- File log: `C:\ProgramData\SunshineWatchdog\watchdog.log`
- Windows Application event log source: `SunshineWatchdog`
  - `1001` restarting
  - `1003` recovered
  - `1004` restart failed or rate-limited
  - `1005` ambiguous evidence, no restart
  - `1006` protected workload snapshot changed
- Optional JSON webhook: set `WebhookUri` in the installed config. Leave it
  blank to disable. Webhook URLs can contain secrets; keep the installed
  config restricted to administrators/SYSTEM and never commit it.

### Configuration

The example config is
[`config/sunshine-watchdog.example.json`](config/sunshine-watchdog.example.json).
Important settings:

| Setting | Default | Purpose |
|---|---:|---|
| `GraceSeconds` | `120` | Minimum BUSY-after-disconnect age before restart |
| `MaxRestartsPerHour` | `3` | Restart rate limit |
| `CooldownMinutes` | `15` | Minimum spacing between restarts |
| `ControlPorts` | `47984, 47989, 48010` | TCP ports checked for established remote clients |
| `ProtectedServiceName` | blank | Optional service to snapshot, never restart |
| `ProtectedProcessPath` | blank | Optional process path to snapshot |
| `ProtectedPorts` | `[]` | Optional listening ports to snapshot |
| `WebhookUri` | blank | Optional alert webhook |

If Sunshine uses a non-default base port or install path, update
`ServerInfoUri`, `ControlPorts`, `ProcessPath`, and `LogPath` together.

## MultiSeat seat watchdog

Restarts `MultiSeatService` only when an auto-start seat account has no
Active Windows session, or no Sunshine/Apollo streamer is listening in that
session, continuously for the grace period (default 60 seconds). Restarts
are limited to three per hour. It never restarts the host Sunshine service.

## Install

Run from an elevated PowerShell session:

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-Watchdogs.ps1 -Sunshine -RunDryRun
```

Install both watchdogs:

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-Watchdogs.ps1 -Sunshine -MultiSeat -RunDryRun
```

Install Sunshine with a prepared config:

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-Watchdogs.ps1 `
  -Sunshine -SunshineConfigPath .\my-sunshine-watchdog.json -RunDryRun
```

The installer:

- copies scripts to `C:\ProgramData\SunshineWatchdog` and/or
  `C:\ProgramData\SeatWatchdog`;
- backs up a previous seat-watchdog script before replacing it;
- creates SYSTEM scheduled tasks that run every minute;
- optionally runs a dry-run check that cannot restart anything.

## Test

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Test-Watchdogs.ps1
```

The tests parse every script and exercise the stuck-BUSY decision logic,
including the connected-client, grace-period, established-TCP, and
ambiguous-evidence cases.

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\Uninstall-Watchdogs.ps1 -Sunshine -MultiSeat
```

Add `-RemoveFiles` to remove the installed script, config, state, and logs.

## Rebuild / maintain

This repository is the source of truth. Edit the scripts here, run the
tests, commit, then rerun `Install-Watchdogs.ps1` on the target host.
Installed copies under `C:\ProgramData` are deployment artifacts, not the
place to make lasting changes.

## License

MIT. See [LICENSE](LICENSE).
