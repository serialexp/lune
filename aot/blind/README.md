# Operator notes — never send this directory to a researcher

## Workload-aware workflow

All commands run at the project root. The [registry](workloads.mah) binds each
versioned ID to exactly two public files and their SHA-256 digests, an ABI,
private judge, score dimensions, units and archive. No default workload.

| ID | Public packet | Score | Archive under `~/Projects/` |
| --- | --- | --- | --- |
| `dense-loop-v1` | [Gate 1 audit draft](dense-loop-v1/README.md) | 129 regions, ns/call and whole processes | `dense-loop-v1-trial-runs` |
| `objects-v1` | [local controls only](objects-v1/TASK.md) | allocation, fields, hash and marking; 90 regions, ns/node | `objects-v1-trial-runs` |
| `shortest-v1` | [round trip](shortest-v1/TASK.md) | 16 regions, ns/call | `shortest-v1-trial-runs` |
| `significant-v1` | [general format](significant-v1/TASK.md) | 272 regions, ns/call | `significant-v1-trial-runs` |
| `utf8-v1` | [argument validation](utf8-v1/TASK.md) | 18 regions, ns/call | `utf8-v1-trial-runs` |
| `number-v1` | [argument conversion](number-v1/TASK.md) | 18 regions, ns/call | `number-v1-trial-runs` |
| `decimal-v1` | [signed decimal](decimal-v1/TASK.md) | 52 regions, ns/call | `decimal-v1-trial-runs` |
| `sieve-v2` | [isolated Zig lab](sieve-v2/README.md) | same 14 regions, ns/call | `sieve-v2-trial-runs` |
| `sieve-v1` | [operator reference](sieve-v1/README.md) | 14 regions, ns/call | `sieve-v1-trial-runs` |
| `ring-v2` | [revisions](ring-v2/README.md) | 23 full-range regions, ns/call | `ring-v2-trial-runs` |
| `ring-v1` | [TASK.md](ring/TASK.md) + `ring.h` | Zig ns/call, 256 and 512 varying calls | `ring-v1-trial-runs` |
| `codec-v1` | [TASK.md](packet/TASK.md) + `codec.h` | ns/call at 50k and 1M; callable and round trip | `codec-trial-runs` |
| `grid-proof-v1` | [TASK.md](proof/TASK.md) + `proof.h` | Zig certificate ns/term at 5M and 50M | `grid-proof-v1-trial-runs` |
| `pi-v1` | [TASK.md](pi/TASK.md) + `pi.h` | ns/term at 50k and 5M; one whole call per sample | `pi-v1-trial-runs` |

New cohorts must declare a coverage plan. [Coverage](coverage.mah) generates
separate timing modes for ten evenly spaced anchors including both bounds of
each independent nonnegative integer axis (all values if smaller), plus
mixed regimes. Cross axes and include private seeded inputs, transitions and
recovery paths. Test the actual judge inputs against that plan. Extend the
plan for other domain types; do not exempt new IDs. A missing region fails
reduction and feedback. A candidate may specialize but never narrow its
domain. Carry the same regions through bounds and compiler comparisons.
V1 packets remain replayable, not evidence for unmeasured regions.

First run `just trial-test`. It uses mock CLI responses, trusted local controls
and real sandbox tests, never providers. Establish the operator's native reference
and verify it independently **before** requesting submissions. A control is not
that reference. To add a workload, supply a new ID, packet, oracle and control;
register its trusted build in `build.zig` (`trial-tools`) and test the timing
protocol and failure cases. Never change a frozen packet in place. `just trial-bounds` still
belongs exclusively to the SmallArray grammar, not arbitrary registered tasks.

