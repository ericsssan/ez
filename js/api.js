"use strict";
/**
 * ez public API — consolidated entry point.
 *
 * Three functions:
 *   lint(targets, config)       — lint files, return diagnostics
 *   lintSource(source, config)  — lint source text (LSP/editor)
 *   fix(targets, config)        — lint + apply fixes, write back
 *
 * Every call runs BOTH native Zig rules AND ESLint JS rules.
 * Diagnostics are merged into one unified format.
 */

const fs   = require("fs");
const path = require("path");
const {
  parseSource, parseAndLintNative, lintSourceNative, discoverFiles,
  getTagNames, getNativeRules, buildNativeConfig, detectLang, LANG, sourceTypeForFile,
} = require("./index");
const { runPlugins, applyDisableDirectives } = require("./eslint-runner");
const { minimatch } = require("minimatch");
const { loadCoreRules, loadPlugin, getNativeMessageTemplate } = require("./load-plugin");
const { renderNativeMessage, escapeHumanOutput } = require("./native-message");

// Type-aware services init is deferred — eslint-runner calls ts-services
// lazily on the first file that needs parserServices.  Keeps JS-only
// workloads from paying the 70+ ms typescript + LanguageService init.

// ── Constants ───────────────────────────────────────────────────

const SKIP_PLUGINS = new Set([]);
const FLOATING_PROMISES = "no-floating-promises";

// ── Config resolution ───────────────────────────────────────────

/**
 * Resolve a flat config file from cwd. Returns { config, path } or null.
 *
 * Matches ESLint: only "no config found during auto-discovery" returns null
 * (the caller falls back to the default rules). An explicit `configFile`
 * that does not exist, or any config that throws while loading, is an error.
 * A config exported as a promise is awaited.
 */
async function _loadFlatConfig(configFile, cwd) {
  const candidates = configFile
    ? [path.resolve(cwd, configFile)]
    : ["eslint.config.js", "eslint.config.mjs", "eslint.config.cjs"].map(f => path.join(cwd, f));

  for (const p of candidates) {
    if (!fs.existsSync(p)) {
      if (configFile) throw new Error(`Config file not found: ${p}`);
      continue;
    }
    try {
      // ESM config: use dynamic import
      if (p.endsWith(".mjs") || p.endsWith(".js")) {
        const mod = await import(p);
        return { config: await (Object.hasOwn(mod, "default") ? mod.default : mod), path: p };
      }
      // CJS config
      return { config: await require(p), path: p };
    } catch (e) {
      const err = new Error(`Failed to load config file ${p}: ${e && e.message ? e.message : e}`);
      err.cause = e;
      throw err;
    }
  }
  return null;
}

/**
 * Resolve config into { rules, pluginDescriptors, nativeConfig }.
 * Accepts user config options or loads from eslint.config.js.
 */
// Memoize resolved config by config-object identity.  Without it, every
// lint() call rebuilds jsPlugins into a fresh Array and the runner's
// buildVisitorMap cache (_cachedVMPlugins === plugins) misses every call,
// forcing a full cold rebuild of every rule's visitors on every file.
// WeakMap so one-shot callers don't keep resolved state alive.
const _resolvedCache = new WeakMap();

async function _resolveConfig(config = {}) {
  const cached = _resolvedCache.get(config);
  if (cached) return cached;
  const resolved = await _resolveConfigImpl(config);
  _resolvedCache.set(config, resolved);
  return resolved;
}

