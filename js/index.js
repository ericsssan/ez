"use strict";

const fs = require("node:fs");
const { AstView, setTagNames, reset: resetView } = require("./estree-adapter");

// ── Load native binding ──────────────────────────────────────────

let binding;

function loadBinding() {
  if (binding) return binding;

  try {
    binding = require("../zig-out/lib/ez.node");
  } catch {
    try {
      binding = require("../zig-out/lib/libez.dylib");
    } catch {
      try {
        binding = require("../zig-out/lib/libez.so");
      } catch {
        throw new Error(
          "ez: could not load native binding. Run `make napi` first."
        );
      }
    }
  }
  _checkBufferLayout(binding);
  return binding;
}

// BufferHeader offsets read here (see src/js_buffer.zig). They must match the
// layout the loaded binding writes; _checkBufferLayout enforces that at load.
const BUFFER_VERSION = 2;
const HEADER_SIZE = 176;
const H_SOURCE_LEN = 20;
const H_SOURCE_OFFSET = 52;
const H_SOURCE_TYPE = 84;
const H_PARSE_ERROR_COUNT = 160;
const H_PARSE_ERROR_OFFSET = 164;
const H_PARSE_ERROR_MESSAGE_OFFSET = 168;
const H_PARSE_ERROR_MESSAGE_LEN = 172;

/**
 * Fail clearly when js/index.js and ez.node disagree on the buffer layout
 * (e.g. a newer index.js with an older ez.node), instead of reading garbage.
 */
function _checkBufferLayout(b) {
  const layout = typeof b.bufferLayout === "function" ? b.bufferLayout() : null;
  const expected = {
    version: BUFFER_VERSION,
    headerSize: HEADER_SIZE,
    sourceLen: H_SOURCE_LEN,
    sourceOffset: H_SOURCE_OFFSET,
    sourceType: H_SOURCE_TYPE,
    parseErrorCount: H_PARSE_ERROR_COUNT,
    parseErrorOffset: H_PARSE_ERROR_OFFSET,
    parseErrorMessageOffset: H_PARSE_ERROR_MESSAGE_OFFSET,
    parseErrorMessageLen: H_PARSE_ERROR_MESSAGE_LEN,
  };
  const bad = layout
    ? Object.keys(expected).filter(k => layout[k] !== expected[k])
    : ["bufferLayout"];
  if (bad.length > 0) {
    binding = undefined;
    const got = layout ? `version ${layout.version}, header ${layout.headerSize} bytes` : "no bufferLayout()";
    throw new Error(
      `ez: native binding buffer layout mismatch (${bad.join(", ")}): js/index.js expects ` +
      `version ${BUFFER_VERSION}, header ${HEADER_SIZE} bytes; ez.node has ${got}. ` +
      "Rebuild the native binding (`make napi`) or reinstall ez so both come from the same version."
    );
  }
}

// ── Buffer management ────────────────────────────────────────────

const DEFAULT_BUFFER_SIZE = 4 * 1024 * 1024; // 4 MB
const MAGIC = 0x5A4E4153; // ASCII "SANZ" little-endian — legacy magic, kept for binary stability

let sharedBuffer = null;

// Ensure sharedBuffer can hold a source of `sourceLen` bytes after parse
// (headers + node/token/extra arrays).  The 30x multiplier is a heuristic
// worst-case inflation factor for AST output relative to source bytes.
function ensureBuffer(sourceLen, factor = DEFAULT_FACTOR) {
  // 40× source size — needed because the streaming-sem path (NAPI parseImpl)
  // pre-allocates the parser's MultiArrayList capacities aggressively (cap_hint
  // = tokens.len + 64). Sequential workloads typically use ~25× source bytes;
  // streaming uses ~30–35× because the parser pre-sizes events/extra_data
  // arrays and the bump is partitioned between main thread and sem worker.
  return ensureBufferBytes(Math.min(HEADER_SIZE + sourceLen * factor, MAX_BUFFER_BYTES));
}

// Output-buffer sizing, as a multiple of the source size. Typical code needs
// 25-35x, but dense code (short statements, many nodes per byte) needs ~68x,
// and whether 66x-88x fits varies from run to run (the main thread and the
// semantic worker allocate from the buffer concurrently). A parse that runs
// out of room returns 0, so the wrappers retry at each RETRY_FACTORS size,
// the first well above 88x. Offsets in the buffer are u32 and every retry is
// a real allocation, so no buffer grows past MAX_BUFFER_BYTES.
const DEFAULT_FACTOR = 48;
const RETRY_FACTORS = [64, 128];
const MAX_BUFFER_BYTES = 2 ** 31;

// Buffer sizes to retry a source of `sourceLen` bytes at, after a parse into
// a buffer of `currentBytes` returned 0: each retry factor's size, capped,
// keeping only sizes larger than the buffer that already failed.
function _retrySizes(sourceLen, currentBytes) {
  const sizes = [];
  let last = currentBytes;
  for (const f of RETRY_FACTORS) {
    const size = Math.min(HEADER_SIZE + sourceLen * f, MAX_BUFFER_BYTES);
    if (size > last) { sizes.push(size); last = size; }
  }
  return sizes;
}

