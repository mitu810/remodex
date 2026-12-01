// Switch file-backed credentials for the local Mac app-server daemon that owns this socket.
const fs = require("node:fs");
const path = require("node:path");
const { execFile } = require("node:child_process");
const { promisify } = require("node:util");
const { createCodexTransport } = require("./codex-transport");
const { createCodexLaunchPlans } = require("./codex-launch");
const {
  accountError, checkSharedCredential, credentialFingerprint, usableCredentialFingerprint, withAccountTransport,
  readInstalledCredential, replaceCodexCredential,
  validateCodexCredentialReplacement, writeInstalledCredential,
} = require("./account-credentials");

const execFileAsync = promisify(execFile);
const unsupported = () => accountError("account_external_runtime",
  "Credential replacement requires a Codex process managed by this bridge.");

function samePath(left, right) {
  try { return fs.realpathSync(left) === fs.realpathSync(right); } catch { return false; }
}

function isLocalSharedCodex({ platform = process.platform, endpoint, home, server }) {
  if (platform !== "darwin" || server?.platformOs !== "macos" || !samePath(server.codexHome, home)) return false;
  const match = /^ws\+unix:\/\/localhost(\/[^?#]+):\/rpc$/.exec(endpoint);
  return !!match && samePath(match[1], path.join(home, "app-server-control", "app-server-control.sock"));
}

function daemonCommands(home, appPath) {
  const env = { ...process.env, CODEX_HOME: home };
  const commands = createCodexLaunchPlans({ env, appPath }).map(plan => plan.command);
  let selected;
  return async operation => {
    for (const command of selected ? [selected] : commands) {
      try {
        const { stdout } = await execFileAsync(command, ["app-server", "daemon", operation],
          { env, timeout: operation === "version" ? 5000 : 30000 });
        if (operation !== "version") return;
        const info = JSON.parse(stdout);
        selected = command;
        return info;
      } catch {
        if (selected) throw accountError("account_daemon_failed", "Codex could not restart the shared account service.");
      }
    }
    throw unsupported();
  };
}

async function requireIdleThreads(rpc) {
  const busy = () => accountError("account_runtime_busy", "Finish active Codex runs and sign-ins before applying a credential.");
  const terminalTurnStatuses = new Set(["completed", "failed", "interrupted"]);
  const seen = new Set();
  let cursor = null;
  do {
    const page = await rpc("thread/loaded/list", { cursor, limit: 16 });
    if (!Array.isArray(page?.data)) throw busy();
    const rows = await Promise.all(page.data.map(threadId => rpc("thread/read", { threadId, includeTurns: false })));
    for (let index = 0; index < rows.length; index += 1) {
      const status = rows[index]?.thread?.status;
      if (["idle", "notLoaded", "systemError"].includes(status?.type)) continue;
      if (status?.type !== "active" || status.activeFlags?.length) throw busy();

      // A previously interrupted turn can remain marked inProgress in the
      // daemon after later turns have completed. The latest turn determines
      // whether this loaded thread can still be executing work.
      const recent = await rpc("thread/turns/list", { threadId: page.data[index], limit: 1 });
      if (!Array.isArray(recent?.data) || recent.data.length !== 1
        || !terminalTurnStatuses.has(recent.data[0]?.status)) throw busy();
    }
    cursor = page.nextCursor;
    if (cursor && (typeof cursor !== "string" || seen.has(cursor))) throw busy();
    seen.add(cursor);
  } while (cursor);
}

async function verifySharedLogin(endpoint, credential) {
  const expected = credentialFingerprint(credential);
  await withAccountTransport(createCodexTransport({ endpoint }), async call => {
    const account = await call("account/read", { refreshToken: false });
    const status = await call("getAuthStatus", { includeToken: true, refreshToken: false });
    if (!expected || usableCredentialFingerprint(account, status) !== expected) {
      throw accountError("account_login_failed", "The shared Codex service could not sign in with this credential.");
    }
    await call("account/rateLimits/read", {});
  });
}

async function prepareSharedAccountSwitch(options) {
  const { home, credential, rpc, appPath, daemon = daemonCommands(home, appPath),
    checkCandidate = checkSharedCredential, verifyLogin = verifySharedLogin,
    checkIdleAfterStart = endpoint => withAccountTransport(createCodexTransport({ endpoint }), requireIdleThreads),
  } = options;
  if (!isLocalSharedCodex(options)) throw unsupported();
  const info = await daemon("version");
  if (info?.status !== "running" || !["pid", "launchd"].includes(info.backend)
    || !samePath(info.socketPath, path.join(home, "app-server-control", "app-server-control.sock"))) throw unsupported();
  const previous = validateCodexCredentialReplacement(home, credential);
  await requireIdleThreads(rpc);
  await checkCandidate(credential, appPath);

  // The supervisor closes its own socket before this runs. Stop the daemon before writing:
  // a still-running account can rotate its tokens during shutdown.
  return async () => {
    try {
      await daemon("stop");
    } catch (error) {
      // A timed-out stop may already have taken effect. Start is idempotent.
      await daemon("start");
      throw error;
    }
    let replaced = false;
    let started = false;
    try {
      if (previous !== readInstalledCredential(home)) {
        throw accountError("account_file_changed", "Codex updated the host credential during the operation. Try again.");
      }
      replaced = replaceCodexCredential(home, credential).restartRequired;
      await daemon("start");
      started = true;
      await verifyLogin(options.endpoint, credential);
    } catch (failure) {
      try {
        if (replaced && readInstalledCredential(home) === credential) {
          if (started) {
            // Desktop users may already have started a turn or signed in independently.
            await checkIdleAfterStart(options.endpoint);
            await daemon("stop");
          }
          writeInstalledCredential(home, credential, previous);
        }
      } finally {
        await daemon("start");
      }
      throw failure;
    }
  };
}

module.exports = { isLocalSharedCodex, prepareSharedAccountSwitch, requireIdleThreads };