async function _resolveConfigImpl(config = {}) {
  const cwd = config.cwd || process.cwd();
  let hasConfiguredRules = Object.hasOwn(config, "rules");
  let rules = {};       // ruleId → severity or [severity, ...options]
  let pluginPkgs = [];  // plugin package names to load

  // Load flat config if present
  // The bun CLI resolves its own config and passes rules + languageSettings.
  const loaded = config.noConfigLookup ? null : await _loadFlatConfig(config.configFile, cwd);
  const flatConfig = loaded && loaded.config;
  let languageSettings = { baseDir: cwd, entries: [] };
  let isIgnored = () => false;
  if (loaded !== null) {
    const configs = Array.isArray(flatConfig) ? flatConfig : [flatConfig];
    // ESLint matches `files` relative to the config file's folder, or to cwd
    // when the config file was given explicitly (-c).
    languageSettings = extractLanguageSettings(configs, config.configFile ? cwd : path.dirname(loaded.path));
    for (const cfg of configs) {
      if (!cfg || typeof cfg !== "object" || Array.isArray(cfg)) throw new Error("Invalid config: expected an object");
      if (Object.hasOwn(cfg, "rules") && (!cfg.rules || typeof cfg.rules !== "object" || Array.isArray(cfg.rules))) throw new Error("Invalid config rules");
      if (Object.hasOwn(cfg, "rules")) hasConfiguredRules = true;
      if (cfg.rules) Object.assign(rules, cfg.rules);
      if (cfg.plugins) {
        for (const [prefix, rawPlugin] of Object.entries(cfg.plugins)) {
          if (SKIP_PLUGINS.has(prefix)) continue;
          // Unwrap ESM default export (e.g. eslint-plugin-unicorn uses { default: { rules } })
          const plugin = rawPlugin?.default || rawPlugin;
          if (plugin && plugin.rules) {
            pluginPkgs.push({ prefix, plugin });
          }
        }
      }
    }
    isIgnored = _globalIgnores(configs, languageSettings.baseDir);
  }

  // Override with inline config
  if (config.rules) Object.assign(rules, config.rules);
  // Pre-extracted settings (the bun CLI's), then the caller's own
  // languageOptions / parserOptions, which apply to every file.
  if (config.languageSettings) {
    languageSettings.entries.push(...config.languageSettings.entries.map(e => ({
      ...e, baseDir: e.baseDir || config.languageSettings.baseDir,
    })));
  }
  const inline = _languageEntry(config, cwd);
  if (inline) languageSettings.entries.push(inline);
  if (config.plugins) {
    for (const entry of config.plugins) {
      if (typeof entry === "string") {
        if (SKIP_PLUGINS.has(entry)) continue;
        pluginPkgs.push(entry);
      } else if (entry && entry.prefix && entry.plugin) {
        if (SKIP_PLUGINS.has(entry.prefix)) continue;
        pluginPkgs.push(entry);
      }
    }
  }

  // Build rule severity/options maps
  const ruleSeverities = {};
  const ruleOptions = {};
  for (const [name, value] of Object.entries(rules)) {
    if (Array.isArray(value)) {
      const sev = _normalizeSeverity(value[0]);
      if (sev === 0) continue;
      ruleSeverities[name] = sev;
      if (value.length > 1) ruleOptions[name] = value.slice(1);
    } else {
      const sev = _normalizeSeverity(value);
      if (sev === 0) continue;
      ruleSeverities[name] = sev;
    }
  }

  // Load plugin descriptors
  const ruleFilters = new Set(Object.keys(rules));
  const allPluginDescs = [];

  // Always load core rules that are referenced in the config (or all if no config)
  const coreOnly = ruleFilters.size > 0 ? ruleFilters : undefined;
  // Allow callers to supply pre-required rule descriptors instead of going
  // through loadCoreRules (which uses dynamic require paths that `bun build
  // --compile` can't follow into the standalone binary).  The CLI binary
  // entry uses this to ship a static-import set of recommended rules; the
  // library API (no corePlugins) keeps the bundle path.
  if (Array.isArray(config.corePlugins) && config.corePlugins.length > 0) {
    for (const desc of config.corePlugins) {
      if (coreOnly && !coreOnly.has(desc.meta?.name)) continue;
      allPluginDescs.push(desc);
    }
  } else {
    allPluginDescs.push(...loadCoreRules({ only: coreOnly }));
  }

  for (const entry of pluginPkgs) {
    if (typeof entry === "string") {
      // Package name — load via loadPlugin
      if (SKIP_PLUGINS.has(entry)) continue;
      try {
        const descs = loadPlugin(entry, { only: ruleFilters.size > 0 ? ruleFilters : undefined });
        allPluginDescs.push(...descs);
      } catch { /* skip unresolvable */ }
    } else if (entry.prefix && entry.plugin) {
      // Flat config pre-loaded plugin object
      for (const [name, rule] of Object.entries(entry.plugin.rules)) {
        const fullName = `${entry.prefix}/${name}`;
        if (ruleFilters.size > 0 && !ruleFilters.has(name) && !ruleFilters.has(fullName)) continue;
        const create = rule.create || rule;
        if (typeof create !== "function") continue;
        allPluginDescs.push({
          meta: { name: fullName, schema: rule.meta?.schema, messages: rule.meta?.messages, defaultOptions: rule.meta?.defaultOptions, fixable: rule.meta?.fixable },
          create,
        });
      }
    }
  }

  // Split into native vs JS-only
  const nativeRules = new Map(getNativeRules());
  // The JavaScript version also has suggestions and takes every pattern.
  if (allPluginDescs.some(d => d.meta?.name === "no-unused-vars" && d.create)) nativeRules.delete("no-unused-vars");
  const knownRules = new Set([...nativeRules.keys(), ...allPluginDescs.map(d => d.meta?.name)]);
  for (const name of Object.keys(rules)) {
    if (!knownRules.has(name)) throw new Error(`Unknown rule: ${name}`);
  }
  // Validation includes disabled rules; execution includes only enabled rules.
  const executionDescs = allPluginDescs.filter(d =>
    !hasConfiguredRules || Object.hasOwn(ruleSeverities, d.meta?.name));
  const nativeRuleObj = {};
  for (const desc of executionDescs) {
    const name = desc.meta?.name;
    if (!name) continue;
    const info = nativeRules.get(name);
    if (info) {
      const sev = ruleSeverities[name] || info.defaultSeverity;
      const opts = ruleOptions[name];
      nativeRuleObj[name] = opts && opts.length > 0 ? [sev, ...opts] : sev;
    }
  }
  const projectRuleSeverity = config.tsProject && nativeRules.has(FLOATING_PROMISES)
    ? ruleSeverities[FLOATING_PROMISES] || (!hasConfiguredRules && nativeRules.get(FLOATING_PROMISES).defaultSeverity)
    : 0;
  const projectNativeConfig = projectRuleSeverity ? buildNativeConfig({
    rules: { ...nativeRuleObj, [FLOATING_PROMISES]: projectRuleSeverity },
  }) : null;
  const nativeConfig = Object.keys(nativeRuleObj).length > 0
    ? buildNativeConfig({ rules: nativeRuleObj })
    : null;
  const jsPlugins = executionDescs.filter(p => !nativeRules.has(p.meta?.name));

  // Pre-compute the per-plugin ruleConfig lookup table used by runPlugins.
  // It's derived entirely from stable resolved config, so compute once here
  // and reuse across every lint() call — the reference-equality check in
  // buildVisitorMap's stable-config short-circuit depends on this.
  const ruleConfig = {};
  for (const p of jsPlugins) {
    const name = p.meta?.name;
    if (name && ruleOptions[name]) ruleConfig[name] = ruleOptions[name];
  }

  return {
    jsPlugins, nativeConfig, ruleSeverities, ruleOptions, ruleConfig, cwd, languageSettings, isIgnored,
    projectRuleSeverity, projectNativeConfig,
    // The bun CLI warns about custom parsers once on its main thread.
    warnCustomParser: config.warnCustomParser !== false,
  };
}

