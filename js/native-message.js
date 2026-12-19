"use strict";

// Keep rendering independent of the native binding so tests can exercise the
// same interpolation as the public API with diagnostics from the wire format.
function renderNativeMessage(template, data) {
  return template.replace(/\{\{\s*(\w+)\s*\}\}/g, (match, key) => data?.[key] ?? match);
}

function escapeHumanOutput(value) {
  return String(value).replace(/[\x00-\x1f\x7f-\x9f]/g, c => {
    if (c === "\n") return "\\n";
    if (c === "\r") return "\\r";
    if (c === "\t") return "\\t";
    return "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0");
  }).replace(/::/g, "\\x3a\\x3a").replace(/##/g, "\\x23\\x23");
}
module.exports = { renderNativeMessage, escapeHumanOutput };
