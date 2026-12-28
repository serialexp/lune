# Shared `mahina.toml` manifest test corpus

This directory holds the canonical set of accepted and refused `mahina.toml`
files shared between mahina (Zig: `tests/manifest_corpus_test.zig`) and gothab
(Rust: `gothab-packages`). Copy this whole directory unchanged to keep both
implementations in lockstep (doc 92 §3).

## Layout

- `index.json` — machine-readable list of test cases.
- `valid/` — manifests that are valid in at least one mode (`project` or
  `installed_package`). Every file accepted in any mode is also valid standard
  TOML 1.0 with the exact same meaning.
- `invalid/` — manifests refused by the reader. Files with `"encoding": "hex"`
  (such as `invalid/12_bad_utf8.hex`) store raw hex bytes so invalid UTF-8
  survives editors and VCS tooling intact.

## `index.json` schema

```json
{
  "version": 1,
  "cases": [
    {
      "file": "valid/02_full_project.toml",
      "mode": "project",
      "expect": "ok",
      "expected": {
        "package": {
          "name": "serialexp/strings",
          "version": "1.2.0",
          "mahina": "0.2.0",
          "description": "Splitting, trimming and padding",
          "license": "MIT"
        },
        "dependencies": {
          "time": "std/time@1.0.0",
          "csv": "serialexp/csv@2.1.0",
          "util": "path:../util"
        },
        "registries": {
          "acme": "https://git.acme.dev"
        },
        "native": ["csv"]
      }
    },
    {
      "file": "invalid/10_repeated_table_header.toml",
      "mode": "project",
      "expect": "error",
      "line": 5,
      "reason": "repeated table header"
    }
  ]
}
```

- `mode`: `"project"` or `"installed_package"`.
- `expect`: `"ok"` or `"error"`.
- For `"ok"`, `expected` gives the normalised semantic values (versions
  normalised so `X.Y` becomes `X.Y.0`). Omitted sections default to empty/null.
- For `"error"`, `line` is the 1-based line number of the fault, and `reason`
  describes which rule is tested (exact error message wording is not pinned).
- Every file under `valid/` and `invalid/` must be referenced by at least one
  entry in `index.json`.
