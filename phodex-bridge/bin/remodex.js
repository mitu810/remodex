#!/usr/bin/env node
// FILE: remodex.js
// Purpose: CLI surface for foreground runs, pairing, thread resume and native user services.
// Layer: CLI binary
// Exports: none
// Depends on: ../src

const {
  getMacOSBridgeServiceStatus,
  readMacOSBridgePairingSession,
  printMacOSBridgePairingQr,
  printMacOSBridgeServiceStatus,
  readBridgeConfig,
  resetMacOSBridgePairing,
  restartMacOSBridgeService,
  runMacOSBridgeService,
  startBridge,
  startMacOSBridgeService,
  stopMacOSBridgeService,
  uninstallMacOSBridgeService,
  resetBridgePairing,
  openLastActiveThread,
  watchThreadRollout,
} = require("../src");
const fs = require("node:fs");
const path = require("node:path");
const { version } = require("../package.json");
const { createNativeBridgeService } = require('../src/native-bridge-service');
const { runBridgeService, runForegroundBridge } = require('../src/service-runner');
const {
  resolveBridgeLogsDir,
  resolveBridgeStdoutLogPath,
  resolveBridgeStderrLogPath,
} = require("../src/daemon-state");

const defaultDeps = {
  getMacOSBridgeServiceStatus,
  readMacOSBridgePairingSession,
  printMacOSBridgePairingQr,
  printMacOSBridgeServiceStatus,
  readBridgeConfig,
  resetMacOSBridgePairing,
  restartMacOSBridgeService,
  runMacOSBridgeService,
  startBridge,
  startMacOSBridgeService,
  stopMacOSBridgeService,
  uninstallMacOSBridgeService,
  resetBridgePairing,
  openLastActiveThread,
  watchThreadRollout,
};

if (require.main === module) {
  void runCli();
}

// ─── ENTRY POINT ─────────────────────────────────────────────

// Runs the CLI process and turns expected configuration failures into readable terminal output.
async function runCli({
  mainImpl = main,
  consoleImpl = console,
  exitImpl = process.exit,
} = {}) {
  try {
    await mainImpl();
  } catch (error) {
    const rawMessage = error && typeof error.message === "string"
      ? error.message.trim()
      : String(error || "Command failed");
    const message = rawMessage || "Command failed";
    consoleImpl.error(message.startsWith("[remodex]") ? message : `[remodex] ${message}`);
    exitImpl(1);
  }
}

