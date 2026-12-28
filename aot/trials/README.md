# Native trial admission (Z-0)

`just aot-source-test` requires this gate. Parity is not a trial. The initial
ledger freezes existing debt; nothing in that snapshot is certified. In
particular, `aot/blind/objects-v1` is local controls only (9aa88dbb), and the
five text cohorts (0b14b86c, `aot/whole/numbers.md`) measured ns/call, not
whole programs. They all need new trials, including decimal and shortest.
Historical codec, grid, sieve and ring witnesses are not standalone coverage.

## Public record protocol v1

All paths below are relative to `aot/trials/records/<cohort>/`. Use a fresh
lowercase hyphenated cohort name. UTF-8 TSV, one LF per line including the
last, no headers except those specified, no tabs/newlines inside fields.
Hashes are full lowercase SHA-256; commits are full lowercase Git object IDs.
Never commit private inputs, seeds, unredacted responses or credentials.

Before opening submissions, **commit** `freeze.tsv` containing exactly the
first three rows of `seal.tsv` below. Include the actual public packet and
own reference evidence files in that commit. Every stage names its own
nonempty public evidence file (simple filename, no directories) and SHA-256.
The packet contains the task requiring `entry.c` or `entry.S`, not a Zig
entry. `own` points to the operator's actual assembly file `entry.S`.
Each accepted `first`, `revision` and `synthesis` artifact contains the
source SHA-256 on line one, `entry.c` or `entry.S` on line two, then exact
source bytes (no response prose). A failure instead contains the transcript
hash on line one, `failed` on line two and a sanitized category. Review
language, validity and isolation manually: the checker never executes entries.
Commit these artifacts as the rounds are sealed. The first appearance of
any such hash in Git must strictly descend from the freeze. Never edit sealed
artifacts. Dates are UTC `YYYY-MM-DDTHH:MM:SSZ`, in stage order.

`seal.tsv` rows in sequence (spaces here stand for tabs):

```
trial-v1 cohort baseline_commit
packet date file sha256 claude,codex,agy
own date file sha256
first date file sha256 route requested reported accepted|failed
revision date file sha256 route requested reported accepted|failed
synthesis date file sha256 claude default reported
bounds date file sha256
candidate date candidate.tsv sha256
public date public.tsv sha256
private date private.tsv sha256 attestation_commit private.sha256 attestation_sha256
rule date file sha256 general_rule_in_words
unrelated date unrelated.tsv sha256
covers inventory_id post_transfer_digest
reason suite program_id comparator metric explanation
```

Repeat `first` and `revision` once per route (including failures), `covers`
for every changed or newly certified item,
`reason` for every nonblocking regression. No empty stages. The baseline must be an
ancestor of the freeze. `claude` and `codex` request `default` and report
`claude-*` and `gpt-*` respectively. `agy` requests and reports
`gemini-4-neon-high`. Missing model metadata is `unreported` for Codex,
agy or a failed attempt, never an invented model. No substitute routes.

`candidate.tsv` is `binary<TAB>sha256-of-aot-compile` followed by the complete
sorted `id<TAB>sha256` source inventory from `zig run aot/trials/inventory.zig`.
The SHA-256 of this whole file is the candidate identity. Each matching
`ledger.tsv` line is `id digest trialed aot/trials/records/<cohort>/seal.tsv seal_sha256`.
Untrialed rows have only `id digest untrialed`. No exemptions, including
correctness fixes. Removed items leave the ledger. A replacement, even one
reintroducing a formerly removed item, is new and requires a record. A single
trial can cover multiple rows, including helper functions and type tags.

## Whole-program score files

`public.tsv`, `private.tsv`, `unrelated.tsv` each contain rows in this form:

```
program_id engine warm_ns cold_ns peak_bytes image_bytes syscall_count compile_ns warm_n warm_spread_ns cold_n cold_spread_ns compile_n compile_spread_ns
```

One row per engine per program: `candidate`, `previous`, `tier0`, `jit`,
plus `native` if a hand-written reference exists. Include a `native` row
for every program: when none exists its entire row is `program_id native absent`.
When `previous` cleanly refuses compilation for a newly supported program, its
entire row is `program_id previous refused` (crashes or wrong answers still
fail). For AOT engines (`candidate` and compiling `previous`), `compile_ns` is
a positive integer median with `compile_n >= 3` and nonnegative spread. For
non-AOT engines (`tier0`, `jit`, `native`), `compile_ns`, `compile_n` and
`compile_spread_ns` must be `0`, `0`, `0` and are not compared against
`candidate`. Use positive integer medians in ns and bytes, nonnegative integer
syscall counts, `warm_n`/`cold_n >= 3`, and nonnegative max-minus-min spreads
in ns. IDs use lowercase ASCII letters, digits, hyphens and underscores. Use
distinct IDs across suites; at least two unrelated programs. No pooled results.

On **any** public, private or unrelated program, candidate `warm_ns` or
`cold_ns` strictly above native `jit` is a blocking **JIT PROCESS FAILURE**
(doc 93). Neither a matching `reason` nor wins elsewhere can waive it. Ties
pass. All other strict increases (including `compile_ns` versus compiling
`previous`, plus memory, size and syscalls versus any comparator) are reported
and require a `reason` per comparator (suite is `public`, `private` or
`unrelated`; metric is the exact column name).

Only the independent evaluator (@snowy-wombat) produces `private.tsv`, with
opaque IDs. They commit `attest/<cohort>/private.sha256` to the public
`aot-open-corpus` repo. Copy that file verbatim beside `seal.tsv`:

```
sha256 <digest of private.tsv>
candidate <digest of candidate.tsv>
ids <comma-separated IDs in first-appearance order>
```

These three lines use **one space**, not tabs. A new record needs the external
commit locally; existing records still verify the copy on independent hosts.
A digest proves identity, not authorship or scientific merit. Review the
measurements, protocol and reasons with Bart; the gate does not accept a
waiver or decide whether a regression is justified.
## What the gate can prove

`inventory.zig` parses the standalone compiler with the pinned Zig AST. It
seals declaration tokens (not whitespace, comments or tests), including
nested methods, constants, data, type layouts, IR and library enum/union
fields, passes, text embeds, compiler driver, assembler and leaf build helper.
`fn.` identifies methods/functions independently of operation tags. A digest
of a tag alone is **not** approval for a changed handler. New imports are
restricted to inventoried backend modules, std and the explicit shared VM
input allowlist in `allowed`. The linker script is sealed as bytes.

The shared frontend is not frozen: parser, bytecode compiler, VM definitions
and their dependencies follow master. With unchanged backend seals a drift
in any pinned open example's ELF is reported for rescoring, not rejected.
This also reports changed images after a backend trial, until the image
pins are reviewed. These nine programs are sentinels, not a proof over all inputs. Imports
through already trusted modules, build-system changes outside the standalone
block, an altered toolchain, falsified reports or a deliberate rewrite of the
hook and its history pin need independent review. Protect the hook and full
Git history in CI. There is no bypass flag. All seals and the checker itself
are pinned relative to the initial ledger commit. Historical ledger changes
are replayed in first-parent order, so retired backlog cannot be restored.
