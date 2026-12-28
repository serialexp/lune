# CLI print v1 — first round

All three one-shot prompts ended with the exact frozen task and header, with
only the standard text-only preamble on Neon. Claude and Codex used defaults;
Neon was explicitly selected under the masked embedded-server profile. Source
review precedes extraction. No repairs, alternate build flags or retries.

- Claude: no outside-context indicators. Rejected on manual contract review,
  not extracted or compiled. The 16-byte copy path converts a raw byte span
  to `const __m128i *` before `_mm_loadu_si128`. A valid length-16 span at
  offset 1 from a 16-byte boundary violates alignment at the conversion itself;
  GCC 13's unaligned intrinsic accepts `__m128i_u const *`. Similar AVX and
  output casts. Additionally, an empty null string after a 4095-byte first
  string takes the zero-room branch after the tab and adds zero to null.
- Codex: no outside-context indicators. Unchanged C (including a per-run
  192-bit power cache and backward decimal pairs) failed isolated object
  inspection: GCC 13.3 with the frozen flags imported `__stack_chk_fail`.
  Only `program` is permitted; no link, execution, or changed flags.
- Antigravity: embedded Neon request failed (CLI exit 3 after 12 minutes,
  1857 stdout bytes hashed by the launcher, no validated answer). No source
  recovered or inspected, no assertion about unseen context. No retry.

No accepted first-round competitor. No paired competitor comparison possible.
The separately scored `own-regions.tsv` gives the median and range of five
13-sample process medians per stream, CPU 3. Its native replay matched all
73 tier-zero outputs, exit codes and diagnostic streams; 219/219 ELF, source
and descriptor hashes match the original run, zero warm or cold JIT losses.
`regions.tsv` remains the frozen process comparator. The reference is not a
blind entrant and cannot be used as an anonymous submission.
