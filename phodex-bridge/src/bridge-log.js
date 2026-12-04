// FILE: bridge-log.js
// Purpose: Timestamped bridge logging and relay URL session redaction helpers.
// Layer: Bridge helper
// Exports: bridgeLog, formatBridgeLogLine, redactRelayUrl

function formatBridgeLogLine(message, { prefix = "[remodex]", now = () => new Date() } = {}) {
  return `${now().toISOString()} ${prefix} ${message}`;
}

function bridgeLog(level, message, options = {}) {
  const line = formatBridgeLogLine(message, options);
  if (level === "warn") {
    console.warn(line);
  } else if (level === "error") {
    console.error(line);
  } else {
    console.log(line);
  }
}

// Hides bearer-like relay session ids from bridge logs while keeping host and route shape visible.
function redactRelayUrl(rawUrl) {
  if (typeof rawUrl !== "string" || !rawUrl.trim()) {
    return "[unconfigured-relay]";
  }
  try {
    const parsed = new URL(rawUrl);
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length >= 2 && segments[0] === "relay") {
      segments[1] = "[session]";
      parsed.pathname = `/${segments.join("/")}`;
    } else if (segments.length >= 1) {
      segments[segments.length - 1] = "[session]";
      parsed.pathname = `/${segments.join("/")}`;
    }
    return parsed.toString();
  } catch {
    return "[invalid-relay-url]";
  }
}

module.exports = {
  bridgeLog,
  formatBridgeLogLine,
  redactRelayUrl,
};
