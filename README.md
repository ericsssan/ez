# Ez

A JavaScript/TypeScript parser and linter written in Zig, with a Node.js runner
that runs ESLint plugin rules on ez's AST.

## What it does today

- Parses JavaScript, TypeScript, JSX and TSX
  (`.js .mjs .cjs .jsx .ts .mts .cts .tsx`) and builds a scope tree with symbol and reference tracking.
- `zig-out/bin/ez` is a standalone native CLI: it prints tokens
  (`--dump-tokens`) or the AST (the default), and with `--lint` runs ez's
  built-in rules, walking directories and linting files in parallel.
- `ez.node` (a Node-API module) and `bin/ez.js` lint through ESLint flat
  configs (`eslint.config.js`, `.mjs`, `.cjs`), run rules from ESLint plugins
  loaded from `node_modules`, and apply autofixes with `--fix`.
- `ez lsp` starts a language server over stdio.
- Parser conformance against test262, the Babel parser fixtures and the
  TypeScript conformance cases is checked in CI; the expected results are in
  `tests/conformance/expected-parser.txt`.

## What it does not do

- `ez fmt`, `ez init` and `ez migrate` print "coming soon" and exit 1.
- `ez check` runs the same lint as `ez lint`; it does not check formatting or
  types yet.
- The parser accepts some invalid TypeScript that `tsc` rejects, and a few
  Babel and TypeScript cases are still failing or skipped (see
  `tests/conformance/expected-parser.txt`).
- Custom parsers set in an ESLint config are not used; ez parses every file
  itself.
- Legacy `.eslintrc.*` configs are not loaded by `bin/ez.js`; use a flat config.
  (The native CLI reads `ez.config.json`, or `.eslintrc.json` with
  `--eslint-compat`.)
- No prebuilt binaries: `js/package.json` remains private and requires a source
  build. The npm tarball includes in-package CLI entrypoints and runtime JS
  modules, but needs a matching native binding supplied manually (see below).
  Platform binary distribution is tracked in #32.
- CI builds and tests on Linux only; macOS is not run in CI. Windows is not tested.

## Build

Requires Zig 0.17 (0.17.0 and 0.17.1 are tested; Zig 0.18 development builds
fail in dependency build scripts) and, for the JS runner, Node.js
`^20.19.0 || ^22.13.0 || >=24`. Node.js is not tested in CI; CI tests the JS side with bun.

```sh
zig build            # zig-out/bin/ez and zig-out/lib/ez.node
zig build napi       # only ez.node
cd js && npm ci      # JS dependencies for bin/ez.js
```

The default build compiles the Node-API module with ReleaseFast and can use
more than 4 GB of memory.

For a local packed installation, build `ez.node` from the same checkout as the
JS package and for the target platform. The build leaves it at
`zig-out/lib/ez.node`; it does not copy it into `js/`. After installing the
tarball, copy that file to `<install-root>/node_modules/@ericsssan/ez/ez.node`.
Alternatively, stage it at `js/ez.node` before `cd js && npm pack`: the manifest
includes that file when present. The loader prefers the in-package binding and
retains the `zig-out/lib` fallback for source checkouts. An unstaged tarball
does not supply the native binding itself.

`scripts/test-npm-pack.cjs` packs and installs into a temporary directory, then
copies the freshly built binding into the installed package. It checks the CLI
version and a `no-debugger` lint diagnostic; it checks that the LSP entrypoint is
present in the tarball, but does not exercise the LSP server.

## Use

Native CLI:

```sh
zig-out/bin/ez --lint src/                  # built-in rules + ez.config.json
zig-out/bin/ez --lint --rule eqeqeq file.js # one rule
zig-out/bin/ez --dump-ast file.ts
```

As in ESLint, `.cjs` files are CommonJS and every other extension is a module,
unless the config sets `languageOptions.sourceType`. TypeScript files may use
`import` and `export` with any source type. TypeScript modules may also use
`with` and some other code only strict mode forbids, but `delete x`, and
`yield`, `let`, `static`, `implements` and `interface` as binding names, fail to
parse. TypeScript accepts `await` as a variable, parameter, function or `catch`
binding name and in object shorthand. An `await:` label still fails to parse
in a TypeScript module.

