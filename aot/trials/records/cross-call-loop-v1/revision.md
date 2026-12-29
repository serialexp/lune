# Gate 3 Private Revisions — `cross-call-loop-v1`

One private R2 revision per provider (`codex`, `claude`, `agy`; 0 retries, zero cross-provider leakage). `codex-r2` received only `codex-r1`'s source, disassembly, and 5-run timings; `claude-r2` and `agy-r2` each received only their sanitized `resource` rejection notice.

## Entrant Summary

| Entrant | Route / Model | Status | `.text` | Immutable | Writable | Paired vs `own` (`W/L/S`, `sib`) | Head-to-Head | Whole-process Parity |
|---|---|---|---:|---:|---:|---|---|---|
| `codex-r2` (`entry.c`) | `codex` / `default` (`unreported`) | **ACCEPTED** | 10,743 B | 1,152 B | 0 B | **70/0/6** (`0.0031`) | `65/4/7` vs `codex-r1` (`0.0015`) | 76/76, 0 JIT losses |
| `claude-r2` (`entry.c`) | `claude` / `default` (`claude-opus-5-6`) | **ACCEPTED** | 11,104 B | 1,408 B | 0 B | **70/1/5** (`0.0031`) | `17/55/4` vs `codex-r2` (`0.0030`) | 76/76, 0 JIT losses |
| `agy-r2` (`entry.c`) | `agy` / `gemini-4-neon-high` (`unreported`) | **ACCEPTED** | 7,756 B | 552 B | 0 B | **68/2/6** (`0.0024`) | `1/69/6` vs `codex-r2` (`0.0018`); `9/63/4` vs `claude-r2` (`0.0024`) | 76/76, 0 JIT losses |

## Key Observations (Gate 3)

- **All three R2 entrants passed on the first attempt** within the `16,384 B` `.text` budget, with `76/76` byte-for-byte pinned tier-0 parity and `0` JIT process losses.
- **`codex-r2` improved over `codex-r1` on 65/76 regions (`65/4/7`, `sib = 0.0015`)** and achieved **zero losses against `own` (`70/0/6`)**.
- **`claude-r2` and `codex-r2` are strongly complementary (`17/55/4`, `sib = 0.0030`)**, giving Gate 4 synthesis four strong accepted entries (`codex-r1`, `codex-r2`, `claude-r2`, `agy-r2`) spanning distinct strategies.
