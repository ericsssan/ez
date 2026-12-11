// ezlint Bun.Worker bootstrap.
//
// Receives:
//   { type: "init", rules, languageConfig } — config; warm rule modules + NAPI binding
//   { type: "lint", file, seq }   — lint one file, post back diagnostics + seq
//   { type: "shutdown" }          — exit cleanly
//
// Posts:
//   { type: "ready" }                                   — init done
//   { type: "result", seq, file, diagnostics, error? }  — per-file result
//
// Each worker is a fresh JSC realm — its own GC, its own JIT, its own
// require cache.  The cost paid here (loading 64 rule modules + dlopen'ing
// the NAPI binding) is the per-worker warm-up; subsequent files reuse all
// of that state.

"use strict";

// Static relative require (see lint.js for rationale) so `bun build --compile`
// inlines api.js and its transitive closure into this worker's bundle too.
const { createFileLinter, loadLanguageSettings } = require("../../js/api.js");
const { DESCRIPTORS: CORE_PLUGINS } = require("./recommended-rules.js");

let lintFile = null;

self.onmessage = async (event) => {
  const msg = event.data;
  switch (msg.type) {
    case "init": {
      // _resolveConfig is async (it walks for eslint.config.js); we await
      // before signalling ready so the main thread doesn't dispatch lint
      // tasks before the worker can handle them.
      // The main thread already warned about custom parsers.
      const languageSettings = msg.languageConfig
        ? await loadLanguageSettings(msg.languageConfig.path, msg.languageConfig.baseDir)
        : undefined;
      lintFile = await createFileLinter({
        rules: msg.rules, languageSettings, warnCustomParser: false, noConfigLookup: true, corePlugins: CORE_PLUGINS,
      });
      self.postMessage({ type: "ready" });
      break;
    }
    case "lint": {
      if (!lintFile) {
        self.postMessage({ type: "result", seq: msg.seq, file: msg.file, diagnostics: [], error: "worker not initialized" });
        break;
      }
      try {
        const diagnostics = lintFile(msg.file);
        self.postMessage({ type: "result", seq: msg.seq, file: msg.file, diagnostics });
      } catch (e) {
        self.postMessage({ type: "result", seq: msg.seq, file: msg.file, diagnostics: [], error: e.message || String(e) });
      }
      break;
    }
    case "shutdown": {
      // Bun's Worker exits when the main thread terminates it; the explicit
      // self.close() is just so we cooperate cleanly if the main posts
      // shutdown without immediately calling terminate().
      self.close();
      break;
    }
  }
};