async function main({
  argv = process.argv,
  platform = process.platform,
  consoleImpl = console,
  exitImpl = process.exit,
  deps = defaultDeps,
} = {}) {
  const { command, jsonOutput, refreshPairing, watchThreadId, logOptions } = parseCliArgs(argv.slice(2));

  if (isVersionCommand(command)) {
    emitVersion({ jsonOutput, consoleImpl });
    return;
  }

  const serviceCommands = ['up', 'start', 'restart', 'stop', 'status', 'qr', 'pair', 'uninstall-service', 'reset-pairing'];
  let service;
  const platformName = platform === 'darwin' ? 'macOS' : platform === 'win32' ? 'Windows' : 'Linux';
  if (serviceCommands.includes(command)) {
    if (!['darwin', 'win32', 'linux'].includes(platform)) {
      consoleImpl.error(`[remodex] Service management is unavailable on ${platform}. Use \`remodex run\` for the foreground bridge.`);
      exitImpl(1);
      return;
    }
    service = platform === 'darwin' ? {
      start: deps.startMacOSBridgeService,
      restart: deps.restartMacOSBridgeService,
      stop: deps.stopMacOSBridgeService,
      uninstall: deps.uninstallMacOSBridgeService,
      resetPairing: deps.resetMacOSBridgePairing,
      status: deps.getMacOSBridgeServiceStatus,
      printStatus: deps.printMacOSBridgeServiceStatus,
      readPairingSession: deps.readMacOSBridgePairingSession,
      printPairingQr: deps.printMacOSBridgePairingQr,
    } : deps.nativeService || createNativeBridgeService({ platform });
  }

  if (command === "up") {
      consoleImpl.log("[remodex] Starting bridge and pairing QR...");
      const result = await service.start({
        waitForPairing: true,
      });
      service.printPairingQr({
        pairingSession: result.pairingSession,
      });
      return;
  }

  if (command === "run") {
    if (platform === 'darwin') deps.startBridge();
    else await (deps.runForegroundBridge || runForegroundBridge)();
    return;
  }

  if (command === "run-service") {
    if (platform === 'darwin') await deps.runMacOSBridgeService();
    else await (deps.runBridgeService || runBridgeService)();
    return;
  }

  if (command === "start") {
    const result = await service.start();
    emitResult({
      payload: {
        ok: true,
        currentVersion: version,
        plistPath: result?.plistPath,
        definitionPath: result?.definitionPath,
        pairingSession: sanitizePairingSessionForOutput(result?.pairingSession),
      },
      message: `[remodex] ${platformName} bridge service is running.`,
      jsonOutput,
      consoleImpl,
    });
    return;
  }

  if (command === "restart") {
    const result = await service.restart();
    emitResult({
      payload: {
        ok: true,
        currentVersion: version,
        plistPath: result?.plistPath,
        definitionPath: result?.definitionPath,
        pairingSession: sanitizePairingSessionForOutput(result?.pairingSession),
      },
      message: `[remodex] ${platformName} bridge service restarted.`,
      jsonOutput,
      consoleImpl,
    });
    return;
  }

  if (command === "qr" || command === "pair") {
    if (refreshPairing && !jsonOutput) consoleImpl.log("[remodex] Restarting bridge for a fresh pairing QR...");
    const result = refreshPairing
      ? await service.restart({ waitForPairing: true })
      : { pairingSession: service.readPairingSession() };
    if (!result.pairingSession) {
      throw new Error("No live pairing QR is available. Check `remodex status`. To renew an expired invitation, run `remodex qr --refresh`.");
    }
    if (jsonOutput) {
      emitJson({
        ok: true,
        currentVersion: version,
        plistPath: result?.plistPath,
        definitionPath: result?.definitionPath,
        pairingSession: result?.pairingSession,
      });
      return;
    }

    service.printPairingQr({
      pairingSession: result.pairingSession,
      includeCopyableCode: true,
    });
    return;
  }

  if (command === "stop") {
    await service.stop();
    emitResult({
      payload: {
        ok: true,
        currentVersion: version,
      },
      message: `[remodex] ${platformName} bridge service stopped.`,
      jsonOutput,
      consoleImpl,
    });
    return;
  }

  if (command === "uninstall-service") {
    const result = await service.uninstall();
    emitResult({
      payload: {
        ok: true,
        currentVersion: version,
        plistPath: result?.plistPath,
        definitionPath: result?.definitionPath,
        removed: result?.removed,
      },
      message: `[remodex] Removed the ${platformName} bridge service. You can now run \`npm uninstall -g remodex\`.`,
      jsonOutput,
      consoleImpl,
    });
    return;
  }

  if (command === "status") {
    if (jsonOutput) {
      emitJson({
        ...sanitizeBridgeServiceStatusForOutput(service.status()),
        currentVersion: version,
      });
      return;
    }
    service.printStatus();
    return;
  }

  if (command === "reset-pairing") {
    try {
        await service.resetPairing();
        emitResult({
          payload: {
            ok: true,
            currentVersion: version,
            platform,
          },
          message: `[remodex] Stopped the ${platformName} bridge service and cleared the saved pairing state. Run \`remodex up\` to pair again.`,
          jsonOutput,
          consoleImpl,
        });
    } catch (error) {
      consoleImpl.error(`[remodex] ${(error && error.message) || "Failed to clear the saved pairing state."}`);
      exitImpl(1);
    }
    return;
  }

  if (command === "resume") {
    try {
      const state = deps.openLastActiveThread();
      emitResult({
        payload: {
          ok: true,
          currentVersion: version,
          threadId: state.threadId,
          source: state.source || "unknown",
        },
        message: `[remodex] Opened last active thread: ${state.threadId} (${state.source || "unknown"})`,
        jsonOutput,
        consoleImpl,
      });
    } catch (error) {
      consoleImpl.error(`[remodex] ${(error && error.message) || "Failed to reopen the last thread."}`);
      exitImpl(1);
    }
    return;
  }

  if (command === "watch") {
    try {
      deps.watchThreadRollout(watchThreadId);
    } catch (error) {
      consoleImpl.error(`[remodex] ${(error && error.message) || "Failed to watch the thread rollout."}`);
      exitImpl(1);
    }
    return;
  }

  if (command === "logs") {
    await runLogsCommand({
      ...logOptions,
      jsonOutput,
      platform,
      consoleImpl,
      exitImpl,
    });
    return;
  }

  consoleImpl.error(`Unknown command: ${command}`);
  consoleImpl.error(
    "Usage: remodex up | remodex run | remodex start | remodex restart | remodex qr [--refresh] | remodex pair [--refresh] | remodex stop | remodex uninstall-service | remodex status | "
    + "remodex logs [--stderr|--update] [--lines N] [--follow] | remodex reset-pairing | remodex resume | remodex watch [threadId] | remodex --version | "
    + "append --json to start/restart/qr/pair/stop/uninstall-service/status/logs/reset-pairing/resume for machine-readable output"
  );
  exitImpl(1);
}

