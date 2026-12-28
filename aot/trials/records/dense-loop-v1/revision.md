# Dense loop v1 — private revisions

After `11dfe97a`, `just trial-revise dense-loop-v1 PROVIDER` once per
approved lane. Verified each original prompt byte prefix. Claude and
Antigravity received the generic contract rejection only. Codex received
only its pinned original source, listing and timing summary. New sessions,
no repairs or third attempts. Same isolation, CPU 3, private seed, flags,
judge object and per-region methodology as [round one](first.md).
Private records: `../dense-loop-v1-trial-runs/<route>-r2/`.

- Claude (`claude-opus-5-6`) uses 8-aligned aliasable vector stores, with
  forward alignment and a backwards-overlapping final vector entirely
  inside each span. Scalar stores cover lengths 0–3. It caps unsigned
  distance before increment, directs mixed limits and skips inside a
  same-sign binade only after observing three admitted values; the previous
  real addition resolves tie parity. The sign split drives affine spans
  and clipped binomial prefix sums. The generated `ramp` uses `vmovdqu`,
  four independent accumulators, fixed scratch and no allocation; 3965
  text bytes, 126 constant bytes. No accepted first-round time to compare.
- Codex (default, model unreported) retains exact directed bounds and a
  rounded-addition fallback. For the grid shortcut, `|x| < 2^36`, positive
  step at most `2^20`, at most 65536 updates and exact multiples of `2^-16`
  imply every scaled index stays strictly below `2^53` in magnitude. The
  directed limit is clamped by the full-run bound before conversion. The
  maximal four-cell head value is 242 (pass four, offset eight); byte
  packing is safe. The sign correction adds to the head where windows
  overlap. The local writer peels to 32-byte alignment before `vmovdqa`,
  uses eight stores per block, and `vmovdqu` on unaligned ends. Fixed
  stack, 4087 text bytes and 256 constant bytes. Both objects have only
  local calls, no writable static storage, and no ISA above v3.

- Antigravity 1.6.4 (`gemini-4-neon-high` requested, unreported) leaked
  global user context: the answer referred to the operator by name and
  echoed a personal rule absent from all six prompts. Quarantined as
  failed isolation, not extracted, compiled, scored or retried. No valid
  baseline. Neither attempt enters synthesis. Mask global context with
  `bwrap` for future cohorts; this frozen profile stays unchanged.

## Within-provider comparison

`revision-pair.tsv` is `just trial-pair` with Codex r1 old and r2 new.
Sixteen alternating pairs, one isolated compile per side; paired delta =
new minus old ns/call. AB and BA are separate medians of eight deltas;
`new_faster` counts strict wins. SMT sibling busy fraction median 0.2859.
42 modes favored the revision in both orders, 32 favored the original and
55 split or tied. At n=65536 the unpaired median fell from 24829.6875 to
21004.3125 but the paired delta was **+921.09375** (5/16 faster). Holdout
+251.09375, recovery +167.21875, four passes −297.6875. No domain win.
Process warm lower/equal/higher 76/3/50 and cold 85/2/42. Same RSS and
syscalls, ELF 7760 → 5992. Keep r2 as latest valid, not as a universal win.
Claude and Codex r2 had lower warm and cold CPU than frozen JIT in all 129
regions. These are entrant measurements, not compiler admission.