// Ensure sharedBuffer has at least `totalBytes` capacity.  Used when the
// Zig side reports an exact needed size and we don't want to re-apply the
// 30x heuristic on top of an already-exact number.  Previously both retry
// paths (parseFile, parseAndLintFile) passed a raw byte count to
// ensureBuffer(sourceLen), which tripled the allocation to ~30x the
// reported need — a 4 MB need ballooned sharedBuffer to 120 MB and
// that ArrayBuffer stuck around for the whole process.
function ensureBufferBytes(totalBytes) {
  const minSize = Math.max(totalBytes, DEFAULT_BUFFER_SIZE);
  // Grow-only: never shrink. AstView wraps sharedBuffer directly (returned by
  // parse/parseSource/parseAndLintNative); shrinking would orphan the buffer
  // any caller is reading from. Staying at the high-water mark costs at most
  // one large allocation per corpus.
  if (!sharedBuffer || sharedBuffer.byteLength < minSize) {
    sharedBuffer = new ArrayBuffer(minSize);
  }
  return sharedBuffer;
}

// ── Language enum ────────────────────────────────────────────────

const LANG = { js: 0, ts: 1, jsx: 2, tsx: 3, dts: 4 };

function detectLang(filename) {
  if (filename.endsWith(".tsx")) return LANG.tsx;
  if (filename.endsWith(".d.ts")) return LANG.dts;
  if (filename.endsWith(".ts") || filename.endsWith(".mts") || filename.endsWith(".cts")) return LANG.ts;
  if (filename.endsWith(".jsx")) return LANG.jsx;
  return LANG.js;
}

// ── Shared helpers ──────────────────────────────────────────────

const _encoder = new TextEncoder();
const _decoder = new TextDecoder();
let _cachedTagNames = null;

// Persistent output buffer — grown as needed, never shrunk (high-water-mark).
let _lintOutBuf = new ArrayBuffer(64 * 1024);

/**
 * Encode a source string into the shared parse buffer.
 * Returns { buf, sourceStart, sourceLen }.
 */
function _encodeSource(source, factor) {
  const reservedLen = source.length + 128;
  let buf = ensureBuffer(reservedLen, factor);
  let sourceStart = buf.byteLength - reservedLen;
  const { read, written } = _encoder.encodeInto(source, new Uint8Array(buf, sourceStart, reservedLen));
  if (read === source.length) {
    return { buf, sourceStart, sourceLen: written };
  }
  const encoded = _encoder.encode(source);
  buf = ensureBuffer(encoded.byteLength, factor);
  sourceStart = buf.byteLength - encoded.byteLength;
  new Uint8Array(buf).set(encoded, sourceStart);
  return { buf, sourceStart, sourceLen: encoded.byteLength };
}

// Encode `source` into the shared buffer and run `run(buf, sourceStart,
// sourceLen)`; when it returns 0 (out of room), re-encode into a larger
// buffer and run again at each retry size.
function _parseSourceGrowing(source, run) {
  let enc = _encodeSource(source);
  let bytesUsed = run(enc.buf, enc.sourceStart, enc.sourceLen);
  for (const size of _retrySizes(enc.sourceLen, enc.buf.byteLength)) {
    if (bytesUsed !== 0) break;
    ensureBufferBytes(size);
    enc = _encodeSource(source, (size - HEADER_SIZE) / enc.sourceLen);
    bytesUsed = run(enc.buf, enc.sourceStart, enc.sourceLen);
  }
  return { ...enc, bytesUsed };
}

/**
 * Parse packed binary diagnostics from the lint output buffer.
 * If srcBytes is provided, each diag includes line/col.
 */
// Cache native rule names for index→name mapping
let _nativeRuleNames = null;

function _getNativeRuleNames() {
  if (_nativeRuleNames) return _nativeRuleNames;
  const rules = getNativeRules();
  _nativeRuleNames = new Array(rules.size);
  for (const [name, info] of rules) _nativeRuleNames[info.index] = name;
  return _nativeRuleNames;
}

/**
 * Parse compact binary diagnostics.  Wire format per diag (LE):
 *   u16 rule_index, u32 span_start, u32 span_end, u8 flags  [11 bytes base]
 *     flags bits 0-1 = severity (1=warn, 2=error)
 *     flag  bit  2   = has_fix
 *     flag  bit  3   = has_message_id
 *     flag  bit  4   = has_message_data
 *     flag  bit  5   = has_suggestions
 *   if has_message_id:   u8 msg_id_len + bytes
 *   if has_fix:          u32 fix_start + u32 fix_end + u16 text_len + text bytes
 *   if has_message_data: u8 count, then per entry: u8 key_len + key bytes,
 *                                                   u16 val_len + val bytes
 *   if has_suggestions:  u8 count, then per entry:
 *                          u8 msg_id_len + bytes,
 *                          u32 fix_start + u32 fix_end + u16 text_len + text bytes
 *
 * span_end is needed so we can compute endLine/endColumn — without it the
 * differential vs ESLint reports every diag as a field mismatch.  message_id
 * lets the JS side hydrate `messageId` and look up the human-readable
 * `message` template from rule.meta.messages.
 */
