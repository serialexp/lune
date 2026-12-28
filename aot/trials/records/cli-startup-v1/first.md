# CLI startup — independent round

Freeze `a62670a7`, baseline `cadaa388`. All three checked routes received
only the packet and ABI (Neon also got the standard no-tools wrapper).
The archive permission preflight initially stopped before creating any lane
or launching a provider; directory corrected to 0700. Exactly three fresh
requests, no retries. Inspected complete answers and route metadata before
extraction; no indications of outside context. Requested and reported models
are recorded separately in first-rows.tsv; Neon masked, embedded server.
No tool traffic accepted, no repairs. Private `../cli-startup-v1-trial-runs/`
lanes `{claude,codex,agy}-r1`, seed in `local.6O5CF7ju/`.

- Claude: literal byte comparisons unrolled 16 ways, then sticky shift DFA
  with separate restricted states. Two qword reads revisit 16 bytes only
  after proving them nonzero. Low six bits index the next transition. Three
  saved registers on failure keep callback alignment. Accepted unchanged.
- Codex: eight-way signed byte tests stop at zero or high bytes before any
  later load. Lead-specific first continuations and sequential tail checks.
  Three pushes before indirect sink call and explicit EINTR retry. Accepted.
- Neon: rejected in source review, not built or measured. Its first 32-byte
  load can read 31 bytes beyond an empty string's NUL. Page containment and
  masking after the load do not satisfy TASK.md:19. Only a transcript hash
  and failure category are sealed. No feedback beyond contract rejection.

Both accepted objects have only the two exports, write and exit confined to
Linux glue. Same CPU 3, flags and seed. Five callable processes per accepted
source and operator assembly, 13 samples per region per process, invariant
disassembly. Each `*-regions.tsv` also has all 64 fresh-process regions with
three rotated cold/warm samples, peak RSS, image, separate syscall counts
and spreads. All stdout, stderr and statuses matched, no JIT median losses.
Operator control is not a submission. Unpaired medians are not rankings.

| Entry | text / allocated other / ELF B | no args / 32 KiB ASCII / valid / invalid holdout ns | valid warm/cold µs | invalid warm/cold µs |
|---|---:|---:|---:|---:|
| Operator |272 / 56 / 960|90 / 6492 / 1984 / 1613|95 / 139|116 / 124|
| Claude |930 / 2104 / 3752|130 / 3747 / 1894 / 1613|105 / 150|109 / 161|
| Codex |440 / 56 / 1184|120 / 6683 / 3647 / 2956|70 / 120|89 / 150|

Both holdouts: 196608 B peak; strace -c totals 1 valid, 2 invalid (execve
included, exit omitted). No compiler admission.
