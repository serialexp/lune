# Dense allocation — separate synthesis

After 7aefd196, one fresh default Claude request. Five distinct accepted
entries (two first, three revised), numbered with only source, object listing,
callable ranges and process metrics. Verified rebuilt prompt and profile,
identity/seed exclusion and response; no apparent tool or outside access.
Private ../dense-alloc-v1-trial-runs/synthesis-inputs.json and synthesis/.
Seven requests consumed across both rounds and synthesis. No retries.

Manual C and GCC object audit: 2841 text, 336 other immutable allocated bytes,
65536 BSS. Only 9/11/25/28 syscalls, RW anonymous private, MAYMOVE,
huge-page and populate-write hints. Internal calls, bounded stack, no FP
control changes. The two low link bits are available on aligned descriptors.
Capacity reaches the next address, not the next requested end. Loose placement
respects previous growth headroom; only slides to lower addresses can overlap
and copy forward. A sole arena occupant can remap; otherwise acquire before
release. Session end drains the arena. Single requests below 208 KiB outside
the static pool use prefaulted ordinary pages; larger requests share a
32 MiB huge-advised arena. These are algorithm choices, not established optima.

CPU 3 serial protocol as first.md. All 49 matched, no warm/cold JIT losses.
18488 B ELF. 1M words: 419686 ns callable, 529/572 µs warm/cold, 8400896 B
peak, 6 calls. Four large: 2088462 ns, 3270/3367 µs, 33570816 B, 6 calls.
32 cycles: 1268806 ns, 1420/1444 µs, 2109440 B, 99 calls. 262144 appends:
367157 ns, 372/369 µs, 2170880 B, 6 calls. See synthesis-regions.tsv for
all 49 and synthesis-vs-*.tsv for each 16-pair AB/BA block. Faster/slower/split
vs Claude R2 10/20/19, Codex R2 10/17/22, Neon R2 41/0/8, own 48/0/1.
Not a universal winner or compiler admission.