Run `zig-out/bin/ez --help` for all options.

### Which files are linted

In a directory, ez lints every file with one of the extensions above, also in
hidden directories, but skips `node_modules` and `.git` and does not follow
symbolic links. Like ESLint, it does not read `.gitignore`; to skip more files,
list them under `exclude` in `ez.config.json`. A pattern has to match the whole
path from the directory of the config, or from the working directory with
`--config`: `"dist/**"` skips only the `dist` at the top, `"**/dist/**"` skips
every directory whose name is or ends in `dist`, and `"dist"` skips nothing in it.
A skipped file that you name yourself is not linted either, and gets a warning.

As in ESLint, `node_modules` is judged from the folder of the nearest
`ez.config.json`, so a package in `node_modules` that has its own config is linted
when you name it or a file in it. This does not apply with `--config`, `--rule`,
`--no-config` or `--eslint-compat`, nor to `bin/ez.js`, which gives a warning for
such a file (exit 0) and exits 2 for such a folder.

The rest is the same for `bin/ez.js lint`, with and without `--fix`, except that
there you skip more files with an entry that has only `ignores` in
`eslint.config.js`, not with `exclude`. Its patterns work as in ESLint, so
`"**/dist/"` skips every `dist`. It reads `eslint.config.js`, `.mjs` or `.cjs` from
the working directory only, so the `ignores` of a config in another directory do
not apply unless you name that config with `--config`.

### Inline disables

Native lint reads two sets of comments, written as `//` or `/* */` except where
noted:

- `ez-disable` and `ez-enable` apply from the start of their own line.
  `ez-disable-next-line` covers the line after the one the comment ends on. Each
  takes one rule name, or none for all rules. A comma-separated list or a
  `-- reason` does not work, and there is no `ez-disable-line`.
- ESLint's `eslint-disable-line` and `eslint-disable-next-line`, and
  `eslint-disable` and `eslint-enable` in `/* */` only. These take a
  comma-separated list of rules and an optional `-- reason`.
- ESLint's `/* eslint rule: off */` (or `warn`, `error`) sets the severity of an
  enabled rule for the whole file. Rule options in the comment are ignored,
  except those of `no-unused-vars`. If ez cannot use one of those, the rule
  reports nothing in that file.

`ez-enable` does not undo `eslint-disable`, and `eslint-enable` does not undo
`ez-disable`.

The Node.js CLI reads both sets for reports from built-in rules, but finds the
comments with a separate source scanner, so results can differ from native
lint. The reports that `--ts-project` adds for `no-floating-promises` honor only
`ez-` comments written on one line.

Reports from JavaScript plugin rules go through a simpler filter, which reads
only `eslint-disable*` and `eslint-enable` comments. A block comment has to open
and close on one line, a `-- reason` is read as part of the rule list, so a
comment with one rule name or none stops matching, and
`/* eslint rule: off */` is not applied. That includes `no-unused-vars`, which the
Node.js API and `bin/ez.js` run as JavaScript: `ez-disable` comments and an
`eslint` comment have no effect on it there.

`zig-out/bin/ez --lint src/` prints one line per diagnostic, with ESLint's
message where ez has it and only the rule name where it does not. A message
shows control characters, line separators, `::`, `##`, text direction
characters, and zero-width spaces and joiners as escapes such as `\u202e`. The file path is
escaped in the same way.

```text
src/a.js:3:1: warning: Unexpected 'debugger' statement. (no-debugger)
src/b.ts:1:11: error(no-empty-interface)
```

`zig-out/bin/ez --lint --format=json src/` prints one JSON array with an object
per diagnostic, and no summary line:

```json
[
  {"file":"src/a.js","line":3,"column":1,"severity":"warning","rule":"no-debugger","message":"Unexpected 'debugger' statement."}
]
```

