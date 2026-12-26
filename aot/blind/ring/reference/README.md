# Ring operator reference (private, before blind submissions)

`entry.zig` implements the checksum of unchanged [`bench/loop_ring.lua`](../../../../bench/loop_ring.lua) as a Linux x86-64 System V `ring(u32 n, u32 t) -> u32` function. Both arguments vary at run time: `0 <= n <= 1_000_000`, `1 <= t <= 4096`. Only the returned checksum is observable. There is no validation outside the specified domain, no precomputed answer for any `(n,t)`, and no allocation, I/O, persistent mutable state, or initialization outside the call. Timing is for Bart's judge; no speed or optimality claim is made here.

## Algebra
Let `S[k]` be `sum(data) + weigh(data)` *before* write `k`, and `C[k]` the checksum after `k` rounds. Then `C[k] = 31*C[k-1] + S[k] (mod M)` with `C[0]=0`. Work with `H[k] = 30*C[k] + S[k]` instead:

```
D[k]   = S[k+1] - S[k]
H[k+1] = 31*(H[k] + D[k]) (mod M)
C[n]   = (H[n] - S[n]) * inv(30) (mod M)
```

Only writes strictly before `n` matter. Define `f(p)=p mod 13` and zero-based slot `j=k mod t`, weighted by `j+2`. Through the transient, for `1 <= k < t` the delta is `(k+2)*(f(k)-f(k+1))`. Extend the formula with the virtual delta `D[0]=-2`; choose `S[0]=H[0]=S[1]+2` to cancel it. This is an endpoint convention, not a change to the real write order. It yields `H[1]=31*S[1]` and subsequent transient endpoints through `n=t`.

For all subsequent blocks start at `k=b*t`, `b>=1`. With `l=k-b*t`, the block delta is `(l+2)*(f(b*t+l)-f((b-1)*t+l))`. There is just one mismatch: slot zero still contains `1` before write `t`, while the steady formula assumes `0`. For the steady calculation only, subtract `2` from `S[t]` and `H[t]`. Its delta at `t` then exceeds the true delta by `2`, so both endpoint values agree with the true ones from `t+1` onward. Calls with `n=t` take the transient path.

### Periodic geometric sums, with affine weights

For a single stream `(l+2)*f(p+l)`, write `G(l,p)=(l+2)*U[p]+V[p]`. The required recurrence is `G(l+1,p+1)=31*(G(l,p)+(l+2)*f(p))`. Equating coefficients gives

```
U[p+1] = 31*(U[p]+f(p))
V[p+1] = 31*V[p]-U[p+1]
```

Both sequences are periodic in `p`. Advancing the first recurrence by 13 gives `31^13*U[0]+K`, so `U[0]=K/(1-31^13)` modulo `M`. The second uses the same geometric denominator after `U` is fixed. A difference of two `G` endpoints plus a multiple of `31^l` is the solution for a difference of streams. The transient uses channels `p=l mod 13` and `q=(l+1) mod 13`; the initial multiple is `S[1]+2-G(0,0)+G(0,1)`.

For the steady blocks let `d=t mod 13`, `p_b=b*d mod 13`, `P_b(l)=G(l,p_b+l)-G(l,p_{b-1}+l)`, `A=31^t`, and write `H[b*t+l]=P_b(l)+31^l*W_b`. The end of one block matches the next except for advancing the affine weight by `t`. Therefore

```
W_(b+1) = A*W_b + t*(U[p_(b+1)] - U[p_b])
h_(b+1) = A*h_b + (U[p_(b+1)] - U[p_b])
W_b     = t*h_b + A^(b-1)*seed
```

Use `h_(b+13)=h_b`, solving for `h_0` with geometric denominator `1-A^13`. The source checks the denominators and period closure when generating the coefficients. `seed=W_1-t*h_1` absorbs the entire transient and its slot-zero correction. For `n=b*t+l>t` the homogeneous term is `31^(n-t)*seed`. If `d=0`, all steady deltas vanish and no block replay is needed.

### The non-geometric endpoint

