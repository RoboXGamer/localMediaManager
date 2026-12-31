# Shared GUI and CLI automation

The current source builds three native executables into the same portable package:

- `bin/launcher.exe` opens the existing GUI through Electrobun's launcher.
- `bin/lmm.exe` is a console client with stdout, stderr and exit codes.
- `bin/lmm-engine.exe` owns all background work. Clients start it automatically.

Keep the whole extracted package together. Add its `bin` directory to your own PATH if you want to invoke `lmm` by name. The older published v0.0.1 ZIP does not contain this implementation.

## Commands

```powershell
lmm --help
lmm resolve 'https://www.youtube.com/watch?v=VIDEO_ID' --json
lmm add 'https://www.youtube.com/watch?v=VIDEO_ID'
lmm add 'https://www.youtube.com/watch?v=VIDEO_ID' --height 1080 --wait
lmm add 'https://www.youtube.com/watch?v=VIDEO_ID' --format mp3 --wait --json
lmm sync 'https://www.youtube.com/playlist?list=PLAYLIST_ID' --wait
lmm queue list --json
lmm queue pause
lmm queue resume
lmm queue drain --wait
lmm job cancel 42
lmm job retry 42 --wait
lmm library list --json
```

`add` resolves a link and submits all its items; use the GUI for per-item selection and advanced output profiles. `sync` requires a supported playlist/album, reuses existing media and finalizes an M3U8. The available CLI formats are `video`, `mp3`, `m4a` and `flac`. `--height` limits video source selection. `--browser chrome|edge|firefox` explicitly enables a browser session for resolution/downloads that need it; cookies are otherwise disabled.

Without `--wait`, a successful add/sync means the queue and submission receipt were committed to SQLite. It does not mean the download succeeded. JSON replies include `job_ids`, `added`, `queue_state`, `engine_pid` and `failure`; submission replays return the original acceptance result and IDs. `added` is the original request's count, not a count of new jobs created by replaying it.

`add --wait`, `sync --wait` and `job retry --wait` observe only their submitted/selected jobs. Unrelated historical failures do not change their outcome. `queue drain --wait` observes current unfinished work, plus pending jobs seen while waiting; it does not retry failed history entries. Other clients can keep submitting work while it waits. `queue drain` without `--wait` prints the current state; the engine already drains runnable work automatically.

| Exit | Meaning |
| --- | --- |
| 0 | Request accepted, or selected downloads completed when waiting |
| 1 | Engine/provider/request error, or an observed job failed/was cancelled |
| 2 | Invalid CLI usage |
| 3 | Queue is paused with selected unfinished work |

Pausing is intentional state. Adding jobs and draining never silently resume it. Use `queue resume` explicitly. Ctrl+C during `--wait` disconnects that client; use `job cancel` to cancel a download. With `--json`, results and errors are JSON on stdout; human-readable errors go to stderr otherwise.

## Scripts and scheduled jobs

For scripts, use `--wait --json`, check the exit code, and run under the same Windows account as the GUI. A scheduler running as SYSTEM or another account has different storage, tools and cookie access. No interactive desktop or WebView2 initialization is required by the headless engine; provider authentication still depends on the selected tool/browser.

```powershell
$result = lmm add $url --request-id $submissionId --wait --json | ConvertFrom-Json
$code = $LASTEXITCODE
if ($code -ne 0) { throw "Download request failed with exit code $code" }
$result.job_ids
```

Choose one `--request-id` per intended add/sync operation and reuse that exact ID and arguments when retrying an uncertain submission. Receipts persist across engine restarts and completed jobs; a replay returns the same job IDs. Reusing an ID with different arguments fails. Each intentional later playlist refresh needs a new ID. Without an explicit ID, the client generates a random ID and keeps it unchanged across its transport reconnects.

Batch jobs can invoke `add` repeatedly and finish with `queue drain --wait`, or wait on each submission. A watch-folder script can call the same commands. There is no built-in dropped-link watcher or recurring playlist schedule; the existing folder watcher refreshes the GUI's library.

## Ownership, paths and lifecycle

Both clients use the bundled SDK's identifier/channel/install-root path rules. The ordinary stable data directory is `%LOCALAPPDATA%\app.localmediamanager.desktop\stable`; launcher overrides are honored. Tools retain the existing discovery locations, including `%LOCALAPPDATA%\LocalMediaManager\tools`. Downloads retain the GUI's existing `Downloads\Local Media Manager` location.

`--data-dir DIR` selects another queue. `--downloads-dir DIR` specifies the parent of the `Local Media Manager` media folder. Use these for isolated jobs/tests; they do not change the GUI's default location. Clients addressing an existing engine must agree on its downloads directory. Do not directly edit a live queue database or run an older GUI against it.

The engine keeps the exclusive `queue.lock`. Concurrent cold starts may briefly launch contenders; only the lock winner starts serving. GUI/CLI clients never write the database. The local pipe has an explicit current-user ACL and rejects remote connections. Frames and read/write waits are bounded; incompatible protocol versions fail clearly. GUI snapshots currently refresh every 900 ms.

The engine runs independently of the initiating terminal/window and inherits no caller handles. It drains runnable jobs, preserves a paused queue, and exits after an idle grace period (normally about 60 seconds without requests/runnable work). GUI polling and CLI waiting keep it active. Disconnecting all clients does not stop downloads.

Jobs and add/sync receipts share a single SQLite snapshot commit with WAL and `synchronous=FULL`. Lost replies can be retried without creating the same submission again. Non-idempotent commands such as toggle/reorder/retry are not automatically replayed after an uncertain connection loss; inspect the queue before repeating them. CLI pause/resume are explicit state-setting commands.

On engine restart, persisted `running` jobs return to `queued`; pause state is preserved. Downloader/encoder processes run in Windows jobs configured to die with the engine, preventing an orphan transfer from racing its recovered replacement. Partial-file reuse depends on provider/tool support. Recovery is at least once, not a promise that network or encoding work happens exactly once.

The engine is started on demand. An open GUI reconnects after a crash, and the next CLI invocation also restarts it. There is no boot/login task, Windows service or independent crash supervisor: after a reboot/crash with no clients, open the GUI or invoke the CLI to continue. Failed jobs remain failed until explicitly retried.

## Verification

```powershell
pnpm check
pnpm package
uv run tests/automation.py --bin build/automation/bin
```

The integration suite uses a compiled offline provider fixture with isolated state and media directories, including paths with spaces. It exercises concurrent startup/submission, durable replay and lost responses, malformed/versioned transport, detached queue drain, pause/resume/cancel/retry, playlist finalization, crash recovery, idle restart and SQLite integrity. Evidence remains under `build/automation-tests/<run>/report.json`. This does not establish live behavior of external providers, sign-in or Task Scheduler configurations.