// ── Parser settings (languageOptions) ───────────────────────────

/**
 * Load a flat config file and extract its parser settings (see
 * extractLanguageSettings). Used by bun CLI workers: config entries can hold
 * functions (`files` matchers, parser objects), which can't be posted to a
 * worker, so each worker loads the config itself.
 */
async function loadLanguageSettings(configPath, baseDir) {
  const loaded = await _loadFlatConfig(configPath, baseDir);
  if (!loaded) return { baseDir, entries: [] };
  const configs = Array.isArray(loaded.config) ? loaded.config : [loaded.config];
  return extractLanguageSettings(configs, baseDir);
}

/**
 * The parser settings, globals and ecmaVersion of one config entry, or null when the entry sets
 * none of it. `files` / `ignores` are kept as given (strings, nested arrays,
 * functions). Reads
 * languageOptions.sourceType and the parser from config entries, plus JSX,
 * globalReturn and experimentalDecorators from flat or legacy parser options.
 */
function _languageEntry(cfg, baseDir) {
  if (!cfg || typeof cfg !== "object") return null;
  const lo = cfg.languageOptions && typeof cfg.languageOptions === "object" ? cfg.languageOptions : {};
  const legacyPO = cfg.parserOptions && typeof cfg.parserOptions === "object" ? cfg.parserOptions : {};
  const po = lo.parserOptions && typeof lo.parserOptions === "object" ? lo.parserOptions : {};
  const feature = (o, key) => typeof o.ecmaFeatures?.[key] === "boolean" ? o.ecmaFeatures[key] : undefined;
  const decoratorsOf = (o) => typeof o.experimentalDecorators === "boolean" ? o.experimentalDecorators : undefined;
  const entry = {
    sourceType: ["module", "commonjs", "script"].includes(lo.sourceType) ? lo.sourceType : undefined,
    jsx: feature(po, "jsx") ?? feature(legacyPO, "jsx"),
    globalReturn: feature(po, "globalReturn") ?? feature(legacyPO, "globalReturn"),
    experimentalDecorators: decoratorsOf(po) ?? decoratorsOf(legacyPO),
    parser: _parserName(lo.parser ?? cfg.parser),
    globals: lo.globals && typeof lo.globals === "object" ? lo.globals : undefined,
    ecmaVersion: typeof lo.ecmaVersion === "number" || lo.ecmaVersion === "latest" ? lo.ecmaVersion : undefined,
  };
  if (entry.sourceType === undefined && entry.jsx === undefined &&
      entry.globalReturn === undefined && entry.experimentalDecorators === undefined && entry.parser === undefined &&
      entry.globals === undefined && entry.ecmaVersion === undefined) return null;
  entry.files = Array.isArray(cfg.files) ? cfg.files : undefined;
  entry.ignores = Array.isArray(cfg.ignores) ? cfg.ignores : undefined;
  entry.baseDir = baseDir;
  return entry;
}

// Parsers ez stands in for: ESLint's default and typescript-eslint's (whose
// base config sets it with no `files`, so it covers .js files too).
const _BUILTIN_PARSERS = new Set(["espree", "typescript-eslint/parser", "@typescript-eslint/parser"]);

