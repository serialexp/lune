# Sieve v2 — in-session compilation

[Task](TASK.md) · [ABI](sieve.h) · [v1 judge, oracle and baseline](../sieve-v1/README.md)

Bart authorized one fresh round-one session per eligible provider, no
revisions or synthesis. V1 is sealed. Only the submission process changes:
same count-only domain, budgets, 14 separate regions, judge object and
operator source. No entrant needs to remember pre-release Zig syntax unaided.

Run `just trial-test` before paid requests; use `--no-deps` with the tested
tools. After the initial Claude and Codex sessions Bart authorized one each
for `trial-grok`, `trial-agy` and `trial-codex-replacement` with `sieve-v2`.
The replacement requires the original failed Codex record with matching
packet and reserves `codex-r1-replacement` exclusively. Never overwrite the
original, persist provider settings, or fall back to shell or text-only mode.

Grok gets a private leader socket, no memory, no subagents, no web and only
integration discovery/dispatch. Its temporary config disables Claude/Cursor
compatibility and exposes one server. File-backed dispatch is denied.
Antigravity gets an embedded server, fresh project, empty history, knowledge
and plugin mounts and a single MCP config. Its CLI can still advertise built-ins;
strict permissions deny file, terminal and URL actions. Reject unrelated tool
steps. Both overlays mask global instructions and are local to Bubblewrap.
Provider event validation keeps fixed failure categories, counts and last
event class, never raw reasoning or diagnostic payloads. Codex reconnect
notices require a fresh answer and a subsequent completed turn.

The provider CLI needs its ordinary model connection. Its temporary cwd is
fresh, Projects and the global instruction file masked, normal tools disabled.
Claude uses restricted mode, no built-ins, strict MCP and an explicit allow
rule. Codex ignores user config, disables shells, apps, search and memory,
and requires the scoped server. Check returned events as a second line of
defense. This is not a claim of hermetic model context. Record any anomaly.

The only exposed action is `ziglab.check` over stdio. The server runs with
cleared environment, fixed paths and no private inputs. It holds one entry
and one probe in memory, each <=1 MiB. Each call compiles them separately
through the existing isolated Zig pipeline; only the probe may reference
`sieve`. Static link with the public clock/result runner, never the judge.
The runtime namespace has no network, checkout or other submissions. CPU,
address-space, file and output caps apply. No paths, commands, options or
executable arguments accepted. The tool returns diagnostics or probe result
and CPU time, optionally a bounded object listing. Self-tests are not scores.

After the Codex replacement exposed a cleanup bug, archive `practice.zig`
(the most recent successful build, not necessarily the final attempt) before
parsing the response. Never score this file. An invalid stream can leave
practice evidence but not `checked.zig` or an accepted answer.
Keep `checks.json`, `checked.zig` and the exact notes separately. Verify the
last call succeeded and its digest matches the source. Review that file before
copying it byte-for-byte to `entry.zig` for standard isolated `trial-score`;
never reconstruct it from prose. No source repair or retries. A missing tool,
failed final check or invalid response does not qualify. Local controls use
mock providers and run the real tool under all four namespace configurations.
## Operator freeze

`~/Projects/sieve-v2-trial-runs/measure.mah` used the tested tools before
invitations. Same operator `99541f261d80` and judge object `7677bfe5bbc7`,
fresh private stream, CPU 3. Five process medians, sibling busy 132/447 ticks.
Do not compare across seeds or use these standalone times for close rankings.

| Region | ns/call | min–max |
|---|---:|---:|
| n=2 | 11.25 | 11.25–18.75 |
| n=444446 | 14608.62 | 14536.00–16007.50 |
| n=888890 | 23833.50 | 23734.38–26251.62 |
| n=1333334 | 31878.50 | 31767.00–35054.38 |
| n=1777778 | 39125.75 | 38986.75–42969.12 |
| n=2222223 | 45797.00 | 45704.38–50811.38 |
| n=2666667 | 52304.25 | 51982.38–57749.38 |
| n=3111111 | 58241.62 | 57958.62–64340.50 |
| n=3555555 | 64126.25 | 63870.88–70648.62 |
| n=4000000 | 69875.88 | 69089.38–76815.12 |
| n=1000000 | 26003.75 | 25842.12–28993.12 |
| mixed | 39660.62 | 39561.62–45471.50 |
| small | 284.38 | 283.00–329.38 |
| square | 28241.62 | 28219.12–31882.25 |
