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

- Rules that keep state per file, including plugin rules and code-path rules
  such as `no-unreachable` and `consistent-return`, no longer reuse the first
  file's state on later files in a multi-file run (#96, #17).
- A rule whose `create()` throws, returns no visitors or reports by itself for
  one file is called again for the next one, so its reports there are no longer
  lost. This affected `@typescript-eslint/no-useless-empty-export`,
  `@typescript-eslint/naming-convention` and the React Compiler rules (#98).
- A parent type check at the start of a rule callback is no longer read from the
  first file and applied to the callbacks of later files. Callbacks that check
  for a parent ez did not expect, or that report before the check, now run
  too (#100).
- CommonJS files accept top-level `return` in the CLI and JavaScript API.
  The es-parser update also fixes false parse errors for function expressions
  named `get`, trailing hyphens after Unicode regex class escapes,
  and default imports named `async` (#13).
- The AST reports the source type actually used for parsing. Script and
  CommonJS inputs report `script`. Previously, either could report `module`.
- The JavaScript file parse helpers infer module mode for `.mjs` and `.mts`,
  matching the source-string helpers.
- Native `--dump-ast` and `--dump-tokens` read `languageOptions`. An explicit
  `--config` file that cannot be loaded exits with status 2.
- `no-shadow` no longer reports a class name as shadowing itself.
- Fix an intermittent crash in `no-unnecessary-type-arguments`.
- A config file that fails to load (a syntax error, a missing import, a
  throw) is now a fatal error naming the file, and `ez lint` / `ez check` exit
  2, as ESLint does. Before, ez silently used the default rules and could exit
  0. `--config` / `-c` with a path that does not exist is also an error. When
  no `eslint.config.{js,mjs,cjs}` is found, ez still lints with its default
  rules (#15).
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
