# Operator notes — never send this directory to a researcher

This is a manual trial. Each shortcut makes **one paid CLI request** using
that provider's default model. No automated retries, scoring or synthesis.
From the worktree root choose one: `just trial-claude`, `just trial-agy`,
`just trial-grok` or `just trial-codex`. `just trial-test` uses mocked CLI
responses and local compiler tests; it does not contact providers.

The [launcher](invite.py) pins the v1 packet hashes and reproduces the
accepted first-round prompts and flags. Model defaults and CLI versions can
drift. It prints a new private directory under `~/Projects/codec-trial-runs/`
with the prompt, invocation metadata and, on completion, answer. Review the
answer manually before extracting source. A failed run retains its attempt
record. Never send the run directory to another entrant.

Bubblewrap isolates scoring, **not the chat**. The prompts use a fresh temp
working directory, no resume and provider-specific restrictions. Claude gets
the two packet files too. Codex additionally masks Projects and its global
instructions on this host. These are not hermetic model sandboxes. In
particular, Antigravity still advertises tools and lacks a verified memory-off
switch. Record any uncertainty, tool use or unexpected context separately.

## Private revision

`just trial-revise grok` (or `agy`, `claude`, `codex`) makes **one new request**
using the same profile with the original packet plus only the selected
provider's accepted round-one source, disassembly and timing summary. It does
not resume a thread or pick the most recent run. [The cohort](feedback.py)
pins the exact source hashes, including the second Codex entry. The five
private score reports must match that source and agree on the disassembly.
No seed, ranking, other submissions or operator notes are sent. This replays
round two, not an automatic next round. As before, provider memory controls
vary; inspect the resulting answer and provenance before scoring.

## Handoff

1. From `aot/blind`, run `python3 trial.py export /tmp/new-packet` with a
   fresh destination. It writes only `TASK.md` and `codec.h`. Attach those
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
   python3 trial.py score control/entry.c /tmp/control-report.json \
     --cpu 3 --model control --provenance control --seed 1234
   ```

   For a participant change the paths, model and provenance (`blind`,
   `historical` or `synthesis`). Reports are exclusive-create and include
   hashes, disassembly, raw thread CPU samples, medians and ranges. Rotate
   submission order between repeated trials; report spread, not best-of-N.
   Keep the two scores separate. The operator, not the model, records identity.
4. Audit the disassembly and source for actual materialization, comparison,
   ABI, ISA, no undefined behavior and no harness interference. A passing
   test is not a proof. Return only that participant's own scores or a brief
   sanitized failure category, never the JSON, raw diagnostics or seed. Seal
   independent submissions before a separate synthesis session sees any.

## Scope and verification

Linux x86-64, Ubuntu GCC 13.3.0 layout, Bubblewrap with user namespaces,
`prlimit`, `taskset`, static libc, Python 3.12.
`python3 -B -m unittest -v test_trial` exercises real compilation and execution of C and generated
assembly, negative cases, packet contents, and mount/environment isolation.
No VM build required. The source limit is 1 MiB. Compilation, object inspection,
link and execution use separate namespace invocations with no network or
checkout. The static runtime sees only the executable and bounded scratch.
No fallback to host execution. Resource limits are per process, not a VM.
Only run reviewed cooperative submissions: object checks are a filter, not an
ISA verifier, and native code shares the judge's address space. Never treat
this as a secure service for adversarial uploads.

The judge validates both directions independently with seeded inputs, guard
pages, offset buffers, malformed lengths, unsigned boundaries and maximum count.
It also checks arbitrary initial payloads/checksums and both board checksums.
Scoring times only allocation-free repeated calls, not setup or the oracle.
The v1 ABI intentionally measures one whole round per call, not an entire
batch owned by the submission. No assumption that the three low bytes of the
first word are constant is valid. Keep this contract frozen within a cohort.

## Paired timing

After review, run `python3 -B paired.py OLD/entry.c NEW/entry.S REPORT.json
--seed COHORT_SEED --cpu 3 --pairs 16` from this directory with actual source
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