`severity` is `"warning"` or `"error"`. `line` and `column` are 1-based, and
`column` counts UTF-16 code units, as in ESLint and the JS CLI. `message` is
ESLint's text, or null for the rules and messages in
`scripts/native-message-exceptions.json`, such as those of typescript-eslint;
`line`, `column` and `rule` are null for file-level
errors such as an unreadable file, and for the warning about a file that is
skipped, which carry a `message`. Parse errors have
`line` and `column`, `rule` null, and a `message`. The exit code is the
same as for text output. This shape is not the JS CLI's `--json` output, which
is an array of `{file, diagnostics}` objects with numeric severities (1 warning,
2 error).

### no-unused-vars

Without a config, `zig-out/bin/ez --lint` warns about unused variables. The
native rule takes the options of ESLint's. An ignore pattern is a regular
expression with the `u` flag, without backreferences, `\p{…}`, inline flags,
control character escapes such as `\n`, escapes in group names or two groups of
one name. It can have up to 1000 bytes, 32 nested groups and numbers of six
digits. A name that is longer than 1024 bytes, or that takes too long to match,
counts as ignored.

### Unused exports in a closed project

Run `zig-out/bin/ez --unused-exports=project.json` to opt in to the native
`no-unused-exports` check. List every source module that can consume or expose
the internal modules, including tests and public entries:

```json
{
  "files": [
    { "path": "src/index.ts" },
    { "path": "src/helpers.ts", "internal": true }
  ]
}
```

Paths are relative to the manifest directory. Only files marked
`"internal": true` can produce findings. Use this project check with a closed
set of ES modules whose relative imports follow Ez's lexical project lookup
(exact paths, then source extensions and directory indexes). List each module
once under its canonical project path. Package, tsconfig, and symlink resolution
are outside this check's scope.

The check reports local default exports, simple exported variable, function,
and class declarations, and plain names in local export lists. Static named
imports and re-exports count as usage even if their bindings are never read.
Namespace imports and star re-exports conservatively count all exports from
their target as used. A project with a parse error, unresolved dependency,
dynamic import, or recognized unsupported module reference produces no findings.
A listed `.cjs` or `.cts` file, or any listed file containing JSX or a
TypeScript namespace, also suppresses findings for the entire project.
The command prints text diagnostics in path and source order and exits with
1 for findings, 0 when there are no findings (including suppression), and 2
for manifest or file-loading errors. It never edits source files.

The check runs uncached by default. To reuse its whole-project result across
invocations, pass an existing local cache directory writable only by trusted
users and processes. In CI, keep the cache directory outside untrusted checkouts.

```sh
cache_dir="$HOME/.cache/ez-unused-exports"
mkdir -p -m 700 "$cache_dir"
zig-out/bin/ez --unused-exports=project.json --unused-exports-cache="$cache_dir"
```

Ez reads every listed file on each run. The cached result is tied to the
normalized file paths, their entry or internal roles, their contents, and
the check's implementation version. Missing, invalid, or incompatible cache
entries trigger a fresh check. The directory holds one replaceable
`ez-unused-exports.cache` record. The checksum detects accidental corruption.
On a cache hit, Ez prints the stored lint diagnostics and derives the exit
status from whether the stored output is empty.

Node.js CLI (needs `zig build` and `npm ci` in `js/`):

```sh
node bin/ez.js lint src/
node bin/ez.js lint --fix src/
node bin/ez.js lint --config eslint.config.mjs --json src/
node bin/ez.js lsp
```

Diagnostics returned by `lintSource` and the Node CLI's `--json` output can
include a `suggestions` array. Each native suggestion includes a `messageId`,
a human-readable `desc`, and a `fix`. Primary fixes and native suggestion
fixes carry replacement `text` and a half-open `range` of UTF-16 offsets
into the original source, including any leading BOM.
`--fix` applies primary fixes and leaves suggestions unapplied.