/**
 * undefined when the entry sets no parser, null for a parser ez stands in
 * for, else the custom parser's name.
 */
function _parserName(parser) {
  if (!parser) return undefined;
  const name = typeof parser === "string" ? parser : (parser.meta?.name || parser.name || "custom parser");
  return _BUILTIN_PARSERS.has(name) ? null : name;
}

const _MINIMATCH_OPTS = { dot: true };
// The result says whether the path matches the pattern without its leading "!".
const _NEGATED_OPTS = { dot: true, flipNegate: true };
// A pattern ez can't evaluate: the entry is treated as matching.
class _Unevaluable extends Error {}

function _matchPattern(abs, rel, pattern, options = _MINIMATCH_OPTS) {
  if (typeof pattern === "string") {
    const p = pattern.startsWith("./") ? pattern.slice(2) : pattern.startsWith("!./") ? `!${pattern.slice(3)}` : pattern;
    return minimatch(rel, p, options);
  }
  if (typeof pattern === "function") {
    try { return !!pattern(abs); } catch (e) { throw new _Unevaluable(`A pattern function of the config failed for '${abs}': ${e?.message || e}`); }
  }
  throw new _Unevaluable();
}

/** ESLint's `files`: any pattern matches; a nested array matches if all of its patterns do. */
function _matchesFiles(abs, rel, files) {
  return files.some(p => (Array.isArray(p) ? p.every(q => _matchPattern(abs, rel, q)) : _matchPattern(abs, rel, p)));
}

/** ESLint's `ignores`: in order, a `!pattern` un-ignores what an earlier pattern ignored. */
function _matchesIgnores(abs, rel, ignores, ignored = false) {
  for (const p of ignores) {
    if (typeof p === "string" && /^(\.\/)?!/.test(p)) {
      if (ignored) ignored = !_matchPattern(abs, rel, p, _NEGATED_OPTS);
    } else if (!ignored) {
      ignored = _matchPattern(abs, rel, p);
    }
  }
  return ignored;
}

/**
 * A test for the files the config entries with only `ignores` leave out, and for
 * directories, given with a "/" at the end. As in ESLint, nothing below an
 * ignored directory can be un-ignored.
 */
function _globalIgnores(configs, baseDir) {
  const entries = configs.filter(c => c.ignores && Object.keys(c).every(k => ["ignores", "name", "basePath"].includes(k)));
  for (const { ignores } of entries) {
    if (!Array.isArray(ignores) || !ignores.every(p => typeof p === "string" || typeof p === "function")) throw new Error("Invalid config ignores");
  }
  const cache = new Map();
  const test = (rel) => {
    if (cache.has(rel)) return cache.get(rel);
    const parent = rel.slice(0, rel.lastIndexOf("/", rel.length - 2) + 1);
    const abs = path.join(baseDir, rel);
    const ignored = (parent !== "" && test(parent)) || entries.reduce((ignored, e) => {
      const own = e.basePath ? path.posix.relative(path.resolve(baseDir, e.basePath), abs) + (rel.endsWith("/") ? "/" : "") : rel;
      return own === "/" || own.startsWith("../") ? ignored : _matchesIgnores(abs, own, e.ignores, ignored);
    }, false);
    cache.set(rel, ignored);
    return ignored;
  };
  return (file) => {
    const rel = path.relative(baseDir, path.resolve(file)).split(path.sep).join("/") + (file.endsWith("/") ? "/" : "");
    return entries.length > 0 && rel !== "/" && !rel.startsWith("../") && test(rel);
  };
}

function _entryApplies(e, abs, base) {
  const rel = path.relative(base, abs).split(path.sep).join("/");
  try {
    if (e.files && !_matchesFiles(abs, rel, e.files)) return false;
    if (e.ignores && _matchesIgnores(abs, rel, e.ignores)) return false;
  } catch (err) {
    if (err instanceof _Unevaluable) return true;
    throw err;
  }
  return true;
}

/**
 * Parser settings of a flat config array: { baseDir, entries }. `files` /
 * `ignores` patterns match relative to baseDir: the config file's folder, or
 * cwd for a config given with -c, as in ESLint.
 */
function extractLanguageSettings(configArray, baseDir) {
  const entries = [];
  for (const cfg of configArray) {
    const e = _languageEntry(cfg, baseDir);
    if (e) entries.push(e);
  }
  return { baseDir, entries };
}

/**
 * Resolve parser settings for `filename`. The last matching entry that
 * sets a key wins (ESLint merges languageOptions in order);
 * otherwise ESLint's defaults: commonjs for .cjs, module for the rest.
 */