function _parseDiags(bytesWritten, srcBytes) {
  if (bytesWritten < 4) return [];
  const dv = new DataView(_lintOutBuf);
  const count = dv.getUint32(0, true);
  const ruleNames = _getNativeRuleNames();
  const diags = [];
  // Precompute line-starts ONCE per file so per-diag line/col is a binary
  // search (O(log L)) instead of a per-diag full scan (O(offset)).
  const lineStarts = srcBytes ? _buildLineStarts(srcBytes) : null;
  const td = new TextDecoder();
  let pos = 4;
  for (let i = 0; i < count; i++) {
    if (pos + 11 > bytesWritten) break;
    const ruleIndex = dv.getUint16(pos, true);    pos += 2;
    const offset    = dv.getUint32(pos, true);    pos += 4;
    const endOffset = dv.getUint32(pos, true);    pos += 4;
    const flags     = dv.getUint8(pos);           pos += 1;
    const severity  = flags & 0x03;
    const hasFix    = (flags & 0x04) !== 0;
    const hasMsgId  = (flags & 0x08) !== 0;
    const hasData   = (flags & 0x10) !== 0;
    const hasSugg   = (flags & 0x20) !== 0;
    const ruleName  = ruleNames[ruleIndex] || `native-rule-${ruleIndex}`;
    const diag = { offset, endOffset, severity, ruleName };
    if (lineStarts) {
      const lc = _offsetToLineCol(lineStarts, offset, srcBytes);
      diag.line = lc.line;
      diag.col = lc.col;
      const ec = _offsetToLineCol(lineStarts, endOffset, srcBytes);
      diag.endLine = ec.line;
      diag.endCol = ec.col;
    }
    if (hasMsgId) {
      if (pos + 1 > bytesWritten) break;
      const mlen = dv.getUint8(pos); pos += 1;
      if (pos + mlen > bytesWritten) break;
      const mBytes = new Uint8Array(_lintOutBuf, pos, mlen); pos += mlen;
      diag.messageId = td.decode(mBytes);
    }
    if (hasFix) {
      if (pos + 10 > bytesWritten) break;
      const fixStart   = dv.getUint32(pos, true);     pos += 4;
      const fixEnd     = dv.getUint32(pos, true);     pos += 4;
      const fixTextLen = dv.getUint16(pos, true);     pos += 2;
      if (pos + fixTextLen > bytesWritten) break;
      const fixTextBytes = new Uint8Array(_lintOutBuf, pos, fixTextLen); pos += fixTextLen;
      diag.fix = { range: [fixStart, fixEnd], text: td.decode(fixTextBytes) };
    }
    if (hasData) {
      if (pos + 1 > bytesWritten) break;
      const count = dv.getUint8(pos); pos += 1;
      const data = {};
      for (let j = 0; j < count; j++) {
        if (pos + 1 > bytesWritten) break;
        const klen = dv.getUint8(pos); pos += 1;
        if (pos + klen + 2 > bytesWritten) break;
        const kBytes = new Uint8Array(_lintOutBuf, pos, klen); pos += klen;
        const vlen = dv.getUint16(pos, true); pos += 2;
        if (pos + vlen > bytesWritten) break;
        const vBytes = new Uint8Array(_lintOutBuf, pos, vlen); pos += vlen;
        data[td.decode(kBytes)] = td.decode(vBytes);
      }
      diag.data = data;
    }
    if (hasSugg) {
      if (pos + 1 > bytesWritten) break;
      const count = dv.getUint8(pos); pos += 1;
      const suggestions = [];
      for (let j = 0; j < count; j++) {
        if (pos + 1 > bytesWritten) break;
        const mlen = dv.getUint8(pos); pos += 1;
        if (pos + mlen + 10 > bytesWritten) break;
        const mBytes = new Uint8Array(_lintOutBuf, pos, mlen); pos += mlen;
        const messageId = td.decode(mBytes);
        const fixStart = dv.getUint32(pos, true); pos += 4;
        const fixEnd   = dv.getUint32(pos, true); pos += 4;
        const tlen     = dv.getUint16(pos, true); pos += 2;
        if (pos + tlen > bytesWritten) break;
        const tBytes = new Uint8Array(_lintOutBuf, pos, tlen); pos += tlen;
        suggestions.push({ messageId, fix: { range: [fixStart, fixEnd], text: td.decode(tBytes) } });
      }
      if (suggestions.length > 0) diag.suggestions = suggestions;
    }
    diags.push(diag);
  }
  return diags;
}

/** Build a sorted Uint32Array of byte offsets where each line starts.
 *  Line terminators recognised: LF (\n), CR (\r), CRLF (\r\n as one),
 *  U+2028 (LINE SEPARATOR, E2 80 A8 in UTF-8), U+2029 (PARAGRAPH SEPARATOR,
 *  E2 80 A9).  Matches the ECMAScript LineTerminator definition that
 *  ESLint's reporting uses. */
