# Loop ring — independent attempts, 2026-12-26

[Contract and frozen reference](README.md) at `6dd3303a`. One checked request
per route, all first responses sealed before private feedback. No retries or
repairs. `~/Projects/ring-v1-trial-runs/` holds the raw evidence and operator
scripts. CLI isolation limits in [operator notes](../README.md) apply.

* Claude (`claude-opus-5-6`, CLI 2.1.354) accepted `831306ce1541`. No tools
  reported. Five processes, median [range] ns/call: **3.246 [3.211,3.289]**
  at length 64, **3.053 [3.051,3.092]** at length 16.
* Antigravity 1.6.4: Zig build exceeded the sandbox memory limit. Its notes
  mention 27 user rules not in the packet; treat as non-blind.
* Grok 4.7 (CLI 1.0.106): Zig rejected array repetition at line 113. Its notes
  mention “X rules” absent from the packet; treat as non-blind too.
* Codex CLI 0.172.0: response validation failed, no accepted source.

The three failures receive only their respective fixed categories. The sole
accepted entry receives its own source, object listing and scores. No other
solutions, operator results, private diagnostics or seed in any revision.

## What changed

For `n >= t`, Claude decomposes the checksum modulo M into
`31^n*A[t] + 31^j*U[t,s] + j*alpha[c,p] + beta[c,p] + K[t,s]`, where
`j=n%t`, `s=(n-j)%13`, `c=t%13`, `p=n%13`. Matching the initial transient at
`t` avoids replaying it. A 128-byte row per length through 256 holds the
phase coefficients and a reciprocal. For larger lengths the entry computes
one row locally; for `n<t` it uses incremental updates. This is **not** the
operator's uniform bounded work over all lengths.

The fast path uses a multiply and shift by 31 for division: rounding the
reciprocal upward adds less than `n/2^31 < 1/t`, so cannot cross the next
integer. Two power-table reads, multiply-high modular reductions and indexed
coefficient loads replace block replay. The two large products and remaining
terms sum below 2.01e18. The listing branches at `n<t` and `t>256`, not the
timed inputs; the large path uses a local frame, no imports. The coefficient
rows occupy 32,896 bytes; the power and phase arrays fit the remaining cap.

`operator-v-claude-r1.json`, 16 alternating pairs: length 64 **12.465 → 3.172**
ns/call (paired ratio .256), length 16 **12.122 → 3.014** (.248). All 32
favored Claude. Median sibling activity 5.3%, maximum 15%. This compares whole
algorithms on two distributions; it does not isolate the reciprocal or say how
much the larger-length path costs.
