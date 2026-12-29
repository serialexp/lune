# 97 — CLI self-update and release notice

Status: implemented — Linux end-to-end tested; macOS and Windows runtime untested
Owner: Bart
Last updated: 2026-12-29

## Implementation status

### Done

- [x] **Install and update.** Release provenance, shared HTTPS transport, verified staging, replacement and rollback.
- [x] **Nightly opt-in.** One safe terminal question, explicit controls, persistent user jobs and a last result.
- [x] **Cached notice.** Stderr only, one detached attempt per day, silent in noninteractive and protocol contexts.

- [x] **Gates.** Linux end-to-end installer/updater, terminal isolation and scheduler stubs; cross-builds for x86-64 and arm64 Windows and arm64 macOS.

### Outstanding

_(none for implementation; native Windows/macOS execution has not been verified)_

## Why this exists

Bart (2026-12-28/29) asked for a new-version notice and the same strictly opt-in overnight update as `gt`. `mahina update` already means package updates; the new command is `mahina self-update`. Embedders and dev binaries have no updater, and scripts never get an interactive prompt.

## Commands and eligibility

- `mahina self-update [now]` updates immediately; `rollback` restores the previous executable. Neither needs nightly consent. `status` reports recorded consent and last result; `enable` and `disable` change consent and install/remove the user job. These names and the prompt match `gt`.
- Only the release packager enables the updater in a binary. Manual updates, rollback and notices work with a writable release install (including an extracted Windows ZIP). For nightly scheduling only, `install.sh` registers the installed file beside the executable; the receipt identifies the executable and does not bless another file copied over it. The public release origin is compiled in; a test transport can use loopback only through an explicit test build.
- Ask `Allow mahina to install updates overnight? [y/N] ` only on a fully interactive REPL startup, when a user scheduler is available and not in CI. `y` or `yes` opts in; empty, EOF or any other answer does not. Display the question once; concurrent starts do not race to ask. Never read script, inline chunk, protocol, or replay input for this. Explicit controls remain available without a terminal.
- Linux uses a user systemd calendar timer at local 03:00 with `Persistent=true` and random delay up to one hour. macOS uses a per-user LaunchAgent, with a stable per-install spread over that hour and a due-date guard for RunAtLoad/catch-up. Unsupported schedulers never ask. Jobs call the same binary with a private command; it rechecks consent under the updater lock before doing anything. Disable revokes consent before removing the job.

## Download and swap

Use `src/pkg_http.zig`, doc 92's TLS and redirect boundary, with no authorization. Select the highest stable `vX.Y.Z` from the Gothab release listing (never use post date). Do nothing if it is not newer than the file currently installed under the lock. Read that release's `mahina-<tag>-SHA256SUMS` and require exactly one matching checksum for its archive. Stream to a private file with a hard bound; verify the entire archive before extracting only the exact expected executable into a staging file beside the target. Check the staged program's `--version` against the selected version with null stdin, bounded stdout/stderr and a five-second capture deadline. No release asset can choose an output path. The transfer and extraction are linear in asset size and use bounded working memory; limits are 4 MiB release JSON, 64 KiB sums, 64 MiB compressed/128 MiB executable.

The per-install OS lock covers state transitions and executable changes, including reinstalling through `install.sh`. Save the previous executable before POSIX atomic rename. On Windows save `mahina.previous.exe`, move the running file to a unique aside name, then rename the staging file into the vacated name and restore the old path on failure. If Windows loses power between the two renames, copy `mahina.previous.exe` to `mahina.exe` before running the CLI again. Rollback is explicit, does not consult the network, and turns off nightly updates so the next night cannot immediately reinstall the version just rolled back. An installer receipt names both acceptable file identities during the swap, so consent survives a committed rename without mistaking an unrelated file for this install.

## Notice

An eligible interactive human invocation (including scripts) only reads the small cached result and may print one line on stderr if the cached version exceeds this binary's version. No invocation waits for a request. The first invocation each UTC day claims the attempt atomically before starting a worker, a detached invocation of this same executable with all three stdio streams set to null. Failure preserves the last good answer and does not retry today. An unwritable or unavailable cache, CI, non-terminals, recording/replay and protocol modes are silent; `MAHINA_NO_UPDATE_NOTIFIER=1` turns off the notice independently of the nightly setting. A successful update makes an older cache answer irrelevant immediately.

## Verification

Synthetic releases and temporary installs exercise success, already current, corrupt downloads, wrong executable version, rollback, installer lock contention, consent persistence and duplicate daily claims. PTY and pipe tests cover prompt isolation and unchanged script output, exit code, and recording. User scheduler tests run against stubs, never the operator's scheduler.

One post-implementation Claude Opus review caught a zero-byte prompt reader, install/rollback races and durability gaps; the implementation now preserves the old binary and consent state across the expected failure points. The Linux smoke is wired into CLI release CI.