function _buildLineStarts(bytes) {
  // Two-pass: first count line terminators to size the typed array, then
  // fill it.  Both passes use the same predicate so the second writes
  // exactly `count` entries.
  const len = bytes.length;
  let count = 1; // line 1 starts at offset 0
  for (let i = 0; i < len; i++) {
    const b = bytes[i];
    if (b === 10) count++;                                     // LF
    else if (b === 13) {
      count++;
      if (i + 1 < len && bytes[i + 1] === 10) i++;             // CRLF — single terminator
    }
    else if (b === 0xE2 && i + 2 < len && bytes[i + 1] === 0x80
             && (bytes[i + 2] === 0xA8 || bytes[i + 2] === 0xA9)) {
      count++; i += 2;
    }
  }
  const starts = new Uint32Array(count);
  let idx = 1;
  starts[0] = 0;
  for (let i = 0; i < len; i++) {
    const b = bytes[i];
    if (b === 10) { starts[idx++] = i + 1; }
    else if (b === 13) {
      if (i + 1 < len && bytes[i + 1] === 10) { starts[idx++] = i + 2; i++; }
      else { starts[idx++] = i + 1; }
    }
    else if (b === 0xE2 && i + 2 < len && bytes[i + 1] === 0x80
             && (bytes[i + 2] === 0xA8 || bytes[i + 2] === 0xA9)) {
      starts[idx++] = i + 3; i += 2;
    }
  }
  return starts;
}

/** Binary-search the line-start at or before `offset`; return 1-based
 *  line + 0-based col.  When `bytes` is provided, col is counted in
 *  UTF-16 code units (matches ESTree / ESLint's `loc.column` convention)
 *  instead of UTF-8 bytes.  Non-ASCII BMP codepoints stay 1 col;
 *  supplementary-plane codepoints (4-byte UTF-8) count as 2 cols (the
 *  surrogate pair). */
function _offsetToLineCol(lineStarts, offset, bytes) {
  let lo = 0, hi = lineStarts.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >>> 1;
    if (lineStarts[mid] <= offset) lo = mid;
    else hi = mid - 1;
  }
  const lineStart = lineStarts[lo];
  if (!bytes) return { line: lo + 1, col: offset - lineStart };
  // Fast path: scan only when the line contains any non-ASCII byte
  // between lineStart and offset.  ASCII-only is the dominant case.
  let col = 0;
  let i = lineStart;
  const end = offset > bytes.length ? bytes.length : offset;
  while (i < end) {
    const b = bytes[i];
    if (b < 0x80) {
      col++; i++;
    } else if ((b & 0xE0) === 0xC0) {
      col++; i += 2;
    } else if ((b & 0xF0) === 0xE0) {
      col++; i += 3;
    } else if ((b & 0xF8) === 0xF0) {
      // 4-byte UTF-8 → surrogate pair (2 UTF-16 units). A span endpoint may
      // land between the two surrogates — no-misleading-character-class reports
      // ZWJ sequences at surrogate granularity. Count one unit for the partial.
      if (i + 4 > end) { col += (end - i >= 2) ? 1 : 0; i = end; }
      else { col += 2; i += 4; }
    } else {
      col++; i++;
    }
  }
  return { line: lo + 1, col };
}

/**
 * Read the parse error the native parser recorded in a freshly written
 * buffer. Returns null when the source parsed, otherwise the earliest error:
 * { message, line (1-based), column (1-based, UTF-16 units), offset (UTF-8
 * byte offset into the source), count (number of parse errors) }.
 *
 * Must run before the shared buffer is reused by another parse.
 */
function _readParseError(buf) {
  const dv = new DataView(buf);
  const count = dv.getUint32(H_PARSE_ERROR_COUNT, true);
  if (count === 0) return null;
  const offset = dv.getUint32(H_PARSE_ERROR_OFFSET, true);
  const msgOff = dv.getUint32(H_PARSE_ERROR_MESSAGE_OFFSET, true);
  const msgLen = dv.getUint32(H_PARSE_ERROR_MESSAGE_LEN, true);
  // slice(): TextDecoder rejects views over a SharedArrayBuffer.
  const message = msgLen > 0
    ? _decoder.decode(new Uint8Array(buf, msgOff, msgLen).slice())
    : "Syntax error";
  const srcBytes = new Uint8Array(buf, dv.getUint32(H_SOURCE_OFFSET, true), dv.getUint32(H_SOURCE_LEN, true));
  const { line, col } = _offsetToLineCol(_buildLineStarts(srcBytes), offset, srcBytes);
  return { message, line, column: col + 1, offset, count };
}

/** Wrap a freshly written buffer in an AstView carrying its parse error. */
function _newAstView(buf) {
  const view = new AstView(buf);
  view.parseError = _readParseError(buf);
  return view;
}

function _ensureLintOutBuf(sourceLen) {
  const needed = Math.max(sourceLen * 4 + 4096, 64 * 1024);
  if (_lintOutBuf.byteLength < needed) {
    _lintOutBuf = new ArrayBuffer(needed * 2);
  }
}

function getTagNames() {
  if (_cachedTagNames) return _cachedTagNames;
  const b = loadBinding();
  const count = b.tagCount();
  _cachedTagNames = new Array(count);
  for (let i = 0; i < count; i++) {
    _cachedTagNames[i] = b.tagName(i);
  }
  setTagNames(_cachedTagNames);
  return _cachedTagNames;
}

// ── Public API ───────────────────────────────────────────────────

/**
 * ESLint's default sourceType for a file (flat config): "commonjs" for .cjs,
 * "module" for everything else. The lint API parses with it so a file only
 * gets a parse error where ESLint would report one.
 */
function sourceTypeForFile(filename) {
  return filename && filename.endsWith(".cjs") ? "commonjs" : "module";
}

