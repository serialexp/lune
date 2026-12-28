# Unicode Character Database 16.0.0 (vendored subset)

`UnicodeData.txt` and `CaseFolding.txt` from the Unicode 16.0.0 release,
vendored so the build is fully offline and reproducible (Rule Z-4 spirit: no
network in the build).

- **Source (`UnicodeData.txt`):** <https://www.unicode.org/Public/16.0.0/ucd/UnicodeData.txt>
- **Released:** 2024-09-10 (Unicode 16.0.0)
- **sha256:** `ff58e5823bd095166564a006e47d111130813dcf8bf234ef79fa51a870edb48f`

- **Source (`CaseFolding.txt`):** <https://www.unicode.org/Public/16.0.0/ucd/CaseFolding.txt>
- **Released:** 2024-09-10 (Unicode 16.0.0)
- **sha256:** `6f1f9c588eb4a5c718d9e8f93b782685e5c7fec872cf05e8e6878053599e09bb`

## What uses it

`tools/gen_unicode_case.mah` reads:

- `UnicodeData.txt` fields 12 (Simple_Uppercase_Mapping) and 13
  (Simple_Lowercase_Mapping) for `string.upper`/`string.lower` (design doc 06,
  S-C);
- `CaseFolding.txt` statuses `C` (common) and `S` (simple) for regex `(?i)`
  simple case folding and character-class closure (design doc 96, §1.5).

It generates `src/gen/unicode_case.zig`. Regenerate with `just gen-unicode`.

## Bumping the Unicode version

This is a **determinism gate** (doc 06): the active version is recorded as the
`unicode_version` session effect, so old replays keep reproducing under their
recorded version. To pin a newer version: vendor that release's
`UnicodeData.txt` and `CaseFolding.txt` under `vendor/ucd/<version>/`, update
the `just gen-unicode` recipe's `--version` / `--ucd` / `--case-folding` args,
regenerate, and review. Bump rarely — case mapping and simple case folding are
stability-policy-protected and append-mostly.