function parseCliArgs(rawArgs) {
  const positionals = [];
  let jsonOutput = false;
  let refreshPairing = false;
  const logOptions = {
    stream: "stdout",
    lines: 80,
    follow: false,
  };

  for (let index = 0; index < rawArgs.length; index += 1) {
    const arg = rawArgs[index];
    if (arg === "--json") {
      jsonOutput = true;
      continue;
    }
    if (arg === "--refresh") {
      refreshPairing = true;
      continue;
    }
    if (arg === "--stderr") {
      logOptions.stream = "stderr";
      continue;
    }
    if (arg === "--update") {
      logOptions.stream = "update";
      continue;
    }
    if (arg === "--follow" || arg === "-f") {
      logOptions.follow = true;
      continue;
    }
    if (arg === "--lines" || arg === "-n") {
      const next = Number(rawArgs[index + 1]);
      if (Number.isFinite(next) && next > 0) {
        logOptions.lines = Math.floor(next);
        index += 1;
      }
      continue;
    }
    if (arg.startsWith("--lines=")) {
      const parsed = Number(arg.slice("--lines=".length));
      if (Number.isFinite(parsed) && parsed > 0) {
        logOptions.lines = Math.floor(parsed);
      }
      continue;
    }

    positionals.push(arg);
  }

  return {
    command: positionals[0] || "up",
    jsonOutput,
    refreshPairing,
    watchThreadId: positionals[1] || "",
    logOptions,
  };
}

function resolveRequestedLogPath(stream) {
  if (stream === "stderr") {
    return resolveBridgeStderrLogPath();
  }
  if (stream === "update") {
    return path.join(resolveBridgeLogsDir(), "bridge-update.log");
  }
  return resolveBridgeStdoutLogPath();
}

function readTailLines(filePath, lineCount) {
  const raw = fs.readFileSync(filePath, "utf8");
  const split = raw.split(/\r?\n/);
  if (split.length > 0 && split[split.length - 1] === "") {
    split.pop();
  }
  return split.slice(-lineCount);
}