/** Source-type bits of the native `lang` argument: bit 7 module, bit 6 globalReturn. */
function _sourceTypeBits(sourceType) {
  if (sourceType === "module") return 0x80;
  if (sourceType === "commonjs") return 0x40;
  return 0;
}

function detectIsModule(filename) {
  if (!filename) return false;
  return filename.endsWith(".mjs") || filename.endsWith(".mts") ||
    filename.endsWith(".module.js") || filename.endsWith(".module.ts");
}

function parseSource(source, options = {}) {
  const b = loadBinding();
  const lang = options.lang
    ? LANG[options.lang] ?? LANG.js
    : options.filename ? detectLang(options.filename) : LANG.js;

  // Bit 7 of the lang byte signals is_module; bit 6 signals globalReturn
  // (parserOptions.ecmaFeatures.globalReturn — Node-CJS / RequireJS style
  // top-level wrapped in a function). In globalReturn mode the parser emits
  // a synthetic outer GLOBAL scope above the program scope so user-declared
  // top-level vars stay inside the function-like inner, not the global.
  const isModule = options.sourceType === "module" ||
    (options.sourceType !== "script" && options.sourceType !== "commonjs" && detectIsModule(options.filename));
  // sourceType: "commonjs" is equivalent to script + globalReturn (ESLint's
  // espree convention — the file is wrapped in a CommonJS function shell).
  const globalReturn = options.sourceType === "commonjs" ||
    !!(options.parserOptions &&
       options.parserOptions.ecmaFeatures &&
       options.parserOptions.ecmaFeatures.globalReturn);
  const langWithFlag = lang | (isModule ? 0x80 : 0) | (globalReturn ? 0x40 : 0);

  // Pass globals as null-separated UTF-8 bytes so Zig pre-declares them in scope 0,
  // making scope.through exact without JS post-processing.
  const globals = options.globals;
  const globalsU8 = globals && globals.length > 0 ? Buffer.from(globals.join('\0'), 'utf8') : null;
  const { buf, bytesUsed } = _parseSourceGrowing(source, (buf, sourceStart, sourceLen) => globalsU8
    ? b.parse(buf, sourceStart, sourceLen, langWithFlag, globalsU8)
    : b.parse(buf, sourceStart, sourceLen, langWithFlag));
  if (bytesUsed === 0) throw new Error("ez: parse failed (buffer too small or invalid source)");

  getTagNames();
  // Allow caller to override source_type in the header (offset 84).
  // Needed when parsing script-mode code (sourceType: "script").
  if (options.sourceType === "script") {
    new DataView(buf).setUint32(H_SOURCE_TYPE, 0, true);
  } else if (options.sourceType === "module") {
    new DataView(buf).setUint32(H_SOURCE_TYPE, 1, true);
  }
  const view = _newAstView(buf);
  // Stash the exact base language the buffer was parsed with so the type-aware
  // bridge (ts-type-facade) parses identically when it must fall back to a fresh
  // parse — guaranteeing node-index alignment.
  view._lang = lang;
  // Tag this parse so the type facade can REUSE it instead of re-parsing (the
  // native side stashed tree+sem during the parse). Generation-matched so a
  // stale stash (shared buffer reuse) is detected and the facade re-parses.
  _tagParseForReuse(view);
  return view;
}

let _parseGen = 0;
let _typeFFI;
let _typeFFITried = false;
function _tagParseForReuse(view) {
  if (!_typeFFITried) { _typeFFITried = true; try { _typeFFI = require("./type-ffi"); } catch { _typeFFI = null; } }
  if (!_typeFFI || !_typeFFI.isAvailable()) return;
  _parseGen = (_parseGen + 1) >>> 0;
  if (_parseGen === 0) _parseGen = 1; // 0 means "no reuse"
  try { _typeFFI.tagLast(_parseGen); view._parseGen = _parseGen; } catch {}
}

function parse(filePath, options = {}) {
  const b = loadBinding();
  const lang = options.lang ? LANG[options.lang] ?? LANG.js : detectLang(filePath);

  // Same upfront-stat heuristic as parseAndLintNative — AST is ~30× source
  // and the buf-too-small needed-hint protocol only covers source overrun,
  // not AST overrun, so the grow-and-retry path can't recover from a too-
  // tight initial allocation on big files.
  let stat;
  try { stat = fs.statSync(filePath); } catch (_) { stat = null; }
  if (stat && stat.size > 0) {
    const wanted = Math.max(DEFAULT_BUFFER_SIZE, stat.size * DEFAULT_FACTOR + HEADER_SIZE);
    if (!sharedBuffer || sharedBuffer.byteLength < wanted) {
      sharedBuffer = ensureBufferBytes(wanted);
    }
  }
  // options.sourceType: "module" | "commonjs" | "script" (default script).
  const langWithFlag = lang | _sourceTypeBits(options.sourceType);
  let buf = sharedBuffer || ensureBufferBytes(DEFAULT_BUFFER_SIZE);
  let bytesUsed = b.parseFile(buf, filePath, langWithFlag);
  if (bytesUsed === 0) {
    const needed = new DataView(buf).getUint32(0, true);
    if (needed > 0 && needed + HEADER_SIZE > buf.byteLength) {
      buf = ensureBufferBytes(needed * DEFAULT_FACTOR + HEADER_SIZE);
      sharedBuffer = buf;
      bytesUsed = b.parseFile(buf, filePath, langWithFlag);
    }
    // Out of room for the AST: grow and retry (see RETRY_FACTORS).
    for (const size of _retrySizes(stat ? stat.size : 0, buf.byteLength)) {
      if (bytesUsed !== 0) break;
      buf = sharedBuffer = ensureBufferBytes(size);
      bytesUsed = b.parseFile(buf, filePath, langWithFlag);
    }
    if (bytesUsed === 0) throw new Error(`ez: parse failed: ${filePath}`);
  }
  sharedBuffer = buf;
  getTagNames();
  return _newAstView(buf);
}