function _parseSettingsFor(filename, resolved) {
  let sourceType, jsx, globalReturn, experimentalDecorators, parser, globals, ecmaVersion;
  const settings = resolved.languageSettings;
  if (settings && settings.entries.length > 0) {
    const abs = path.resolve(resolved.cwd || process.cwd(), filename);
    for (const e of settings.entries) {
      const base = e.baseDir || settings.baseDir;
      if (!_entryApplies(e, abs, base)) continue;
      if (e.sourceType !== undefined) sourceType = e.sourceType;
      if (e.jsx !== undefined) jsx = e.jsx;
      if (e.globalReturn !== undefined) globalReturn = e.globalReturn;
      if (e.experimentalDecorators !== undefined) experimentalDecorators = e.experimentalDecorators;
      if (e.parser !== undefined) parser = e.parser;
      if (e.ecmaVersion !== undefined) ecmaVersion = e.ecmaVersion;
      // One entry's object is kept as is, so _withLanguageOptions can reuse its encoding.
      if (e.globals !== undefined) globals = globals ? { ...globals, ...e.globals } : e.globals;
    }
  }
  return {
    sourceType: sourceType || sourceTypeForFile(filename),
    lang: jsx && /\.[mc]?js$/.test(filename) ? "jsx" : undefined,
    parserOptions: { experimentalDecorators, ecmaFeatures: { globalReturn } },
    parser,
    globals,
    ecmaVersion,
  };
}

// native config → ecmaVersion → globals → native config
const _languageConfigs = new WeakMap();
const _NO_GLOBALS = {};

/** `nativeConfig` with the file's `languageOptions.globals` and `ecmaVersion` added. */
function _withLanguageOptions(nativeConfig, globals, ecmaVersion) {
  if (!nativeConfig || (!globals && ecmaVersion === undefined)) return nativeConfig;
  let byVersion = _languageConfigs.get(nativeConfig);
  if (!byVersion) _languageConfigs.set(nativeConfig, byVersion = new Map());
  let byGlobals = byVersion.get(ecmaVersion);
  if (!byGlobals) byVersion.set(ecmaVersion, byGlobals = new WeakMap());
  const key = globals || _NO_GLOBALS;
  let config = byGlobals.get(key);
  if (!config) {
    config = buildNativeConfig({ ...JSON.parse(new TextDecoder().decode(nativeConfig)), languageOptions: { globals, ecmaVersion } });
    byGlobals.set(key, config);
  }
  return config;
}

let _warnedCustomParser = false;
/** Warn, once per process, that `parser` (a custom parser's name) isn't supported. */
function warnCustomParser(parser) {
  if (_warnedCustomParser) return;
  _warnedCustomParser = true;
  process.stderr.write(
    `ez: custom parsers are not supported (languageOptions.parser: ${escapeHumanOutput(parser)}); ` +
    "files configured with one are parsed by ez, its parse errors are not reported, " +
    "and files it can't parse are not fixed.\n"
  );
}

/** The custom parser named by any entry of `settings`, or undefined. */
function customParserIn(settings) {
  return settings && settings.entries.map(e => e.parser).find(Boolean);
}

/**
 * A file ez couldn't parse but linted anyway (custom parser): its fixes were
 * computed on a recovered AST, so never apply them.
 */
function _withoutFixes(diagnostics) {
  return diagnostics.map(d => {
    if (!d.fix) return d;
    const { fix, ...rest } = d;
    return rest;
  });
}

function _normalizeSeverity(val) {
  if (val === "off" || val === 0) return 0;
  if (val === "warn" || val === "warning" || val === 1) return 1;
  if (val === "error" || val === 2) return 2;
  throw new Error(`Invalid rule severity: ${JSON.stringify(val)}`);
}

// ── Diagnostic format ───────────────────────────────────────────

function _fromRunnerReport(r, hasBOM) {
  // ESLint Linter.verify() returns 1-based columns even though ESTree node.loc
  // is 0-based; convert at the API boundary so consumers get the ESLint shape.
  const startCol = r.loc?.start?.column;
  const endCol   = r.loc?.end?.column;
  // RuleFixer uses the AST text, whose coordinates exclude the BOM.
  const fix = r.fix && hasBOM
    ? { ...r.fix, range: r.fix.range.map(offset => offset + 1) }
    : r.fix;
  const out = {
    ruleId: r.ruleId || null,
    message: r.message,
    severity: r.severity || 2,
    messageId: r.messageId ?? undefined,
    line: r.loc?.start?.line ?? 0,
    column: startCol != null ? startCol + 1 : 0,
    endLine: r.loc?.end?.line ?? undefined,
    endColumn: endCol != null ? endCol + 1 : undefined,
    fix: fix || undefined,
  };
  if (r.suggestions) out.suggestions = r.suggestions;
  return out;
}

