# Changelog

## Unreleased

### First release

First release, to be tagged 0.1.0 (the tag does not exist yet). It contains:

- A JavaScript, TypeScript, JSX and TSX parser with scope and reference
  analysis.
- A native `ez` CLI that dumps tokens or the AST and lints with built-in rules.
- A Node-API module and `bin/ez.js` that lint with ESLint flat configs and
  plugin rules, with `--fix` and an LSP server.
- The README now says what works, what does not, how to build and use ez, and
  security notes.

### Changes

- `lintSource` no longer hangs when native and JS rules run together (for
  example with every core rule on): the native lint wrote into the buffer
  backing the parsed AST and broke its parent links (#36). `parseSourceLean`
  had the same problem. Both now use a second kept buffer, so up to two 64 MB
  buffers can stay resident instead of one.
- The native CLI honors `--format=json` with `--lint`: it prints one JSON
  array of diagnostics (`file`, `line`, `column`, `severity`, `rule`,
  `message`) for a single file or a directory, with no summary line (#48). The
  README documents the fields. The shape differs from the JS CLI's `--json`
  output, a per-file `{file, diagnostics}` array with numeric severities.
- Comment and README touch-ups from the #44 review: the README says how to build
  and run the JS unit tests from the repo root (#45).
- `EZ_SOURCE_TOO_LARGE` errors carry `neededBytes`, and a capped retry whose
  scratch block could not be reserved reports the size it measured instead of 0;
  `maxBufferBytes: Infinity` is documented as 2 GiB; a test checks the native
  failure codes without a stubbed binding (#43).
