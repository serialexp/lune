# Tagged conversion — first round

Freeze 54f2e259, matched process replay a336942e. Three fresh attempts;
no retries. All prompts matched the packet byte for byte (plus the standard
Neon no-tools wrapper). Masked Neon used --no-server. Checked metadata and
responses before judging; no indication of tool activity or outside context.
Models as reported, not inferred. Private archive ../cli-number-v1-trial-runs/
with {claude,codex,agy}-r1, own, local.Bl1E00fB seed and score/native/
summarize/seal helpers. No compiler admission.

- Claude: checked short tails and end-relative loads, bounded 16/32-byte
  blocks, 651 normalized powers, exact two-array midpoint fallback capped
  at 779 significant digits. Largest explicit stack subtraction 1048 B.
- Codex: checked 8/32-byte loads, powers factored at 27/54/108/216, exact
  two-array midpoint fallback at 800 digits. Even bases skip accumulation
  only with at least 64 digits left, not validation. Largest subtraction 1320 B.
- Neon: rejected by object budget in isolated inspection, before linking.
  No measurements, repair or raw diagnostic sent; resource category only.

Both accepted C sources unchanged. Single export, no imports, v3, no syscalls
or FP control changes in the callable. CPU 3, same seed, five processes × 13
thread CPU samples per batch, rotating accepted submissions. Separate three
cold/warm process pairs, strace and RSS per mode. Each accepted source and
the operator replay matched all 56 regions with zero JIT median losses.
`*-regions.tsv` include ranges. Unpaired numbers are not rankings.

| Entry | text / allocated other B | mixed batch ns | mixed warm/cold µs | mixed ELF B | 900 digits × 256 ns |
|---|---:|---:|---:|---:|---:|
| Operator |1601 / 216|18654|124/191|14928|109715|
| Claude |7347 / 11080|4608|99/149|31792|14807|
| Codex |5847 / 2928|4879|91/125|22136|246492|

Mixed peak 196608 B, three strace calls each; precision=900 four calls each.
Only each accepted lane's own source, disassembly, callable and numeric process
metrics go into its revision. No ranks or other submissions.