function resetBuffer() {
  resetView();
}

function lintSourceNative(source, options = {}) {
  const b = loadBinding();
  const lang = options.lang
    ? LANG[options.lang] ?? LANG.js
    : options.filename ? detectLang(options.filename) : LANG.js;

  // Forward sourceType — bit 7 of lang_val encodes module mode in
  // napi.lint (mirroring parseAndLint), bit 6 globalReturn.  Top-level
  // await / for-await / await-using only parse in module mode; CommonJS
  // top-level `return` only with globalReturn.
  const isModule = options.sourceType === "module" ||
    (options.sourceType !== "script" && options.sourceType !== "commonjs" && detectIsModule(options.filename));
  const langWithFlag = lang | (isModule ? 0x80 : 0) | (options.sourceType === "commonjs" ? 0x40 : 0);

  const { buf, sourceStart, sourceLen } = _encodeSource(source);
  _ensureLintOutBuf(sourceLen);

  let configBuf;
  if (options.config instanceof Uint8Array) {
    configBuf = options.config;
  } else if (options.rules) {
    // Build a native config from the rules object so options (hoist, allow, etc.) are honoured.
    configBuf = buildNativeConfig({ rules: options.rules });
  }
  // Pass the absolute file path when available so cross-module type resolution
  // (ModuleCache) activates in the native linter.
  const filePath = options.filename ?? "";
  const bytesWritten = (filePath && b.lintWithPath)
    ? b.lintWithPath(buf, sourceStart, sourceLen, langWithFlag, _lintOutBuf, configBuf, filePath)
    : b.lint(buf, sourceStart, sourceLen, langWithFlag, _lintOutBuf, configBuf);
  const srcBytes = new Uint8Array(buf, sourceStart, sourceLen);
  return _parseDiags(bytesWritten, srcBytes);
}

function parseAndLintSource(source, options = {}) {
  const b = loadBinding();
  const lang = options.lang
    ? LANG[options.lang] ?? LANG.js
    : options.filename ? detectLang(options.filename) : LANG.js;

  const isModule = options.sourceType === "module" ||
    (options.sourceType !== "script" && detectIsModule(options.filename));
  const langWithFlag = lang | (isModule ? 0x80 : 0);

  let configBuf;
  if (options.config instanceof Uint8Array) {
    configBuf = options.config;
  } else if (options.rules) {
    configBuf = buildNativeConfig({ rules: options.rules });
  }

  const globals = options.globals;
  const globalsU8 = globals && globals.length > 0 ? Buffer.from(globals.join('\0'), 'utf8') : null;
  const { buf, sourceStart, sourceLen, bytesUsed } = _parseSourceGrowing(source, (buf, sourceStart, sourceLen) => {
    _ensureLintOutBuf(sourceLen);
    return globalsU8
      ? b.parseAndLint(buf, sourceStart, sourceLen, langWithFlag, _lintOutBuf, configBuf, globalsU8)
      : b.parseAndLint(buf, sourceStart, sourceLen, langWithFlag, _lintOutBuf, configBuf);
  });
  if (bytesUsed === 0) throw new Error("ez: parseAndLintSource failed (buffer too small or invalid source)");

  getTagNames();
  if (options.sourceType === "script") new DataView(buf).setUint32(H_SOURCE_TYPE, 0, true);
  else if (options.sourceType === "module") new DataView(buf).setUint32(H_SOURCE_TYPE, 1, true);

  const srcBytes = new Uint8Array(buf, sourceStart, sourceLen);
  const diags = _parseDiags(bytesUsed, srcBytes);
  return { ast: _newAstView(buf), diags };
}

/**
 * Encode source string into a caller-provided buffer (ArrayBuffer or SharedArrayBuffer).
 * Returns { sourceStart, sourceLen }.
 */
function _encodeSourceInto(source, buf) {
  const reservedLen = source.length + 128;
  if (buf.byteLength < HEADER_SIZE + reservedLen) {
    // Caller must pre-allocate large enough buffer
    throw new Error(`ez: target buffer too small (${buf.byteLength} < ${HEADER_SIZE + reservedLen})`);
  }
  let sourceStart = buf.byteLength - reservedLen;
  const { read, written } = _encoder.encodeInto(source, new Uint8Array(buf, sourceStart, reservedLen));
  if (read === source.length) return { sourceStart, sourceLen: written };
  // Multi-byte: encoded length > source.length (CJK/emoji)
  const encoded = _encoder.encode(source);
  sourceStart = buf.byteLength - encoded.byteLength;
  if (sourceStart < HEADER_SIZE) throw new Error("ez: target buffer too small for encoded source");
  new Uint8Array(buf).set(encoded, sourceStart);
  return { sourceStart, sourceLen: encoded.byteLength };
}

