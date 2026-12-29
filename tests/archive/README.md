# Shared Mahina Archive Fixtures

Verbatim copy of gothab's shared `.tar.gz` archive corpus
(`gothab/crates/gothab-packages/tests/fixtures/mahina/archives/`), tested by
`tests/archive_corpus_test.zig` against `src/pkg/archive.zig` so both the
registry and the mahina client enforce identical archive rules (doc 92 §7/§9,
gothab `docs/design/mahina-registry.md` "The archive").

- `accepted/*.tar.gz` — valid plain-ustar `.tar.gz` package archives.
- `refused/*.tar.gz` — invalid archives (structural, header, path, and
  smuggling cases) that both sides must refuse.