function _fromNativeDiag(d) {
  // Wire format carries offsets, a rule name, and optional message data,
  // a primary fix, and suggestions.
  // Hydrate ESLint-shape fields on the JS side: message text from
  // rule.meta.messages, line/col from precomputed line-starts in _parseDiags.
  const template = getNativeMessageTemplate(d.ruleName, d.messageId);
  // Interpolate `{{key}}` placeholders if the native side sent template data
  // — so dynamic messages like "Duplicate param 'X'." come out fully formed.
  let message = template ?? (d.messageId ? `[${d.ruleName}/${d.messageId}]` : `[${d.ruleName}]`);
  if (template && d.data) {
    message = renderNativeMessage(template, d.data);
  }
  // ESLint columns are 1-based; decoded native columns are 0-based.
  const col    = d.col != null ? d.col + 1 : 0;
  const endCol = d.endCol != null ? d.endCol + 1 : undefined;
  const out = {
    ruleId: d.ruleName,
    message,
    messageId: d.messageId ?? undefined,
    severity: d.severity || 2,
    line: d.line ?? 0,
    column: col,
    endLine: d.endLine ?? undefined,
    endColumn: endCol,
    fix: d.fix,
  };
  if (d.suggestions?.length) {
    out.suggestions = d.suggestions.map(({ messageId, fix }) => {
      const template = getNativeMessageTemplate(d.ruleName, messageId);
      const desc = template == null
        ? `[${d.ruleName}/${messageId}]`
        : renderNativeMessage(template, d.data);
      return { messageId, fix, desc };
    });
  }
  return out;
}

// ESLint's diagnostic for a file that doesn't parse: one fatal error at the
// parser's position, and no rule runs.
function _fromParseError(pe) {
  return {
    ruleId: null,
    fatal: true,
    severity: 2,
    message: `Parsing error: ${pe.message}`,
    line: pe.line,
    column: pe.column,
  };
}

function _hasFatal(diagnostics) {
  return diagnostics.some(d => d.fatal);
}

// ── Fix application ─────────────────────────────────────────────

function applyFixes(source, fixes) {
  if (!fixes || fixes.length === 0) return source;
  const sorted = fixes.slice().sort((a, b) => a.range[0] - b.range[0]);
  let result = "";
  let lastIndex = 0;
  for (const fix of sorted) {
    const [start, end] = fix.range;
    if (start < lastIndex) continue; // skip overlapping
    result += source.slice(lastIndex, start) + fix.text;
    lastIndex = end;
  }
  return result + source.slice(lastIndex);
}

// ── Core lint logic (single file) ───────────────────────────────

function _lintOne(filePath, resolved, nativeConfig = resolved.nativeConfig) {
  const tagNames = getTagNames();
  const { jsPlugins, ruleConfig, ruleSeverities } = resolved;

  // Parse with the settings ESLint would use, and run rules with the same.
  const { parser, globals, ecmaVersion, ...parseOptions } = _parseSettingsFor(filePath, resolved);
  const config = _withLanguageOptions(nativeConfig, globals, ecmaVersion);
  // With a custom parser, ez's parse errors may not be the user's (e.g. Babel
  // syntax plugins): keep linting the file as if it parsed.
  if (parser && resolved.warnCustomParser) warnCustomParser(parser);

  // Parse + native lint in one pass
  const { ast, diags: nativeDiags } = config
    ? parseAndLintNative(filePath, { config, ...parseOptions, lintOnParseError: !!parser })
    : { ast: require("./index").parse(filePath, parseOptions), diags: [] };
  if (ast.parseError && !parser) return { diagnostics: [_fromParseError(ast.parseError)], ast };

  const rawReports = jsPlugins.length > 0
    ? runPlugins(ast, jsPlugins, {
        tagNames, filename: filePath, ruleConfig, ruleSeverities,
        sourceType: parseOptions.sourceType,
        globalReturn: parseOptions.parserOptions.ecmaFeatures.globalReturn,
      })
    : [];
  // ESLint suppresses violations covered by `eslint-disable*` comments. Apply the
  // same filter to runner reports so directives in the source actually take effect.
  const reports = rawReports.length > 0 ? applyDisableDirectives(ast.source, rawReports) : rawReports;

  // Merge diagnostics
  const diagnostics = [
    ...nativeDiags.map(_fromNativeDiag),
    ...reports.map(r => _fromRunnerReport(r, ast.hasBOM)),
  ].sort((a, b) => (a.line - b.line) || (a.column - b.column));

  // Only reachable with a custom parser: never fix a file ez couldn't parse.
  return { diagnostics: ast.parseError ? _withoutFixes(diagnostics) : diagnostics, ast };
}

