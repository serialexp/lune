#!/usr/bin/env python3
"""JIT board: per-program instruction/cycle counts, native code size, stack
traffic and exit-snapshot census under `--jit-native` (doc 89 Phase 0).

    tools/jit_board.py --out base.tsv                 # measure the corpus
    tools/jit_board.py --out new.tsv --filter scimark # a subset
    tools/jit_board.py --compare base.tsv new.tsv     # per-row deltas + geomean
    tools/jit_board.py --out off.tsv --flag=--jit-no-committed-exits  # a switch off

Columns (one row per @bench program, discovered through bench/run.py):

    instr     min instructions:u over --reps runs (load-independent)
    cycles    min cycles:u over the same runs (trust only on a quiet machine)
    code      total bytes of native code (`--dump-native` "compiled, N bytes")
    traces    traces compiled natively
    rsp_ops   instructions with an `rsp`-based memory operand (objdump of the
              `--dump-native` hex): spill/reload traffic, the proxy for
              register pressure (doc 89 B2)
    snap_b    exit snapshot bytes (`--jit-counters` "exit snapshots: bytes=")
    attach    exits attachable today (`exit attach: attachable=`)
    refused   the census of refused exits, `reason:n,...` (`none` if none)
    compile_kc  TSC kilocycles spent in native compiles, from one `--jit-counters`
              run ("native compiles: ... cycles:"); 0 off x86-64. Compile
              time is wall-clock-like, so compare it on a quiet machine
              (doc 89 §8's 10% budget on the largest traces)
    in_place  carried slots updated in their homes over all carried slots,
              `n/m`, both deopt modes summed (`--jit-counters` "in-place ...")
    kept_by   why the rest copy at the back edge, `reason:n,...` (`none`)
    committed traces on doc 89's committed contract over all traces, `n/m`
              (`--jit-counters` "committed: traces="; `-` with the switch off)
    c_refused why the rest are not, `reason:n,...` (`none`)

Instructions are the number that gates (doc 89 §8); cycles are recorded for
context. The census columns come from `--jit-counters`, not `--jit-stats`:
coverage turns entry patching off, so a `--jit-stats` run can record other
traces than the timed runs. Runs from each program's own directory, like run.py and hashgate.
Assumes a ReleaseFast binary: `just release` first (or pass --mahina).
"""

import argparse
import importlib.util
import math
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_MAHINA = os.path.join(ROOT, "zig-out", "bin", "mahina")
COLUMNS = ["name", "instr", "cycles", "code", "traces", "rsp_ops", "snap_b", "attach", "refused", "compile_kc", "in_place", "kept_by", "committed", "c_refused"]

COMPILED_RE = re.compile(r"^trace #\d+: compiled, (\d+) bytes of x86-64", re.MULTILINE)
HEX_RE = re.compile(r"^  [0-9a-f]{4,}: ((?:[0-9a-f]{2} ?)+)$")
RSP_MEM_RE = re.compile(r"\(%rsp\)|\(%rsp,")
SNAP_RE = re.compile(r"exit snapshots:\s+traces=\d+ snaps=\d+ slots=\d+ bytes=(\d+)")
ATTACH_RE = re.compile(r"exit attach:\s+attachable=(\d+) .*?refused: (.*)$", re.MULTILINE)
COMPILE_RE = re.compile(r"native compiles:\s+\d+ \(bails: \d+; cycles: (\d+)\)")
IN_PLACE_RE = re.compile(r"in-place (?:ordinary|committed):\s+(\d+)/(\d+); kept by: (.*)$", re.MULTILINE)
COMMITTED_RE = re.compile(r"committed:\s+traces=(\d+)/(\d+) .*?; refused: (.*)$", re.MULTILINE)


def in_place_census(stats):
    """Sum the per-mode in-place lines into (`n/m`, `reason:n,...`)."""
    done, carried, kept = 0, 0, {}
    for n, m, reasons in IN_PLACE_RE.findall(stats):
        done, carried = done + int(n), carried + int(m)
        for part in reasons.split():
            if part == "none":
                continue
            key, val = part.split("=")
            kept[key] = kept.get(key, 0) + int(val)
    kept_by = ",".join(f"{k}:{v}" for k, v in sorted(kept.items())) or "none"
    return f"{done}/{carried}", kept_by