/**
 * Parse source into a caller-provided buffer (ArrayBuffer or SharedArrayBuffer).
 * The buffer must be pre-allocated large enough (use SAB_SIZE = 4MB for test cases).
 * Returns { ast: AstView, sourceStart, sourceLen }.
 */
function parseSourceIntoBuffer(source, targetBuf, options = {}) {
  const b = loadBinding();
  const lang = options.lang
    ? LANG[options.lang] ?? LANG.js
    : options.filename ? detectLang(options.filename) : LANG.js;

  const isModule = options.sourceType === "module" ||
    (options.sourceType !== "script" && detectIsModule(options.filename));
  const langWithFlag = lang | (isModule ? 0x80 : 0);

  const { sourceStart, sourceLen } = _encodeSourceInto(source, targetBuf);

  let bytesUsed;
  const globals = options.globals;
  if (globals && globals.length > 0) {
    const globalsU8 = Buffer.from(globals.join('\0'), 'utf8');
    bytesUsed = b.parse(targetBuf, sourceStart, sourceLen, langWithFlag, globalsU8);
  } else {
    bytesUsed = b.parse(targetBuf, sourceStart, sourceLen, langWithFlag);
  }
  if (bytesUsed === 0) throw new Error("ez: parseSourceIntoBuffer failed (buffer too small or invalid source)");

  getTagNames();
  if (options.sourceType === "script") new DataView(targetBuf).setUint32(H_SOURCE_TYPE, 0, true);
  else if (options.sourceType === "module") new DataView(targetBuf).setUint32(H_SOURCE_TYPE, 1, true);
  return { ast: _newAstView(targetBuf), sourceStart, sourceLen };
}

/**
 * Parse + native lint source into a caller-provided buffer (ArrayBuffer or SharedArrayBuffer).
 * Native diagnostics go into the module-level _lintOutBuf (caller reads them immediately).
 * Returns { ast: AstView, diags, sourceStart, sourceLen }.
 */
function parseAndLintSourceIntoBuffer(source, targetBuf, options = {}) {
  const b = loadBinding();
  const lang = options.lang
    ? LANG[options.lang] ?? LANG.js
    : options.filename ? detectLang(options.filename) : LANG.js;

  const isModule = options.sourceType === "module" ||
    (options.sourceType !== "script" && detectIsModule(options.filename));
  const langWithFlag = lang | (isModule ? 0x80 : 0);

  const { sourceStart, sourceLen } = _encodeSourceInto(source, targetBuf);
  _ensureLintOutBuf(sourceLen);

  let configBuf;
  if (options.config instanceof Uint8Array) {
    configBuf = options.config;
  } else if (options.rules) {
    configBuf = buildNativeConfig({ rules: options.rules });
  }

  const globals = options.globals;
  let bytesUsed;
  if (globals && globals.length > 0) {
    const globalsU8 = Buffer.from(globals.join('\0'), 'utf8');
    bytesUsed = b.parseAndLint(targetBuf, sourceStart, sourceLen, langWithFlag, _lintOutBuf, configBuf, globalsU8);
  } else {
    bytesUsed = b.parseAndLint(targetBuf, sourceStart, sourceLen, langWithFlag, _lintOutBuf, configBuf);
  }
  if (bytesUsed === 0) throw new Error("ez: parseAndLintSourceIntoBuffer failed (buffer too small or invalid source)");

  getTagNames();
  if (options.sourceType === "script") new DataView(targetBuf).setUint32(H_SOURCE_TYPE, 0, true);
  else if (options.sourceType === "module") new DataView(targetBuf).setUint32(H_SOURCE_TYPE, 1, true);

  const srcBytes = new Uint8Array(targetBuf, sourceStart, sourceLen);
  const diags = _parseDiags(bytesUsed, srcBytes);
  return { ast: _newAstView(targetBuf), diags, sourceStart, sourceLen };
}

