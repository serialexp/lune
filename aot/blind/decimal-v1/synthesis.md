# Signed decimal synthesis

`e24b3c49385b` passed but the large tables did not improve the reference
across regions. [All regions](regions.csv). Claude R2 leads full range
(3.45 ns plain, 3.37 ns at width eight) but Claude R1 leads short unpadded
values among these entries (1.96 ns), and the operator pair leaf measured
1.88 ns in the pre-invitation block. Do not pool the two regimes.
