# Native text leaf bounds

These are operation bounds, not full-program speed claims. Inputs are the
packet ABIs, not a particular set of CLI strings. Linux x86-64-v3, ordinary
loads/stores up to 32 bytes, no implicit string operations, gather, masked
fault-suppression or reads beyond the supplied extent. Count dynamic work,
not encoded bytes. Each callable image also needs a return.

## NUL-terminated arguments

For both validation and parsing there is **no input length**. Consider a
valid string of n ASCII digits. At every offset j through n the prefix
already examined is consistent with a NUL at j. The first load extending
that prefix cannot touch j+1: there is a legal input ending at j. Inductively
at least n+1 loads are necessary, even though after validation a second pass
can read whole vectors. Changing a skipped digit to 0xff would make the
string invalid; changing the terminator to a digit may change the result or
require a later validity check. The empty and early-invalid cases need not
examine the tail. This is a **worst-case** lower bound, not a bound on
throughput or the number of conditional branches. An address dependent on
the previous byte can revisit the terminator instead of branching.

Within a scalar scan grammar that reads a byte and either branches on NUL
or predicates the next address by subtracting the previous zero flag, n+1
loads are sufficient. With b bytes per group, checking the last byte by a
branch, ceil((n+1)/b) groups are necessary; making b arbitrarily large is
not free because dependencies lengthen and code grows. Validation must
also distinguish the four restricted second-byte ranges E0, ED, F0, F4
and reject surrogates and truncation. Parsing must return the disposition
as well as payload: `0`, `0.0` and invalid text cannot be merged. An
integer parse with leading `0x` may discard earlier digits modulo 2^64;
a decimal overflow cannot be discarded. A decimal rounding midpoint plus a
nonzero final digit forces inspecting the entire tail even when a prefix
already determines the approximate value.

## Signed decimal

With d natural bytes including sign and L=max(d,width), arbitrary old
contents force at least ceil(L/32) stores. Unlike the float packets **no
surplus bytes may be written**. In the unaligned store grammar with widths
1, 2, 4, 8, 16 and 32, that floor is tight for L>=32: tile forward with
32-byte writes and overlap the final store ending exactly at the boundary.
For L<32 a power of two takes one store, otherwise two equal stores of size
2^floor(log2 L), starting at opposite ends, are necessary and sufficient.
This bound assumes all store data already available and says nothing about
whether loading and assembling those vectors is profitable. A direct table
of k zero-padded ASCII digits takes k*10^k bytes; under 65536 bytes k<=4.
In that grammar a 19-digit magnitude needs at least five lookups vs ten
for pairs. An independent split into four quotients and five remainders
can avoid a serial divide recurrence. SIMD arithmetic and head/tail tables
are outside this grammar. Separate short and wide cases remain essential.

## Binary64 formatting

Both contracts permit up to 32 bytes to be written regardless of actual
length. One 32-byte store plus returning length is a weak floor; the signed
decimal exact-write bound does **not** apply. There are 2^64 inputs and a
65536-byte table budget. Direct full-input lookup is impossible even at one
bit per input. In a split-by-exponent grammar a 128-bit multiplier per
finite normal exponent costs 32736 bytes. Enumerating 17 precision choices
independently per exponent would cost 556512 bytes. Sharing powers and
selecting scale arithmetically is necessary within this grammar. A shortest
algorithm must distinguish the asymmetric lower midpoint at normal powers
of two, e.g. 1.0, and include midpoint endpoints exactly for even mantissas.
For general format, 1.25 at two digits rounds to 1.2, and rounding 9.99
at one digit changes the choice to scientific. A shortest-text intermediate
is not a proof for fixed precision; the omitted binary tail can decide a tie.

The preceding bounds exclude global optimality claims. Timed candidates,
including failed assumptions and separate regions, live with their packets.
