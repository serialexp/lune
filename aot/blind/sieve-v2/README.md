# Sieve v2 — in-session compilation

[Task](TASK.md) · [ABI](sieve.h) · [v1 judge, oracle and baseline](../sieve-v1/README.md)

Bart initially authorized one fresh round-one session per eligible provider,
then [private revisions](#private-revisions) for the three verified entrants only.
[Round one](round-1.md) and [round two](round-2.md) are sealed. V1 is sealed.
Only the submission process changes:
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
Antigravity now uses a fresh [ACP session](#antigravity-acp-after-the-paid-sessions)
with empty history, knowledge, log and plugin mounts. Both overlays mask global
instructions and are local to Bubblewrap.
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
## Post-round harness changes (offline only)

- [Codex 0.172.0 JSONL encoder](https://github.com/openai/codex/blob/rust-v0.172.0/codex-rs/exec/src/event_processor_with_jsonl_output.rs):
  `item.completed` with an `error` item encodes notices including warnings,
  deprecations and model reroutes, not a failed turn. Count warnings without
  keeping payloads; reject reroutes, unexpected item shapes and unverified CLI
  versions for that exception. Allow plan bookkeeping, not additional tools.
  Require notes after the last lab action and a terminal `turn.completed`.
- Antigravity 1.6.4 advertises `antigravity/alwaysLoad` in its installed CLI.
  Request eager loading so the tool schema needs no file read. Validate
  direct names or `call_mcp_tool` with matching `tool_info` and explicit
  `ServerName=ziglab`, `ToolName=check`. Unknown steps still fail closed.
- All participants see approximate remaining seconds on check replies. The
  launcher still enforces 1800 seconds. `checks.json` now counts every tool
  request, invalidating any earlier success before validation or compilation;
  a rejected edit cannot leave an eligible stale entry.

`./zig-out/bin/mahina aot/blind/test_lab.mah archive` replays synthetic event
and archival controls; `just trial-test` also runs the real isolated lab with
mock clients. These changes do not establish the lost notice or step contents,
resolve a provider timeout, or reopen any [sealed attempt](round-1.md).

## Post-fix first-round reservations

Bart authorized one further blind attempt each for Codex, Antigravity and
Grok. `just --no-deps trial-post-fix sieve-v2 PROVIDER` (codex, agy, grok)
checks the last failed record and packet before reserving the corresponding
`post-fix/PROVIDER-r1` directory exclusively. Same prompt, no feedback,
no Claude rerun, no revision or synthesis. A timeout consumes the reservation.

## Antigravity ACP after the paid sessions

Both 1.6.4 print-mode logs show a soft-denied tool confirmation, followed
by `approved=false` and cancellation (`McpTool` step 4 and `McpZiglabCheck`
step 2 respectively). The explicit allow rule did not prevent the prompt.
Neither attempt reached Zig. Keep the print decoder for historical streams.

The lab now uses `/usr/bin/socat` to connect two stdio processes inside
Bubblewrap: [a Mahina ACP client](../agy_acp.mah) and `agy acp`. As in
agent-ui's `crates/antigravity/src/{runner,hook}.rs`, `session/new` supplies
the one MCP server and `--add-dir` supplies read-only lifecycle hooks. Unlike
agent-ui, no global permission bypass: the client selects only `allow_once`
for an identified check. The wildcard [hook](../agy_hook.mah) denies every
other tool, including native reads. The [policy](../agy_policy.mah) accepts
only `mcp_ziglab_check` or an explicit `call_mcp_tool` for `ziglab/check`.
No resume, filesystem or terminal client capabilities. Failure to identify a
request, missing hooks, a denied action, incomplete calls, counts disagreeing
between ACP, hook and lab, or missing final text invalidates the session.
Only bounded phase/count diagnostics and the final response leave the client.

`./zig-out/bin/mahina aot/blind/test_lab.mah acp` uses the actual transport,
hooks and isolated compiler with a mock ACP peer; `deny` exercises refusals.
`just trial-test` includes both. Real 1.6.4 answered `initialize` with ACP 1
in a separate networkless empty-home check. Live tool dispatch remains
unverified at that stage. Bart subsequently authorized one blind ACP session.
`just --no-deps trial-agy-acp sieve-v2` checks the prior print failure and
packet hashes before reserving `acp/agy-r1` exclusively. No feedback, resume,
replacement of old records or automatic retry.

## Private revisions

One `just --no-deps trial-revise sieve-v2 PROVIDER` each for `claude`, `codex`,
`agy`, after `just trial-test`. No Grok, synthesis, resume or automatic retry.
The registry fixes the accepted SHA-256 and root (original, `post-fix/`, `acp/`
respectively). Check the matching round-one record, decision, final lab check,
source and five scores. Only that entrant's source, disassembly and per-region
summary accompany the original packet. The lab starts with those source bytes
and **no** probe or successful receipt. A fresh final check remains mandatory.
Reserve `PROVIDER-r2/` in the original archive once, including on timeout.

Audit unchanged source and object, check independently across the domain, run
five rotating scores and two 16-pair blocks against that entrant's original
with reversed starting order. Same CPU, judge and seed. Report all 14 regions;
keep the last valid source on failure. No automatic promotion of a subset win.

## Separate synthesis

[Sealed results](synthesis.md) — same machine instructions as Codex R1.

Bart authorized one fresh `just --no-deps trial-synthesize sieve-v2` after
both rounds. The private manifest orders five numbered entries without
ranking. Check the registry digest, decision, final lab check, parent for
revisions, and five consistent scores per entry. The three originals and
both valid revisions must appear exactly once. No operator, failed sources,
provider labels, notes, private seed or raw samples. Claude receives the
original packet, numbered sources, listings and recomputed summaries via
stdin. Start with an empty lab, unchanged limits, no retries. Review and
verify unchanged bytes before scoring with `synthesis` provenance. Compare
against the latest valid entry per entrant in both starting orders.

[Local cutoff challenge, bounds and source obligations](bounds.md) follow synthesis.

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
