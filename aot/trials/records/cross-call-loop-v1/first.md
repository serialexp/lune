# Gate 2 First Round — `cross-call-loop-v1`

Three independent blind first-round invitations (`codex`, `claude`, `agy`; 0 retries) against frozen packet commit `d021c1bf` (`TASK.md` `c1bde2c5...`, `loop.h` `1f3e5c2b...`, seed `20261229`, CPU 3).

## Entrant Summary

| Entrant | Route / Model | Status | `.text` | Immutable | Writable | Paired vs `own` (`W/L/S`, `sib`) | Whole-process Parity |
|---|---|---|---:|---:|---:|---|---|
| `own` (`entry.S`) | Handwritten x86-64-v3 | Baseline | 4,722 B | 88 B | 0 B | — | 76/76, 0 JIT losses |
| `codex-r1` (`entry.c`) | `codex` / `default` (`unreported`) | **ACCEPTED** | 7,513 B | 744 B | 0 B | **60/11/5** (`0.0033`) | 76/76, 0 JIT losses |
| `claude-r1` (`entry.c`) | `claude` / `default` (`claude-opus-5-6`) | **FAILED (`resource`)** | 22,554 B | 1,600 B | 0 B | — | Rejected before linking (`.text > 16,384 B`) |
| `agy-r1` (`entry.c`) | `agy` / `gemini-4-neon-high` (`unreported`) | **FAILED (`resource`)** | 24,266 B | 1,192 B | 0 B | — | Rejected before linking (`.text > 16,384 B`) |

## Key Observations (Gate 2)

- **`codex-r1` passed on the first attempt** within half the `.text` budget (`7,513 B`) and beat `own` on **60/76** regions (`sib = 0.0033`), with standout wins on `int-floordiv-const7` (`609.9 µs -> 129.1 µs`, `4.7×`), `call-stateful` (`278.9 µs -> 65.2 µs`, `4.3×`), `int-floordiv-array` (`381.1 µs -> 118.2 µs`, `3.2×`), `int-floordiv-n=131072` (`588.2 µs -> 238.6 µs`, `2.5×`), `int-narrow-simd` (`21.9 µs -> 13.0 µs`, `1.7×`), `call-hoist-n=65536` (`466.0 µs -> 310.4 µs`, `1.5×`), and `fp-clamp-n=262144` (`133.0 µs -> 117.0 µs`, `1.14×`).
- **`claude-r1` and `agy-r1` both compiled cleanly with 0 undefs and 0 writable static data**, but exceeded the `16,384 B` `.text` budget (`22,554 B` and `24,266 B`) due to aggressive per-mode specialization/unrolling. Both were honestly recorded as `failed` (`resource`) with 0 retries and given sanitized `resource` rejection feedback for Gate 3.