function _lintSourceOne(source, filename, resolved, opts = {}) {
  const tagNames = getTagNames();
  const { jsPlugins, nativeConfig, ruleConfig, ruleSeverities } = resolved;

  const { parser, globals, ecmaVersion, ...parseOptions } = _parseSettingsFor(filename, resolved);
  if (parser && resolved.warnCustomParser) warnCustomParser(parser);
  const config = _withLanguageOptions(nativeConfig, globals, ecmaVersion);
  const ast = parseSource(source, { filename, ...parseOptions });
  if (ast.parseError && !parser) return [_fromParseError(ast.parseError)];
  const nativeDiags = config ? lintSourceNative(source, { filename, config, ...parseOptions }) : [];

  const rawReports = jsPlugins.length > 0
    ? runPlugins(ast, jsPlugins, {
        tagNames,
        filename,
        ruleConfig,
        ruleSeverities,
        sourceType: parseOptions.sourceType,
        globalReturn: parseOptions.parserOptions.ecmaFeatures.globalReturn,
        // Pass through optional advanced flags. errorBudget controls the
        // per-rule short-circuit (default 200 in production); benchmarks
        // pass Infinity for honest counts.
        errorBudget: opts.errorBudget,
      })
    : [];
  const reports = rawReports.length > 0 ? applyDisableDirectives(source, rawReports) : rawReports;

  const diagnostics = [
    ...nativeDiags.map(_fromNativeDiag),
    ...reports.map(r => _fromRunnerReport(r, ast.hasBOM)),
  ].sort((a, b) => (a.line - b.line) || (a.column - b.column));
  // Only reachable with a custom parser: never fix a file ez couldn't parse.
  return ast.parseError ? _withoutFixes(diagnostics) : diagnostics;
}

// ── Public API ──────────────────────────────────────────────────

/** The files for `targets`, and the results of the paths that are reported instead. */
function _findFiles(targets, isIgnored) {
  const found = discoverFiles(targets);
  const paths = found.paths.filter(file => !isIgnored(file));
  const problems = found.problems.filter(({ file, message }) => !(message.startsWith("could not read directory") && isIgnored(`${file}/`)));
  const named = new Set([targets].flat());
  for (const file of found.paths) {
    if (named.has(file) && isIgnored(file)) problems.push({ file, severity: "warning", message: "File ignored because of a matching ignore pattern." });
  }
  // Sort paths.  Unsorted readdir order interleaves varied AST shapes in a
  // way that thrashes JSC's JIT specialization: on corpora past ~30k files
  // the cumulative deoptimizations spiral into a multi-GB allocation burst
  // and crash Bun with a bus error.  Lexicographic ordering groups similar
  // files together and keeps the JIT stable.  Same fixture set, same total
  // work — just a deterministic visit order.
  const results = problems.map(({ file, severity, message }) =>
    ({ file, diagnostics: [{ ruleId: null, message, severity: severity === "error" ? 2 : 1, line: 0, column: 0 }] }));
  return { files: paths.sort(), results };
}

/**
 * Lint files. Returns array of { file, diagnostics }.
 *
 * @param {string|string[]} targets - File paths, directories, or globs
 * @param {object} [config] - Configuration options
 * @returns {Promise<Array<{file: string, diagnostics: Array}>>}
 */
async function lint(targets, config = {}) {
  const resolved = await _resolveConfig(config);
  const { files, results } = _findFiles(targets, resolved.isIgnored);
  let project;
  try {
    for (const file of files) {
      const lang = resolved.projectRuleSeverity ? detectLang(file) : LANG.js;
      const useProject = lang === LANG.ts || lang === LANG.tsx;
      if (useProject && !project) {
        if (resolved.ruleOptions[FLOATING_PROMISES]?.some(option => Object.keys(option ?? {}).length > 0)) {
          throw new Error("--ts-project requires default no-floating-promises options");
        }
        project = await require("./ts-project-checker").openProject(path.resolve(resolved.cwd, config.tsProject));
      }
      let linted;
      try {
        linted = _lintOne(file, resolved, useProject ? resolved.projectNativeConfig : undefined);
      } catch (e) {
        results.push({ file, diagnostics: [{ ruleId: null, message: `Parse error: ${e.message}`, severity: 2, line: 0, column: 0 }] });
        continue;
      }
      let { diagnostics } = linted;
      const { ast } = linted;
      if (useProject && !ast.parseError) {
        const { reports, suppressed } = project.check(file, ast, diagnostics, resolved.projectRuleSeverity);
        diagnostics = diagnostics.filter(d => d.ruleId !== FLOATING_PROMISES || !suppressed(d.line));
        diagnostics.push(...reports.map(_fromNativeDiag));
        diagnostics.sort((a, b) => (a.line - b.line) || (a.column - b.column));
      }
      if (diagnostics.length > 0 || config.includeClean) {
        results.push({ file, diagnostics });
      }
    }
  } finally {
    project?.close();
  }
  return results;
}

/**
 * Lint source text. Returns diagnostics array.
 *
 * @param {string} source - Source code text
 * @param {object} [config] - Configuration options (must include filename)
 * @returns {Promise<Array>}
 */
async function lintSource(source, config = {}) {
  const resolved = await _resolveConfig(config);
  const filename = config.filename || "<input>";
  return _lintSourceOne(source, filename, resolved, { errorBudget: config.errorBudget });
}