To try the experimental Node checker, install `typescript@7.1.2` in the project
that owns the tsconfig, then run `node bin/ez.js lint --ts-project tsconfig.json src/`.
Ez reuses a single configured project to check TypeScript files for
`no-floating-promises`. It adds reports for supported standalone expressions
such as imported Promise-returning calls and retains native reports for cases
such as Promise arrays, calls through computed property names, and rejection
handlers passed through spread arguments. The pilot uses the rule's default
options and honors its configured severity, including `off`. It runs when the
rule is enabled, or at warning severity when no rules are configured.

Ez loads and runs TypeScript from the project that owns the tsconfig. Use the
flag with projects whose installed TypeScript dependencies you trust.
Project failures, unmappable expressions, and unresolved expression or
rejection-handler types exit with status 2. For example, the Ez and TypeScript
ranges of a parenthesized expression can differ. The flag requires Node.js
and is available for `lint` without `--fix`.

`bin/ez.js lint` exits 0 for clean or warning-only results, 1 for lint
errors and for files and directories that cannot be read, and 2 for invalid
input or run failures, including missing paths, directories in `node_modules`
or `.git`, bad configs, unknown configured rules, and invalid rule severities. Other
commands retain exit 1 for usage errors. Literal missing paths fail; unmatched
glob patterns currently select no files and succeed without diagnostics. The native `--lint` CLI exits 0 for clean or warning-only results,
1 for lint errors, files that do not parse, and files and directories that cannot be read,
and 2 for invalid input (unknown rules, missing paths, directories in `node_modules` or `.git`,
unreadable or invalid configs, and missing flag arguments).
`--config` cannot be combined with `--rule` or `--no-config`.

The native CLI does not skip a config, or a rule or preset in it, that it cannot
use. It exits 2, naming the file and the reason, when a config file
(`ez.config.json`, `.eslintrc.json` with `--eslint-compat`, or the `--config`
file) cannot be read or is not valid JSON, when a setting that ez reads has the
wrong shape or an invalid severity, when a rule or category name is mistyped,
and when, in an ez config, `no-unused-vars` has an option that ESLint rejects or
ez does not support.
For presets, that means an `eslint:` name other than `eslint:recommended` and
`eslint:all`, or, in `ez.config.json`, a name close to `recommended` or `strict`,
or `all` in another case or with one character added. A rule or preset that ez has
no native version of is a warning, and the run continues without it. ez knows the
rule names of ESLint, typescript-eslint, unicorn and promise, so any other name
without a plugin prefix is mistyped. It cannot check names with another plugin's
prefix, or of shareable configs, so those are only warned about.

`.eslintrc.json` may have comments and a byte order mark, as in ESLint. Only its
`extends` and `rules` are applied; `overrides` and the options of
`no-unused-vars` are warned about. The token and AST
dumps do not check rule, preset or category names.

`bin/ez.js` looks for `eslint.config.js`, `.mjs` or `.cjs` in the current
directory, or uses the file given with `--config`. A config file that fails to
load, or a `--config` path that does not exist, is a run failure (exit 2) with
the file named in the message. If no config file is found, ez lints with its
default rules; ESLint 9 exits 2 in that case instead.

CommonJS files allow top-level `return`. Set
`languageOptions.sourceType: "commonjs"` in the lint config. Among file
extensions, only `.cjs` defaults to CommonJS. Files with `sourceType: "script"`
can opt in with `languageOptions.parserOptions.ecmaFeatures.globalReturn: true`.
The native CLI reads the same settings from `ez.config.json` and, as ESLint
does, treats every extension but `.cjs` as a module by default. Only
`languageOptions.sourceType` sets the source type in config, and
`parserOptions.sourceType` is ignored. JavaScript parse helpers
take `sourceType` and `parserOptions.ecmaFeatures.globalReturn` directly in
their options. For `.cts`, select `commonjs` explicitly when you need
CommonJS parsing.

### Legacy TypeScript decorators

To parse legacy TypeScript syntax such as constructor parameter decorators,
set `languageOptions.parserOptions.experimentalDecorators: true` in an ESLint
flat config entry for the files that need it. The Node and Bun lint CLIs use
this setting. The JavaScript lint API accepts the same inline
`languageOptions` or top-level `parserOptions`. When calling the JavaScript
parse and native lint helpers directly, pass
`{ parserOptions: { experimentalDecorators: true } }` in their options.
The native Zig CLI accepts `--experimental-decorators` in lint and AST dump
modes.