function parseAndLintNative(filePath, options = {}) {
  const b = loadBinding();
  const lang = options.lang ? LANG[options.lang] ?? LANG.js : detectLang(filePath);

  if (_lintOutBuf.byteLength < 64 * 1024) _lintOutBuf = new ArrayBuffer(128 * 1024);

  const configBuf = options.config instanceof Uint8Array ? options.config : undefined;
  // The AST is roughly 30× the source size for our buffer layout.
  // Stat upfront so the first NAPI call has enough headroom to avoid the
  // grow-and-retry round trip on big files.  AST overrun isn't reported in
  // the buf[0] needed-hint protocol — only source-too-small is — so the
  // retry path can't recover from a too-tight initial allocation.
  let stat;
  try { stat = fs.statSync(filePath); } catch (_) { stat = null; }
  if (stat && stat.size > 0) {
    const wanted = Math.max(DEFAULT_BUFFER_SIZE, stat.size * DEFAULT_FACTOR + HEADER_SIZE);
    if (!sharedBuffer || sharedBuffer.byteLength < wanted) {
      sharedBuffer = ensureBufferBytes(wanted);
    }
  }
  // options.sourceType: "module" | "commonjs" | "script" (default script).
  // options.lintOnParseError: run native rules even if the file has parse
  // errors (bit 8), for files the user parses with a custom parser.
  const langWithFlag = lang | _sourceTypeBits(options.sourceType) | (options.lintOnParseError ? 0x100 : 0);
  let buf = sharedBuffer || ensureBufferBytes(DEFAULT_BUFFER_SIZE);
  let bytesUsed = b.parseAndLintFile(buf, filePath, langWithFlag, _lintOutBuf, configBuf);
  if (bytesUsed === 0) {
    const needed = new DataView(buf).getUint32(0, true);
    if (needed > 0 && needed + HEADER_SIZE > buf.byteLength) {
      // Use the same 32× heuristic on the retry too — `needed` here is the
      // source file size, not the AST size; growing to source+HEADER alone
      // would overflow on the actual parse.
      buf = ensureBufferBytes(needed * DEFAULT_FACTOR + HEADER_SIZE);
      sharedBuffer = buf;
      bytesUsed = b.parseAndLintFile(buf, filePath, langWithFlag, _lintOutBuf, configBuf);
    }
    // Out of room for the AST: grow and retry (see RETRY_FACTORS).
    for (const size of _retrySizes(stat ? stat.size : 0, buf.byteLength)) {
      if (bytesUsed !== 0) break;
      buf = sharedBuffer = ensureBufferBytes(size);
      bytesUsed = b.parseAndLintFile(buf, filePath, langWithFlag, _lintOutBuf, configBuf);
    }
    if (bytesUsed === 0) throw new Error(`ez: parseAndLintNative failed: ${filePath}`);
  }
  sharedBuffer = buf;
  getTagNames();

  const dv0 = new DataView(buf);
  const sourceLen = dv0.getUint32(H_SOURCE_LEN, true);
  const sourceStart = dv0.getUint32(H_SOURCE_OFFSET, true);

  const ast = _newAstView(buf);
  const srcBytes = new Uint8Array(buf, sourceStart, sourceLen);
  const diags = _parseDiags(bytesUsed, srcBytes);
  return { ast, diags };
}

// ── Native rule config ───────────────────────────────────────────

let _nativeRulesMap = null;

// Pull the full list from the binding so callers can address rules by
// their canonical names (e.g. "no-useless-assignment") instead of the
// "native-rule-N" fallback strings. Used by the differential test runner
// to filter native diagnostics by rule.
function getNativeRules() {
  if (_nativeRulesMap !== null) return _nativeRulesMap;
  _nativeRulesMap = new Map();
  try {
    const b = loadBinding();
    if (typeof b.getNativeRules === "function") {
      const arr = b.getNativeRules();
      for (let i = 0; i < arr.length; i++) {
        const r = arr[i];
        if (r && r.name) {
          _nativeRulesMap.set(r.name, {
            index: r.index ?? i,
            category: r.category ?? null,
            defaultSeverity: r.defaultSeverity ?? null,
          });
        }
      }
    }
  } catch (_) {
    // Fall through with an empty map if the binding is unavailable.
  }
  return _nativeRulesMap;
}

function buildNativeConfig(configObj) {
  return _encoder.encode(JSON.stringify(configObj));
}

// ── Batch IO functions ───────────────────────────────────────────

const _textDec = new TextDecoder();

/**
 * Decode binary file-list buffer returned by discoverFiles().
 * Format: u32 count, (u16 path_len, u8[] path, u32 size) per entry.
 */
function _decodeFileList(buf) {
  const u8 = new Uint8Array(buf);
  const dv = new DataView(buf);
  const count = dv.getUint32(0, true);
  const paths = new Array(count);
  const sizes = new Uint32Array(count);
  let pos = 4;
  for (let i = 0; i < count; i++) {
    const len = dv.getUint16(pos, true); pos += 2;
    paths[i] = _textDec.decode(u8.subarray(pos, pos + len)); pos += len;
    sizes[i] = dv.getUint32(pos, true); pos += 4;
  }
  return { paths, sizes };
}

/**
 * Discover JS/TS source files under root paths (in Zig — no JS readdirSync).
 * Returns { paths: string[], sizes: Uint32Array }.
 */
function discoverFiles(roots) {
  const b = loadBinding();
  const buf = b.discoverFiles(Array.isArray(roots) ? roots : [roots]);
  return _decodeFileList(buf);
}

/**
 * Lean parse: lex + parse only. No semantic, no traversal arrays, no UTF-16
 * conversion, no node positions. Apples-to-apples vs other parser-only NAPI
 * bindings (oxc-parser parseSync, etc.). Returns the raw bytes-used count
 * from the binding; the caller is responsible for treating the buffer as
 * opaque (no AstView wrapping). For raw throughput measurement.
 */
function parseSourceLean(source, options = {}) {
  const b = loadBinding();
  const lang = options.lang ? LANG[options.lang] ?? LANG.js
    : options.filename ? detectLang(options.filename) : LANG.js;
  const { buf, sourceStart, sourceLen } = _encodeSource(source);
  return b.parseLean(buf, sourceStart, sourceLen, lang);
}

module.exports = { parse, parseSource, sourceTypeForFile, parseSourceLean, parseAndLintSource, parseSourceIntoBuffer, parseAndLintSourceIntoBuffer, parseAndLintNative, lintSourceNative, discoverFiles, getNativeRules, buildNativeConfig, reset: resetBuffer, getTagNames, detectLang, LANG, HEADER_SIZE, MAGIC };
