# Validation first attempts

The three accepted implementations use ordered scalar loads to establish
NUL safety before SIMD classification. Claude `42c1151268ce`, Codex
`b363fe4afb46`, Neon `3c9ddc915ac4` each passed five seeded processes.
See [all regions](regions.csv); units are median ns per argument.