Legacy decorator parsing is off by default. Set it explicitly in ez even
when `tsconfig.json` already enables it for TypeScript. The option controls
parser syntax only.

### Native Zig project graph

Build a `project_graph.Snapshot` with `project_graph.Snapshot.build(allocator, inputs)`.
Pass a slice of `project_graph.InputFile` values with project-relative paths
using `/` separators, in-memory JavaScript or TypeScript source bytes, and
optional `entry` flags. The snapshot owns a copy of the inputs. Release it
with `snapshot.deinit()`.

Each file in `snapshot.files` lists static relative ES imports (including
side-effect imports) and named, star, and namespace re-exports. Resolution
uses only the supplied files, trying the exact path, then JS/TS extensions,
then a directory index. A specifier ending in `/` or a `.` or `..` path
segment goes directly to the directory index. A resolved dependency points
to a file by its index in `snapshot.files`. That file's `incoming` list
records the reverse edge with the originating file and dependency indices.

The snapshot is a syntax-only graph built without filesystem discovery.
Package and tsconfig resolution, project-wide rules, and persistent caching
are separate from this API.

## Security notes

- Loading an ESLint config or plugin runs its JavaScript with your user's
  permissions. Only lint projects whose config and `node_modules` you trust.
- To analyze plugin rules, `js/rule-metadata.js` spawns `process.execPath`, or
  `bun` from `PATH`.
- `--fix` rewrites files in place.
- When parsing untrusted input through the JS API, lower `maxBufferBytes`
  (see below) to bound memory use.

## How it works

Ez serializes its AST into a flat `ArrayBuffer` that is shared directly with
Node.js, without JSON or copying. The JS side reads node tags, tokens and extra
data through typed array views on the same memory. See [DESIGN.md](DESIGN.md).

### Memory use of the JS API

The AST buffer takes a multiple of the source size: 25-35x for typical code, up
to ~250x for the densest code (short statements such as `x;` or `a+b;`
repeated). The first parse of a file gets 48x; when that is not enough, the
native side measures what the parse needs and the parse is retried once at that
size. Until the failed buffer is collected, one call can hold up to about 3x
`maxBufferBytes` (the failed buffer, the native scratch block it measures in,
and the retry buffer). Every buffer is capped by the `maxBufferBytes` option of
`parse`, `parseSource`, `parseAndLintSource` and `parseAndLintNative` (default
512 MB, at most 2 GiB; larger values, `Infinity` included, mean 2 GiB); a source
that needs more fails with `code: "EZ_SOURCE_TOO_LARGE"` and `neededBytes` (the
measured need, or 0 when the source was over the limit before it could be
measured). Lower it when parsing untrusted input. Reserving the scratch block
can fail under strict overcommit (`vm.overcommit_memory=2`) or an `RLIMIT_AS`
limit; that is also reported as `EZ_SOURCE_TOO_LARGE`. The shared buffer and a
second scratch buffer (used by `lintSourceNative` and `parseSourceLean`) are
each dropped after a call that grew them past 64 MB, so one large file does not
keep that memory for the life of the process and at most two 64 MB buffers stay
resident. `parseSourceIntoBuffer` and
`parseAndLintSourceIntoBuffer` never grow or retry: on a buffer that is too
small they throw `code: "EZ_BUFFER_TOO_SMALL"` with `neededBytes`, measured up
to their own `maxBufferBytes` option.

## Running the tests

`zig build test` runs the Zig tests. The JS unit tests load
`zig-out/lib/ez.node`; `zig build napi` is enough to build it. Run them from the
repo root with a leading `./` on each file (`bun test
./tests/unit/foo.test.js`), or from `tests/unit` with `bun test`. Without the
`./`, bun treats the argument as a filter, scans the whole repo, and every test
fails with a JSON EOF error.

## License

MIT
