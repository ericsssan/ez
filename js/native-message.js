"use strict";

// Keep rendering independent of the native binding so tests can exercise the
// same interpolation as the public API with diagnostics from the wire format.
function renderNativeMessage(template, data) {
  return template.replace(/\{\{\s*(\w+)\s*\}\}/g, (match, key) => data?.[key] ?? match);
}

module.exports = { renderNativeMessage };
