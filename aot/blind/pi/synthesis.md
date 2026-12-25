# Pi v1 — synthesis rejected, 2026-12-25

One fresh restricted Claude request after [both rounds](round-2.md), using
`just --no-deps trial-synthesize pi-v1` and the tested CLI. The five accepted
sources, object listings and timing summaries were numbered without provider
names, seed, notes, operator entry or rankings. The private manifest and
`synthesis/` in `~/Projects/pi-v1-trial-runs/` preserve the exact inputs and
answer. This is not another independent entry.

The proposed C source (`0561f9d2ea74`) combines a batch reciprocal fallback
with packed 32-bit differences of fractional parts and an approximation to
the alternating tail. It is **not a verified witness**. The unchanged
`trial-score` object inspection rejected undefined `__stack_chk_fail` under
the frozen GCC flags. The packet forbids external dependencies. The sandbox
never linked or executed the submission, so there is no correctness result,
timing or pairing. No flag change, exception, source repair or retry.