async function runLogsCommand({
  stream = "stdout",
  lines = 80,
  follow = false,
  jsonOutput = false,
  platform = process.platform,
  consoleImpl = console,
  exitImpl = process.exit,
} = {}) {
  const logPath = resolveRequestedLogPath(stream);
  if (!fs.existsSync(logPath)) {
    if (jsonOutput) {
      emitJson({ ok: true, path: logPath, exists: false, lines: [] });
      return;
    }
    consoleImpl.log(`[remodex] No ${stream} log file found at: ${logPath}`);
    if (platform === "linux") {
      consoleImpl.log("[remodex] For systemd user logs, run: journalctl --user -u remodex-bridge.service -u remodex-relay.service -n 80 --no-pager");
    }
    return;
  }

  const tailLines = readTailLines(logPath, lines);
  if (jsonOutput && !follow) {
    emitJson({ ok: true, path: logPath, exists: true, lines: tailLines });
    return;
  }

  consoleImpl.log(`[remodex] Showing last ${tailLines.length} line(s) of ${logPath}:`);
  for (const line of tailLines) {
    consoleImpl.log(line);
  }

  if (!follow) {
    return;
  }

  let offset = fs.statSync(logPath).size;
  await new Promise((resolve) => {
    const timer = setInterval(() => {
      try {
        const size = fs.statSync(logPath).size;
        if (size < offset) {
          offset = 0;
        }
        if (size > offset) {
          const fd = fs.openSync(logPath, "r");
          try {
            const buffer = Buffer.alloc(size - offset);
            fs.readSync(fd, buffer, 0, buffer.length, offset);
            offset = size;
            process.stdout.write(buffer.toString("utf8"));
          } finally {
            fs.closeSync(fd);
          }
        }
      } catch (error) {
        if (error.code !== "ENOENT") {
          consoleImpl.error(`[remodex] Failed while following log: ${error.message}`);
          clearInterval(timer);
          exitImpl(1);
          resolve();
        }
      }
    }, 300);

    const stopFollowing = () => {
      clearInterval(timer);
      resolve();
    };
    process.once("SIGINT", stopFollowing);
    process.once("SIGTERM", stopFollowing);
  });
}

function emitVersion({
  jsonOutput = false,
  consoleImpl = console,
} = {}) {
  if (jsonOutput) {
    emitJson({
      currentVersion: version,
    });
    return;
  }

  consoleImpl.log(version);
}

function emitResult({
  payload,
  message,
  jsonOutput = false,
  consoleImpl = console,
} = {}) {
  if (jsonOutput) {
    emitJson(payload);
    return;
  }

  consoleImpl.log(message);
}

function emitJson(payload) {
  process.stdout.write(`${JSON.stringify(payload, null, 2)}\n`);
}

// Keeps machine-readable CLI output useful without exposing relay endpoints or live pairing payloads.
function sanitizeBridgeServiceStatusForOutput(status = {}) {
  const sanitized = {
    ...status,
    daemonConfig: sanitizeDaemonConfigForOutput(status.daemonConfig),
    pairingSession: sanitizePairingSessionForOutput(status.pairingSession),
  };
  return sanitized;
}

function sanitizeDaemonConfigForOutput(config) {
  if (!config || typeof config !== "object") {
    return config || null;
  }
  const { relayUrl, pushServiceUrl, ...rest } = config;
  return {
    ...rest,
    relayConfigured: Boolean(relayUrl),
    pushServiceConfigured: Boolean(pushServiceUrl),
  };
}

function sanitizePairingSessionForOutput(pairingSession) {
  if (!pairingSession || typeof pairingSession !== "object") {
    return pairingSession || null;
  }
  const payload = pairingSession.pairingPayload || {};
  return {
    createdAt: pairingSession.createdAt,
    hasPairingCode: Boolean(pairingSession.pairingCode),
    pairingPayload: {
      v: payload.v,
      expiresAt: payload.expiresAt,
      hasRelay: Boolean(payload.relay),
      hasSessionId: Boolean(payload.sessionId),
      hasMacIdentityPublicKey: Boolean(payload.macIdentityPublicKey),
      displayName: payload.displayName,
    },
  };
}


function isVersionCommand(value) {
  return value === "-v" || value === "--v" || value === "-V" || value === "--version" || value === "version";
}

module.exports = {
  isVersionCommand,
  main,
  runCli,
};