/**
 * Lint files and apply fixes. Returns { results, fixedFiles }.
 *
 * @param {string|string[]} targets - File paths, directories, or globs
 * @param {object} [config] - Configuration options
 * @returns {Promise<{results: Array, fixedFiles: string[]}>}
 */
async function fix(targets, config = {}) {
  const resolved = await _resolveConfig(config);
  const { files, results } = _findFiles(targets, resolved.isIgnored);
  const fixedFiles = [];

  for (const file of files) {
    try {
      const { diagnostics, ast } = _lintOne(file, resolved);
      // Never rewrite a file that doesn't parse.
      const fixes = _hasFatal(diagnostics) ? []
        : diagnostics.filter(d => d.fix).flatMap(d => Array.isArray(d.fix) ? d.fix : [d.fix]);
      if (fixes.length > 0) {
        const source = ast.hasBOM ? "\uFEFF" + ast.source : ast.source;
        const fixed = applyFixes(source, fixes);
        if (fixed !== source) {
          fs.writeFileSync(file, fixed);
          fixedFiles.push(file);
        }
      }
      const remaining = diagnostics.filter(d => !d.fix);
      if (remaining.length > 0) results.push({ file, diagnostics: remaining });
    } catch (e) {
      results.push({ file, diagnostics: [{ ruleId: null, message: `Error: ${e.message}`, severity: 2, line: 0, column: 0 }] });
    }
  }

  return { results, fixedFiles };
}

/**
 * Lint source text and apply fixes. Returns { fixed, remaining } where `fixed`
 * is the new source string (== input if nothing fixed) and `remaining` is the
 * diagnostics that had no fix. Symmetric to fix() but operates in memory only.
 *
 * @param {string} source - Source code text
 * @param {object} [config] - Configuration options (must include filename)
 * @returns {Promise<{fixed: string, remaining: Array}>}
 */
async function fixSource(source, config = {}) {
  const resolved = await _resolveConfig(config);
  const filename = config.filename || "<input>";
  const diagnostics = _lintSourceOne(source, filename, resolved);
  const fixes = _hasFatal(diagnostics) ? []
    : diagnostics.filter(d => d.fix).flatMap(d => Array.isArray(d.fix) ? d.fix : [d.fix]);
  const fixed = fixes.length > 0 ? applyFixes(source, fixes) : source;
  const remaining = diagnostics.filter(d => !d.fix);
  return { fixed, remaining };
}

/**
 * Create a cached linter for LSP/editor use.
 * Resolves config once; returns async lintText(source, filename) → diags[].
 *
 * @param {object} [config] - Configuration options (cwd, configFile, rules, plugins)
 * @returns {Promise<function(source: string, filename: string): Promise<Array>>}
 */
async function createLinter(config = {}) {
  const resolved = await _resolveConfig(config);
  return function lintText(source, filename) {
    return Promise.resolve(_lintSourceOne(source, filename || "<input>", resolved));
  };
}

/**
 * Synchronous variant of createLinter for callers (like the CLI's --fix loop)
 * that need to lint in-memory source text without paying the await tax.
 * Caller is responsible for resolving config first via _resolveConfig — or
 * use the simpler `createLinter` if a Promise return is acceptable.
 *
 * Returns lintText(source, filename) → diags[] (NOT a Promise).
 *
 * @param {object} resolved - Output of _resolveConfig (jsPlugins, nativeConfig, ruleConfig, ruleSeverities)
 * @returns {function(source: string, filename: string): Array}
 */
function lintTextSync(resolved, source, filename) {
  return _lintSourceOne(source, filename || "<input>", resolved);
}

/**
 * Resolve config and return both the resolved object and the sync linter.
 * Helper for callers that want both.
 */
async function createSyncLinter(config = {}) {
  const resolved = await _resolveConfig(config);
  return { resolved, lintText: (source, filename) => lintTextSync(resolved, source, filename) };
}

/**
 * Create a cached file linter for CI / batch runs.
 * Resolves config once; returns lintFile(path) → diags[] using the fused
 * parseAndLintNative NAPI path (one Zig trip = read + parse + native lint),
 * then the shared JS plugin runner. No JS-side string copy of the source.
 *
 * @param {object} [config] - Configuration options (cwd, configFile, rules, plugins)
 * @returns {Promise<function(filePath: string): Array>}
 */
async function createFileLinter(config = {}) {
  const resolved = await _resolveConfig(config);
  return function lintFile(filePath) {
    const { diagnostics } = _lintOne(filePath, resolved);
    return diagnostics;
  };
}

module.exports = {
  lint, lintSource, fix, fixSource, applyFixes, createLinter, createSyncLinter, createFileLinter, extractLanguageSettings, loadLanguageSettings, warnCustomParser, customParserIn,
  // For tests: let the next custom parser warn again.
  _resetCustomParserWarning: () => { _warnedCustomParser = false; },
};
