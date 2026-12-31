"use strict";

// Keep rendering independent of the native binding so tests can exercise the
// same interpolation as the public API with diagnostics from the wire format.
function renderNativeMessage(template, data) {
  return template.replace(/\{\{\s*(\w+)\s*\}\}/g, (match, key) => data?.[key] ?? match);
}

function formatUnionLiterals(spellings, primitive) {
  // Use the JS runtime's value formatting for radix literals, negative zero,
  // and bigint precision. Parse quoted tokens to preserve JS string escapes.
  return JSON.parse(spellings).map(spelling => {
    if (spelling === null) return "template literal type";
    if (primitive === "string") {
      const { expression } = require("espree").parse(spelling, { ecmaVersion: "latest" }).body[0];
      const value = expression.type === "TemplateLiteral" ? expression.quasis[0].value.cooked : expression.value;
      return JSON.stringify(value);
    }
    if (primitive === "boolean") return spelling;
    const negative = spelling.startsWith("-");
    const digits = (negative ? spelling.slice(1) : spelling).replaceAll("_", "");
    if (primitive === "bigint") {
      const value = BigInt(digits.slice(0, -1));
      return `${negative ? -value : value}n`;
    }
    const value = Number(digits);
    return String(negative ? -value : value);
  }).join(" | ");
}

// Escapes control characters, line separators, characters that are invisible or
// change the text direction, and `::` and `##`, which start a command in a CI
// log. `Escaper` in src/cli/lint_output.zig escapes the same.
function escapeHumanOutput(value) {
  return String(value).replace(/[\x00-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2060\u2066-\u2069\ufeff]/g, c => {
    if (c === "\n") return "\\n";
    if (c === "\r") return "\\r";
    if (c === "\t") return "\\t";
    return "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0");
  }).replace(/::/g, "\\x3a\\x3a").replace(/##/g, "\\x23\\x23");
}
module.exports = { renderNativeMessage, formatUnionLiterals, escapeHumanOutput };