def _load_bench_runner():
    path = os.path.join(ROOT, "bench", "run.py")
    spec = importlib.util.spec_from_file_location("bench_run", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def perf_counts(mahina, bench, flags):
    cmd = ["perf", "stat", "-x", ",", "-e", "instructions:u,cycles:u",
           mahina, *flags, bench.path, *bench.argv]
    proc = subprocess.run(cmd, capture_output=True, cwd=os.path.dirname(bench.path))
    if proc.returncode != 0:
        raise RuntimeError(f"{bench.name}: rc={proc.returncode}: {proc.stderr.decode()[-400:]}")
    counts = {}
    for line in proc.stderr.decode().splitlines():
        parts = line.split(",")
        if len(parts) > 2 and parts[2].startswith(("instructions", "cycles")):
            counts[parts[2].split(":")[0]] = int(parts[0])
    return counts["instructions"], counts["cycles"]


def run_text(mahina, bench, flags):
    cmd = [mahina, *flags, bench.path, *bench.argv]
    proc = subprocess.run(cmd, capture_output=True, cwd=os.path.dirname(bench.path))
    return proc.stdout.decode("utf-8", "replace") + proc.stderr.decode("utf-8", "replace")


def native_bytes(dump):
    """The code bytes of every compiled trace in a `--dump-native` listing."""
    out = bytearray()
    for line in dump.splitlines():
        m = HEX_RE.match(line)
        if m:
            out.extend(bytes.fromhex(m.group(1).replace(" ", "")))
    return bytes(out)


def rsp_operand_count(code):
    """Instructions with an rsp-based memory operand, by objdump. Trace
    bodies carry inline data (constant pools), so a few decoded 'instructions'
    are data; the count is a comparative proxy, which is all it is used for."""
    if not code:
        return 0
    with tempfile.NamedTemporaryFile(suffix=".bin") as fh:
        fh.write(code)
        fh.flush()
        dis = subprocess.run(["objdump", "-D", "-b", "binary", "-m", "i386:x86-64", fh.name],
                             capture_output=True, check=True).stdout.decode("utf-8", "replace")
    return sum(1 for line in dis.splitlines() if RSP_MEM_RE.search(line))


def measure(mahina, bench, reps, extra):
    base = ["--jit-native", *extra]
    instr, cycles = None, None
    for _ in range(reps):
        i, c = perf_counts(mahina, bench, base)
        instr = i if instr is None else min(instr, i)
        cycles = c if cycles is None else min(cycles, c)
    dump = run_text(mahina, bench, [*base, "--dump-native"])
    sizes = [int(n) for n in COMPILED_RE.findall(dump)]
    rsp_ops = rsp_operand_count(native_bytes(dump))
    stats = run_text(mahina, bench, [*base, "--jit-counters"])
    snap = SNAP_RE.search(stats)
    att = ATTACH_RE.search(stats)
    comp = COMPILE_RE.search(stats)
    refused = "none"
    if att and att.group(2).strip() != "none":
        refused = ",".join(p.replace("=", ":") for p in att.group(2).split())
    in_place, kept_by = in_place_census(stats)
    com = COMMITTED_RE.search(stats)
    c_refused = "-"
    if com:
        c_refused = ",".join(p.replace("=", ":") for p in com.group(3).split())
    return {
        "name": bench.name, "instr": instr, "cycles": cycles,
        "code": sum(sizes), "traces": len(sizes), "rsp_ops": rsp_ops,
        "snap_b": int(snap.group(1)) if snap else 0,
        "attach": int(att.group(1)) if att else 0, "refused": refused,
        "compile_kc": int(comp.group(1)) // 1000 if comp else 0,
        "in_place": in_place, "kept_by": kept_by,
        "committed": f"{com.group(1)}/{com.group(2)}" if com else "-",
        "c_refused": c_refused,
    }


def write_tsv(path, rows):
    with open(path, "w") as fh:
        fh.write("\t".join(COLUMNS) + "\n")
        for r in rows:
            fh.write("\t".join(str(r[c]) for c in COLUMNS) + "\n")


def read_tsv(path):
    rows = {}
    with open(path) as fh:
        header = fh.readline().rstrip("\n").split("\t")
        for line in fh:
            vals = dict(zip(header, line.rstrip("\n").split("\t")))
            rows[vals["name"]] = vals
    return rows


def pct(a, b):
    return (b - a) / a * 100.0 if a else 0.0


def compile_delta(b, w):
    """The compile-time delta, or n/a when a board predates the column."""
    if "compile_kc" not in b or "compile_kc" not in w:
        return "n/a"
    return f"{pct(int(b['compile_kc']), int(w['compile_kc'])):+.1f}"


def compare(base_path, new_path):
    base, new = read_tsv(base_path), read_tsv(new_path)
    names = [n for n in base if n in new]
    logs = []
    print(f"{'program':<24} {'instr%':>8} {'cycles%':>8} {'code%':>7} {'rsp_ops':>9} {'snap_b%':>8} {'compile%':>9}")
    for n in names:
        b, w = base[n], new[n]
        di = pct(int(b["instr"]), int(w["instr"]))
        logs.append(math.log(int(w["instr"]) / int(b["instr"])))
        print(f"{n:<24} {di:>+8.2f} {pct(int(b['cycles']), int(w['cycles'])):>+8.2f} "
              f"{pct(int(b['code']), int(w['code'])):>+7.1f} "
              f"{int(w['rsp_ops']) - int(b['rsp_ops']):>+9d} "
              f"{pct(int(b['snap_b']), int(w['snap_b'])):>+8.1f} {compile_delta(b, w):>9}")
    for n in base:
        if n not in new:
            print(f"{n:<24} missing from {new_path}")
    if logs:
        print(f"\ngeomean instructions: {(math.exp(sum(logs) / len(logs)) - 1) * 100:+.3f}% over {len(logs)} rows")


def main():
    ap = argparse.ArgumentParser(description="mahina JIT board (doc 89 Phase 0)")
    ap.add_argument("--out", help="write the board TSV here")
    ap.add_argument("--compare", nargs=2, metavar=("BASE", "NEW"), help="diff two boards")
    ap.add_argument("--filter", default="")
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--mahina", default=os.environ.get("MAHINA", DEFAULT_MAHINA))
    ap.add_argument("--flag", action="append", default=[],
                    help="extra mahina flag for every run (repeatable), e.g. --flag=--jit-no-committed-exits")
    args = ap.parse_args()
    if args.compare:
        compare(*args.compare)
        return 0
    if not args.out:
        ap.error("--out or --compare is required")
    mahina = os.path.abspath(args.mahina)
    br = _load_bench_runner()
    rows = []
    for bench in br.discover(args.filter, 1.0):
        row = measure(mahina, bench, args.reps, args.flag)
        print(f"{row['name']:<24} instr={row['instr']:>14,} code={row['code']:>7} "
              f"traces={row['traces']:>3} rsp_ops={row['rsp_ops']:>5} refused={row['refused']} "
              f"in_place={row['in_place']} kept_by={row['kept_by']}",
              flush=True)
        rows.append(row)
    write_tsv(args.out, rows)
    print(f"wrote {len(rows)} rows to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