Each of `just trial-claude ID`, `just trial-agy ID`, `just trial-grok ID` and
`just trial-codex ID` makes **one paid CLI request** with that provider's default
model, except text leaves pin Antigravity `gemini-4-neon-high` and exclude Grok. No automatic retries, scoring or synthesis. The [launcher](invitations.mah)
uses the [provider profiles](providers.mah), checks the packet and prints the
private run directory. A new `<provider>-r1` or `<provider>-r2` directory reserves
one attempt, including a failed call. Never remove it to retry. Retain the exact
prompt, invocation metadata and answer separately from the public packet. Review
the answer manually before extracting any source. Do not share run directories.

Bubblewrap isolates scoring, **not the chat**. The prompts use a fresh temp
working directory, no resume and provider-specific restrictions. Claude gets
the two packet files too. Codex additionally masks Projects and its global
instructions on this host. These are not hermetic model sandboxes. In
particular, Antigravity still advertises tools and lacks a verified memory-off
switch. Record any uncertainty, tool use or unexpected context separately.

## Private revision

For a new cohort, put only the reviewed `entry.c` or `entry.S` (only
`entry.zig` for [grid-proof-v1](proof/README.md) and [ring-v1](ring/README.md)) in that
provider's round-one directory. Record `score-1.json` through `score-5.json`
there with the **provider key** as model and `blind` as provenance. After audit,
`just trial-pin ID PROVIDER entry.S SHA256` (or the corresponding filename) checks the source and
creates `accepted.json` once (`decision.json` for ring-v1). For a reviewed
but rejected ring answer use `just trial-reject ring-v1 PROVIDER CATEGORY SHA256`
with the digest of the original `answer.md` and one of `build`, `contract`,
`result` or `resource`. Acceptance and rejection compete for the same exclusive
record. Only fixed text for that category enters the private revision.
The historical `codec-v1` cohort instead keeps its
four original directory/source/hash pins, including `codex-02`. Its revision
route replays that cohort, not a new first-round response.

`just trial-revise ID PROVIDER` is **one new paid request**, never a resume.
[Feedback](revision.mah) verifies the baseline, packet, five matching reports,
conditions and disassembly. It recomputes medians from raw samples rather than
trusting stored summaries. Only that entrant's own source, disassembly and
summary accompany the task. No seed, ranking, raw reports or other solutions.
An invalid baseline stops the request. For Zig cohorts only, an archived
`invalid or failed response` or `timeout` instead permits the one private revision with a
fixed response-validation category and no source or timing. This is not a
repeat of the first attempt. Never send raw failure diagnostics.
Grok and Antigravity take the prompt on argv; oversized prompts fail before
reservation. Treat process visibility on the operator host accordingly.

## Separate synthesis

After sealing both rounds, review every accepted source and listing for identity
or prompt leaks. In the private archive create `synthesis-inputs.json` with
`workload` and an `entries` array in neutral order. Each item pins `provider`,
`round` (1 or 2), `file` and `sha256`. Include all accepted submissions from
both rounds, never the operator or a failed attempt. Both rounds need the same
five `score-N.json` records per included entry. From the project root,
`just trial-synthesize ID` makes **one paid, fresh Claude request** in its own
`synthesis` directory. The packet adds numbered sources, object disassemblies
and recomputed timings only. No provider metadata, private notes, rankings or
seed. Score the audited result with provenance `synthesis`, then pair against
each latest valid entry. Do not use this route for historical codec replay.

## Handoff

For `sieve-v2` use the [lab profile](sieve-v2/README.md) instead of the
text-only handoff in step 1. Do not enable general host tools.

1. Run `just trial-export ID /absolute/fresh-directory` from the root with a
   destination outside the checkout. It writes only `TASK.md` and the registered header. Attach those
   two files (or their exact text) to a **new, tools-off, memory-off session**
   outside this project. No repo access, Git, browsing, project instructions,
   prior thread, shared forum, summaries, retrieval or hints. If that cannot
   be guaranteed, label the run non-blind. Do not give the model this README,
   the judge, the control, this conversation, or a link to the checkout.
2. Record model/provider/version, date, round, exact messages, source and notes
   in a private per-run directory outside the packet. Use the same packet and
   iteration budget for everyone. Review source before execution. Save only
   the submitted source as `entry.c` or `entry.S`, never run submitted commands.
