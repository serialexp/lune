# Table fallback v1 — first round

Freeze `6cea29c7` (commit `fb61aa41`). One request per authorized route (Claude, Codex, Neon), no retries. Verified prompt bytes, model requests, and recorded argv against the frozen packet (`TASK.md` `116d86e5`, `table.h` `6b9add20`) and manually audited every submitted source and GCC disassembly before scoring. No tool use or outside context. Neon ran masked with `--no-server`; neither its model nor Codex's was reported independently. Private `../table-fallback-v1-trial-runs/` holds `claude-r1`, `codex-r1`, `agy-r1` with response/transcript digests, `own/`, `gate1-timing/` (`seed = 20261229`), and all callable/process/paired reports. No compiler admission.

Inspected source and GCC disassembly before scoring. Section sizes below are executable, allocated immutable (including rodata/unwind/notes), then writable. Zero external imports, zero FP control changes, bounded stack (`<= 32 KiB`), zero writable static state (`0 B`), and only allowed Linux syscalls (`9`/`11`, plus `28` `MADV_HUGEPAGE` at `>= 2 MiB` in Claude) observed.

- Claude C, `10498/816/0` (`first-claude.txt`). Hybrid dense non-negative integer array part (`>= 1/2` full doubling) + linear-probed 24 B `Slot` hash part with backward-shift deletion and software prefetch (`PREFETCH_AHEAD = 12`); 24 KiB stack arena + size-class free lists + dedicated `>= 256 KiB` mappings + `MADV_HUGEPAGE` at `>= 2 MiB`; real `Compact` hash-indexed tables for lifetime extents, reusing the owners' mapping for the enclosing extent.
- Codex C, `5046/816/0` (`first-codex.txt`). Shared open-addressing dictionary (`LOCAL_CAP = 1728`, ~31 KiB stack fast path) packing `(key_tag, target_id, val_tag, 4-bit hash fp)` into 16-bit metadata with split `keys[]`/`values[]`/`meta[]` arrays and backward-shift deletion; shape-based reusable extent arrays and dense handle array for `EnclosingTable` in `table_lifetime_reclaim`.
- Neon C, `14398/1208/0` (`first-agy.txt`). Hybrid dense array + SwissTable-style 16-byte SIMD control-byte hash table + 20 KiB stack arena with 10 segregated size classes (`48..18448 B`) and direct `mmap`/`munmap` for larger allocations; full general dynamic `Table` instances across all three lifetime scopes.

CPU 3, serial, five processes × 13 sessions per region (`seed = 20261229`). Matched three warm/cold pairs and `strace -c` separately; 83/83 parity and zero median JIT losses across all 83 regions (warm and cold) for all three entries and own reference. 16 callable AB/BA pairs vs own (`0.0145`–`0.0200` SMT sibling activity). Faster/slower/split counts require both AB and BA medians to agree.

| Entry | `dynamic-width=74897` ns | `growth-cross` ns | `dense-cross` ns | `sparse-cross` ns | `churn-cross` ns | `handle-cross` ns | `scratch-rounds=65536` ns | `owned-slots=2048` ns | `shared-count=16384` ns | `dynamic-width=74897` warm/cold us | Peak RSS there (KiB) | calls | ELF B | vs own (W/L/S) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| Own (`entry.S`) | 11459223 | 853719 | 1857189 | 1909015 | 4549912 | 897090 | 7961151 | 7280356 | 766426 | 19636/21491 | 40896 | 22 | 3960 | – |
| Claude R1 | 6582739 | 329828 | 329928 | 1301698 | 1708260 | 624540 | 4297199 | 3459319 | 120025 | 14355/16342 | 36072 | 19 | 12776 | 81/0/2 |
| Codex R1 | 7798607 | 559919 | 1380866 | 1387128 | 1201401 | 632034 | 2115422 | 1623671 | 24315 | 14980/17766 | 34928 | 18 | 7288 | 81/2/0 |
| Neon R1 | 5540156 | 530012 | 317315 | 837769 | 2150868 | 539311 | 10005259 | 7067597 | 363871 | 12784/14852 | 34944 | 22 | 17032 | 67/14/2 |
