// FILE: swift-slice.js
// Purpose: Fails fast with clear diagnostics when Swift source markers shift during cross-platform tests.
// Layer: Test helper
// Exports: sliceSwiftBetween

const assert = require("node:assert/strict");

function sliceSwiftBetween(source, startMarker, endMarker, label = "Swift snippet") {
  const startIndex = source.indexOf(startMarker);
  assert.notEqual(
    startIndex,
    -1,
    `Missing start marker for ${label}: ${JSON.stringify(startMarker)}`
  );

  const endIndex = source.indexOf(endMarker, startIndex + startMarker.length);
  assert.notEqual(
    endIndex,
    -1,
    `Missing end marker for ${label}: ${JSON.stringify(endMarker)}`
  );

  return source.slice(startIndex, endIndex);
}

module.exports = {
  sliceSwiftBetween,
};