For `S[n]`, use the same endpoint algebra at base 1, on centered values `f(p)-6`. They sum to zero over a period, so `U` can be periodic. Choose its additive constant to give `U` mean zero (`U[0]=14`), which makes `V` periodic too. These coefficients are signed integers, not residues. Let `R(l,p)=(l+2)*U[p]+V[p]` for this ordinary sum; the contribution of the mean 6 to any whole array is `B=3*t*(t+3)`. Thus:

* Real initial sum: `S[1]=B+R(t,t+1)-R(0,1)`.
* Transient endpoint: `S[n]=S[1]+2+R(n,n)-R(n,n+1)-R(0,0)+R(0,1)`.
* Steady endpoint (`n>t`): `S[n]=B+t*U[p_b]+R(l,p_b+l)-R(l,p_(b-1)+l)`. The starting sum before the prefix is the previous complete block's stream, and the prefix replaces the old stream by the new one. All phase indices are modulo 13.

## Cost and scope

The entry uses fixed work plus at most four block-recurrence steps, independent of `n` and `t`. Three radix slices for `31^e` cover all valid exponents with at most two modular multiplies. The compile-time table stores one transient seed and three block coefficients (phases 0, 4, 8) per nonaligned length, and just a seed per aligned length: it trades at most four replay steps for staying below the static cap without depending on a board-input distribution. All tables are algebraic coefficients; no element contains a sampled checksum. Signed intermediates fit in `i64` (powers and seeds are below `M`, phase differences below `M`, and affine weights at most `4098`). There is no heap or stack array. The emitted `.rodata` is 65,336 bytes, including the power and phase tables. There are no writable data sections; even including the 104-byte `.eh_frame`, the read-only data fits in 64 KiB.
## Coefficient regeneration

The large table is materialized as Zig literals in `entry.zig`: evaluating
`generateCoefficients()` during every production compile exceeds the isolated
compiler's 512 MiB address-space limit. The generator is retained in the same
file, is not called by `ring`, and does not enter the object. For an offline
reproduction, make a temporary Zig file containing the part of `entry.zig`
before `// BEGIN GENERATED COEFFICIENTS`, followed by this driver:

```zig
extern "c" fn printf(fmt: [*:0]const u8, ...) c_int;

const output = generateCoefficients();

pub fn main() void {
    _ = printf("const coefficients: Tables = .{\n    .full = .{\n");
    for (&output.full) |*c| {
        _ = printf("        .{ .seed = %u, .h = .{ %u, %u, %u } },\n", c.seed, c.h[0], c.h[1], c.h[2]);
    }
    _ = printf("    },\n    .aligned = .{\n");
    for (&output.aligned) |*seed| _ = printf("        %u,\n", seed.*);
    _ = printf("    },\n};\n");
}
```

Run it outside the judge with `zig run -O ReleaseFast -fllvm -lc <temporary-file>`.
The generator output was compared byte-for-byte with the literals in `entry.zig`.

## Local verification

* Zig 0.17.0, `build-obj -j1 -O ReleaseFast -mcpu=x86_64_v3 -fllvm
  -fno-compiler-rt -fno-ubsan-rt -fno-lld -fno-stack-protector -fstrip`.
  `nm` found only `ring` as a global definition and no undefined symbols.
  Disassembly shows a leaf with six pushes and its deepest spill 104 bytes
  below entry `rsp` (including red-zone use).
* A temporary Zig test in `.zig-cache/ring-reference/literal.zig` linked that
  object via `zig test -O ReleaseFast -mcpu=x86_64_v3 -fllvm <test> <object>`.
  It checked literal loops for every length with dense short prefixes, longer
  runs across block phases and power boundaries on selected lengths, and
  tier-0 answers for seven pairs including both board rows. A separate
  incremental-array oracle checked every length at the transient crossover,
  the radix-power crossover, a seeded point, and `n=1_000_000`.
* The `ring-v1` isolated judge also completed with seed `1234`; its output
  remains a local validation report, not a blind submission or a ranking.
