# Argument conversion synthesis

`30361a56fd66` passed. The private mixed row fell to 6616.75 ns from
7267.34 for Codex R1, exponents to 10.31 from 11.91. Signed edges were
slower at 7.81 vs 7.53. Rounding tied Claude R1. [All regions](regions.csv).
The 64-byte block checks establish a nonzero prefix before vector loads;
a bounded exact comparison disambiguates midpoint candidates.