3. Choose one nonzero private 32-bit seed for a cohort. Use the same host, core,
   seed, flags and judge for every contender. Example for the **control**:

   ```sh
   just trial-score codec-v1 aot/blind/control/entry.c ../codec-control.json control control 1234 3
   just trial-score pi-v1 aot/blind/pi/control/entry.c ../pi-control.json control control 1234 3
   ```

   For a participant change the paths, model and provenance (`blind`,
   `historical` or `synthesis`). Reports are exclusive-create and include
   hashes, disassembly, raw thread CPU samples, medians and ranges. Rotate
   submission order between repeated trials; report spread, not best-of-N.
   Keep every scored region separate. The operator, not the model, records identity.
4. Audit the disassembly and source for actual materialization, comparison,
   ABI, ISA, no undefined behavior and no harness interference. A passing
   test is not a proof. Return only that participant's own scores or a brief
   sanitized failure category, never the JSON, raw diagnostics or seed. Seal
   independent submissions before a separate synthesis session sees any.

## Scope and verification

Linux x86-64, Ubuntu GCC 13.3.0 layout, Bubblewrap with user namespaces,
`prlimit`, `taskset`, static libc, pinned Zig and the Mahina CLI. The historical codec regressions now run in
`test_codec.mah`, `test_sandbox.mah`, `test_providers.mah` and `test_workflow.mah`;
the original Python files are historical references only.
The [sandbox](sandbox.mah) uses a trusted [stdio shim](redirect.zig) to retain
file-backed output limits. The source limit is 1 MiB. Compilation, object inspection,
link and execution use separate namespace invocations with no network or
checkout. The static runtime sees only the executable and bounded scratch.
No fallback to host execution. Resource limits are per process, not a VM.
Only run reviewed cooperative submissions: object checks are a filter, not an
ISA verifier, and native code shares the judge's address space. Never treat
this as a secure service for adversarial uploads.

The [Pi judge](pi/judge.zig) checks binary64 bits and FP controls for zero,
short and boundary inputs, seeded cases and the timed calls, through 50M terms.
It uses a literal ordered oracle. The [C control](pi/control/entry.c) exercises
the public ABI only. The [operator reference](pi/reference/README.md) is a
separate, non-competing submission. The private judge is built separately from submissions
with the same x86-64-v3 ISA ceiling. Each prompt is capped at 128 KiB including
the terminating NUL for argv-based profiles; CLI capture is capped at 16 MiB
and each JSONL event at 4 MiB. A truncated stream is not a submission.

The codec judge validates both directions independently with seeded inputs, guard
pages, offset buffers, malformed lengths, unsigned boundaries and maximum count.
It also checks arbitrary initial payloads/checksums and both board checksums.
Scoring times only allocation-free repeated calls, not setup or the oracle.
The v1 ABI intentionally measures one whole round per call, not an entire
batch owned by the submission. No assumption that the three low bytes of the
first word are constant is valid. Keep this contract frozen within a cohort.

## Paired timing

After review, run `just trial-pair ID OLD/entry.c NEW/entry.S REPORT.json
COHORT_SEED 3 16` from the project root with actual source
paths and the private seed. This compiles once per entry and alternates order
between pairs. Each execution gets a new sandbox and the unchanged judge.
The Linux SMT sibling utilization is a coarse process-wide diagnostic from
`/proc/stat`, not a correction to sample times. See [round two](round-2.md) and the [Claude synthesis](synthesis.md).
The [bounded search](../bounds/README.md) compares the synthesis against shorter traces.

## Historical register

`gpt-6.3-astra`, `1f36aba`, [original measurements](../results.md): **non-blind,
out of competition**. Different driver, ISA and input guarantees. Do not rank
those numbers against v1 or show them to a fresh participant. The operator's
C control also has no leaderboard standing. See [round one](round-1.md) for the first cohort.
