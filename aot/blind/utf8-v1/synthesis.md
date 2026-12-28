# Validation synthesis

`9882bab04b24` passed but lost mixed inputs (8575.13 ns vs Claude R2
4972.75) and short ASCII (9.38 vs Neon R1 and Codex R2 at 5.03).
[All 18 regions](regions.csv). The compact operator scalar leaf is still
competitive for short ASCII, not for long or multibyte arguments.
