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

- The `ez` binary now gives every rule the references to each variable. It
  collected them only when `consistent-type-imports` was on, so without that rule
  other rules missed writes. `no-unassigned-vars`, `no-loop-func` and
  `no-shadow-restricted-names` can now report more. `for-direction`,
  `no-control-regex`, `no-invalid-regexp`, `no-misleading-character-class`,
  `no-useless-backreference`, `no-unnecessary-condition`,
  `prefer-string-starts-ends-with` and `unbound-method` can now report less, as
  they no longer take a reassigned `let` or `var` for a constant.
  `restrict-template-expressions` and `strict-boolean-expressions` read the same
  values and can differ too. With `consistent-type-imports` on,
  `no-misleading-character-class`, `no-obj-calls` and `no-useless-backreference`
  can report more: they follow a reassigned alias, as ESLint does.
- The `ez` binary prints ESLint 10.16.0's message for most core rules. The text
  output of `ez --lint` changed from `file:line:col: severity(rule)` to
  `file:line:col: severity: message (rule)`, and `message` in the JSON output
  holds the same text, without the escapes of the text output. Reports without
  a message text, such as those of typescript-eslint and unicorn rules, keep the
  old line and a null `message`. Some messages of core rules are left out too,
  so match both shapes; in the new one the rule is the last parenthesized name
  on the line (#30).
- `ez --lint` with one file that does not parse now exits 1, as it already did
  for a directory or several files. It printed the parse error but exited 0, so
  a CI job that lints one file can start to fail.
- `ez --lint` with a directory or several files counts a warning from the parser,
  such as the one for `module Foo {}` in TypeScript, as a warning in the summary,
  and exits 0 when there are only warnings. It counted them as errors and
  exited 1.
- `ez --lint` skips `node_modules` and `.git`, as ESLint does. It linted both
  when they were in a directory it was given. A file in them that you name gets
  a warning instead, and a directory in them exits 2, unless the package has its
  own config.
- `ez --lint` no longer reads `.gitignore`. It never skipped a file because of
  it; list such paths under `exclude`.
- A single file that the `exclude` or `include` of the config leaves out is no
  longer linted when you name it. It gets ESLint's "File ignored" warning, also
  in a list of files, where it was dropped without a message.
- `ez --lint` names each file and directory that it cannot read, with the
  reason, on standard error, lints the rest and exits 1. A directory that could
  not be read ended the search, so files after it were not linted and the run
  could pass.
- `ez --lint x.js` lints the files in `x.js` when it is a directory.
- `bin/ez.js lint`, with and without `--fix`, and `lint()` and `fix()` of the
  JavaScript API find files by the rules of the native CLI. They now also take
  hidden directories and `.d.ts` files, no longer take linked files in a
  directory, and report what they cannot read. A file in `node_modules` or `.git`
  that you name is no longer linted or fixed and gets a warning. Naming a
  directory in them fails: the CLI exits 2 and the API throws.
- They also apply the `ignores` of config entries that have nothing else, as
  ESLint does. Such files were linted, and changed by `--fix`.
- They await a config that is exported as a promise. It was read as an empty
  config, so its rules and `ignores` were lost. A promise that fails is an error,
  and the CLI exits 2.
- `--profile-phases` no longer crashes when a run takes less than a millisecond.
- The text output of the Node.js CLI also escapes line separators, text
  direction characters, and zero-width spaces and joiners (#30).
- The `ez` binary has a native `no-unused-vars`, on by default as a warning,
  ported from ESLint 10.16.0 with all its options. It does not yet match every
  ESLint report. A config option it cannot use, such as an ignore pattern
  with `\p{…}`, exits 2. It has no suggestions, so the Node.js API and
  `bin/ez.js` still run the JavaScript version (#122).
- Native `no-undef` reports the undefined type `T` in
  `export const g = (T: T) => 1;` when the file also has an unrelated type
  parameter `T`, as in `type F = <T>(x: T) => void;` (#130).
- Native `no-obj-calls`, `no-new-native-nonconstructor`, and
  `symbol-description` follow the configured ECMAScript edition and global
  overrides when checking builtin names in JavaScript (#154, point four).
- Native `no-undef` recognizes the implicit `arguments` binding in scripts
  with `globalReturn`, including inside nested arrows (#154).
- Native `no-obj-calls`, `prefer-regex-literals`, and
  `prefer-exponentiation-operator` recognize an explicitly enabled `globalThis`
  before ES2020 and respect disabled globals and local bindings (#154).
- Native `no-undef` recognizes TypeScript `WeakRef` type references under
  ECMAScript versions earlier than ES2021. Value references still follow
  the configured ECMAScript version (#154).
- A `/* ez-disable-next-line */` comment that closes on a later line now covers
  the line after the closing `*/`, as ESLint does for
  `eslint-disable-next-line` (#132).
- Native lint handles core and TypeScript extension rule names independently
  in ESLint source directives when both names are configured in comments (#132).
- When filtering a directory or a list of files, native lint resolves include
  and exclude patterns in a discovered `ez.config.json` relative to the config
  directory. With `--config`, the base is the working directory.
- In native AST mode, `--format=json` escapes filenames and parser messages
  in the parse diagnostics on stdout and writes human-readable diagnostics to
  stderr (#12).
- Native `no-undef` recognizes a type alias declared in a function body in
  direct parameter and return type annotations when the alias shares a name
  with one of the function's parameters.
- TypeScript parses `async` as a named type reference, including nested generic
  uses such as `Box<async<string>>`.
- TypeScript AST and lint ranges now end at the closing angle bracket that
  belongs to the node, including nested type arguments, generic decorators,
  and annotations immediately followed by `=`. The AST exposes each consumed
  angle bracket as its own token. Use `tree.tokens` for AST token indices and
  keep the source and lexer result alive until the AST is released. The Node
  adapter exposes UTF-16 offsets and native AST offsets are bytes. The updated
  parser also accepts `await` bindings and object shorthand in TypeScript.
- `no-undef` recognizes TypeScript library names in type positions, including
  when a value binding shares the name. A type-only declaration leaves value
  reads unresolved, and a value-only declaration leaves type references
  unresolved. The parser resolves names declared by `infer` and matches escaped
  identifiers by their decoded spelling.
  `no-use-before-define` can now see a later declaration that shadows an outer
  binding.
- `lintSource` throws an error if native lint exhausts its scratch buffer.
- The native CLI exits 2 when a config it finds cannot be read or is not valid,
  or names a rule or category that does not exist or a mistyped preset, or has an
  invalid severity. It warns about rules and presets that have no native version
  (#21).
- `--eslint-compat` reads an `.eslintrc.json` with comments or a byte order mark,
  and severities in any case, and applies `no-constant-binary-expression` as
  itself.
- `no-shadow` reports what ESLint reports for switch cases, `declare global`,
  overloads and other signatures without a body, and declarations in and beside
  namespaces, and reports a name declared twice in a scope once. In `.d.ts`
  files it skips only declarations written with `declare` (#94).
- `no-shadow` now checks classes, functions and namespaces declared in blocks
  and functions, and treats a function expression's name as an outer scope of
  its body.
- The type checker is updated. A missing member or call signature of a
  primitive gives `any`, as in tsc, only where the source spells the primitive
  out: a literal, a cast to a primitive type, or a variable annotated with
  primitive types (or initialized from such a value) that is not passed to a
  call. A literal-key element of `{}` and the `TNext` of a contextually typed
  generator give `any` too. Defaulted parameters are optional only where tsc
  makes them optional, and `new Map`, `Set`, `WeakMap`, `WeakSet` and `Promise`
  get inferred type arguments. `no-unsafe-assignment`, `no-unsafe-argument` and
  `no-unsafe-return` accept an empty `new Map()` where a typed `Map` is
  expected.
- `no-undef` accepts ECMAScript builtins such as `Object` in every entry point,
  following ESLint's list for `languageOptions.ecmaVersion`. `escape`,
  `unescape` and `constructor` are now builtins, `AsyncIterator` is not, and
  `lint` and `lintSource` pass `ecmaVersion` to the native rules. It also
  accepts `arguments` at the top of a CommonJS file. `no-alert`, `no-eval` and
  `prefer-object-spread` treat global objects the same way, including ones
  turned off in `globals`.
- CommonJS globals follow the source type used for parsing, so `no-undef`
  accepts `require`, `module`, `exports` and `global` in `.cjs` files and with
  `sourceType: "commonjs"`. As in ESLint, `__dirname`, `__filename`, `process`
  and `Buffer` are not among them, `exports` is writable, and
  `parserOptions.sourceType` has no effect (#93). A script with
  `parserOptions.ecmaFeatures.globalReturn` does not get these globals.
- `no-global-assign` reports only writes that reach a global, not writes to a
  local binding of the same name. A type, an interface or a `var` in
  `declare global` is not such a binding.
- Native `no-undef` accepts globals enabled in `languageOptions.globals` or by
  a `/* global name */` comment, including `null` as a value in the config. A
  comment overrides the config, also to turn a global back on. `lint` and
  `lintSource` pass `languageOptions.globals` to native rules.
- `/* global name:off */` or `"off"` in the config turns a global off in
  `lintSource` and `lintSourceNative`.
- Native rules read `/* global */` comments as ESLint does, from block comments
  only: not from strings, template literals, line comments, JSX text or the
  text after ` -- `, and with white space allowed around the colon.
- As in ESLint, `no-new-object` reports `new Object()` when `Object` is turned
  off, and `no-implied-eval` skips `globalThis` when it is turned off.
- `no-shadow` reports classes and functions declared in a block that shadow an
  outer declaration (#90).
- The native CLI counts columns in UTF-16 code units, as ESLint does, instead of
  bytes, and no longer counts a byte order mark on the first line. This covers
  text and JSON diagnostics, parse errors and unused export reports. The
  `offset` field of the AST dump's JSON parse errors is still a byte offset
  (#118).
- Column lookup no longer walks a long line again for every diagnostic, in the
  native CLI or the Node API, and the native `no-shadow` rule no longer rescans
  the file for every report (#118).
- Time spent on long member chains such as `a.a.a…` in the native code grows
  with their length instead of with its square, both when preparing files for
  plugin rules and in `@typescript-eslint/no-unsafe-member-access` and
  `@typescript-eslint/no-unnecessary-condition`. Diagnostics are unchanged
  (#111).
- With `EZ_STRATEGY=pool2`, files over 500 KiB are linted and their parse errors
  reported, as with the other strategies (#88).
- Native TypeScript rules that follow type aliases, type parameter constraints
  and `extends` clauses stop when a walk reaches a declaration it is already
  expanding.
- Native rules that follow a name to its initializer, such as
  `no-floating-promises` and `prefer-promise-reject-errors`, stop when a walk
  returns to an initializer it is already reading.
- `no-loss-of-precision` checks binary, octal and hexadecimal literals of any
  length the way ESLint does.
- `@typescript-eslint/no-unsafe-assignment`, `preserve-caught-error`,
  `@typescript-eslint/await-thenable` and `sort-keys` handle object literals
  with a comma after a spread, such as `{ ...a, }`.
- A comma after a last spread, as in `[...a, ]` or `{ ...a, }`, no longer adds
  an element or property to the syntax tree, so `no-sparse-arrays` does not
  report `[...a, ]`.
- The parser accepts more valid code, such as `x ? async (b) : (c) => q`, an
  arrow with a return type inside brackets in a conditional branch, and class
  fields like `async: T` and `accessor?: T`. It now rejects `get`, `set` or `*`
  before a class member that has no parameter list. `async (x): T => ...` now
  keeps its return type.
- `@typescript-eslint/no-unnecessary-type-parameters` now handles class members
  with no return type or parameter annotation.
- The type checker is updated. Pointers and slices to types it has built stay
  valid while a file is linted.
- A conditional type distributed over a union resolves each branch without
  `infer` bindings once instead of once per member.
- Linting a file like the one in #127, with a recursive conditional type that
  expands through other generic types, now finishes.
- Where the type checker leaves a conditional type alias unexpanded, its result
  is unknown, and a rule that asks for such a type reports nothing there. This
  includes the `no-unsafe-*` rules, and some reports on unions, intersections
  and arrays that hold such a type are no longer made.
- Fixed the end position of an export list.
- `@typescript-eslint/no-unsafe-declaration-merging` no longer hangs on some
  files with `export {}` or another `export { … }` list (#115).
- The native CLI now parses `.js`, `.jsx`, `.ts` and `.tsx` as modules unless
  the config sets `sourceType`, so ES module files no longer fail to parse, and
  `.js` files with sloppy-only code such as `with` now fail, as in ESLint.
  TypeScript files may still use `with` and some other code only strict mode
  forbids, and may use `import` and `export` with any `sourceType` (#95).
- In TypeScript modules, `delete x`, and `yield`, `let`, `static`, `implements`
  and `interface` as binding names, fail to parse. An `await:` label also fails
  to parse in a TypeScript module.
- The native CLI writes stdout as a stream, so appending with `>>` keeps earlier
  output (#116).
- The native CLI honours ESLint's comment directives: `eslint-disable`,
  `eslint-enable`, `eslint-disable-line`, `eslint-disable-next-line` and
  `/* eslint rule: off */`. Rule options in such a comment are ignored, and
  there is no `noInlineConfig` (#117).
- In `.tsx`, `ez --lint` still reports `no-debugger` after
  `<div>/* ez-disable no-debugger */</div>` because the directive appears as
  JSX text (#132).
- Rules that keep state per file, including plugin rules and code-path rules
  such as `no-unreachable` and `consistent-return`, no longer reuse the first
  file's state on later files in a multi-file run (#96, #17).
- A rule whose `create()` throws, returns no visitors or reports by itself for
  one file is called again for the next one, so its reports there are no longer
  lost. This affected `@typescript-eslint/no-useless-empty-export`,
  `@typescript-eslint/naming-convention` and the React Compiler rules (#98).
- ez no longer reads a parent type check out of a rule callback and applies it
  itself. It could drop reports on later files, and also in a single file when
  the callback reported before the check or checked for a parent missing from
  its list (#100).
- Rules marked as shareable in a `.ez/rules` cache now call `create()` for every
  file. Set `EZ_SHARE_RULE_HANDLERS=1` to share their handlers between files
  again. A rule that the analyzer marks wrongly then reports with the first
  file's values (#98).
- `react-hooks/exhaustive-deps` finishes on every component. It walks nodes by
  their keys, and ez nodes listed an internal link to the parent instead of
  their children. Nodes that plugin rules read now have the own keys that
  espree or `@typescript-eslint/parser` sets. This makes plugin rules slower,
  by about a third with all unicorn and react rules on (#106).
- A function's parameters, locals and inner functions are in one scope, as in
  ESLint. ez had a second scope for the braces, which gave wrong reports from
  `react-hooks/exhaustive-deps` (#106).
- The name of a named function or class expression has its own definition type
  and scope again. This removes missed and false reports from `no-shadow`,
  `no-unused-vars`, `no-use-before-define`, `no-func-assign` and others (#106).
- `node.decorators` lists only the decorators of the node itself, with their
  full range. A class name, a key or a name inside a decorator has none. A class
  or class member with a decorator like `@d<A<B>>()` or `@a!.b` starts at the
  decorator (#106).
- `node.typeAnnotation` of a pattern without a type, as in
  `for (const { a } of b)`, no longer returns a later one in the file (#106).
- `@typescript-eslint/no-unused-vars` run through `runPlugins` no longer reports
  enum members, and reports unused enums. The core `no-unused-vars` still
  reports the members when it comes before the plugin's rule, as in ESLint
  (#106).
- `no-undef` run as a JS rule no longer reports `a` in functions with a
  parameter like `{ a = 1 }` (#106).
- A function's parameter with a default in an object pattern, as in
  `({ a = 1 }) => a`, is declared in arrow functions, function expressions and
  methods too. The native `no-use-before-define` no longer reports uses of a
  method parameter as "during initialization" (#113).
- `consistent-return` no longer misreports the outer function when a function
  ends the true branch of a ternary, as in `x ? () => 0 : y` (#113).
- A type no longer means a parameter or the name of a function expression with
  the same name. `@typescript-eslint/no-unused-vars` no longer reports the
  parameters of type signatures whose name a type has too, and reports a
  parameter used only in `typeof` as ESLint does (#113).
- A plugin rule that only visits `Program` no longer changes the order of the
  others, which could hide reports of the core `no-unused-vars` (#113).
- A value reference no longer means a type parameter, so `E` in
  `<E>(e: E) => E.left(e)` uses the outer `E` (#113).
- `no-useless-assignment` no longer reports a variable that is only a computed
  method key, or one used in a shorthand method inside another method (#113).
- `languageOptions` from one `runPlugins` call no longer stay set for the next.
- A rule callback that throws is no longer called a second time for the same
  node, and the reports it made before the throw are kept.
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
- Native `wrap-regex` no longer crashes when a file starts with a regex literal
  used as an object, as in `/a/.test(b)`. It reports the literal, as ESLint
  does.
- In text output of the `ez` binary and the Node.js CLI, a line break or control
  character in the path of a linted file, or in a name from its source, is
  escaped, so that each problem stays on its line. A `::` or `##` there is
  escaped too, as in messages.
