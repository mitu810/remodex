// FILE: bridge.js
// Purpose: Runs Codex locally, bridges relay traffic, and coordinates desktop refreshes for Codex.app.
// Layer: CLI service
// Exports: startBridge
// Depends on: ws, crypto, os, ./bridge-status, ./codex-desktop-refresher, ./codex-transport, ./rollout-watch, ./voice-handler

const WebSocket = require("ws");
const { constants: bufferConstants } = require("buffer");
const { createHash, randomBytes } = require("crypto");
const { execFile, spawn } = require("child_process");
const fs = require("fs");
const path = require("path");
const os = require("os");
const { promisify } = require("util");
const {
  CodexDesktopRefresher,
  readBridgeConfig,
} = require("./codex-desktop-refresher");
const {
  buildHeartbeatBridgeStatus,
  createBridgeStatusPublisher,
  hasRelayConnectionGoneStale,
} = require("./bridge-status");
const { createCodexTransport } = require("./codex-transport");
const {
  accountError, readLiveAccountIdentity, usableCredentialFingerprint, credentialFingerprint, credentialIdentity,
  createCredentialCheckRecovery, queryCredential, readInstalledCredential, replaceCodexCredential,
} = require("./account-credentials");
const { resolveCodexHome } = require("./codex-home");
const { isLocalSharedCodex, prepareSharedAccountSwitch, requireIdleThreads } = require("./shared-codex-account");
const { createOpenCodeRuntime } = require("./opencode-runtime");
const { createRelayWatchdog } = require("./relay-watchdog");
const {
  createThreadRolloutActivityWatcher,
  findRecentRolloutFileForContextRead,
  resolveSessionsRoot,
} = require("./rollout-watch");
const { printQR } = require("./qr");
const { rememberActiveThread } = require("./session-state");
const { handleDesktopRequest, restartRunningCodexDesktop } = require("./desktop-handler");
const { readDaemonConfig, resolveBridgeLogsDir, writeDaemonConfig } = require("./daemon-state");
const { handleGitRequest } = require("./git-handler");
const { handleThreadContextRequest } = require("./thread-context-handler");
const { handleWorkspaceRequest, isWorkspaceHistoryImageRead, workspaceImageResponseFits } = require("./workspace-handler");
const { sanitizeInlineHistoryImageContentItem } = require("./history-image");
const { handleProjectRequest, isBridgeProjectMethod } = require("./project-handler");
const { handlePetRequest } = require("./pet-handler");
const { createNotificationsHandler } = require("./notifications-handler");
const { createVoiceHandler, resolveVoiceAuth } = require("./voice-handler");
const {
  bridgeHostMetadata, isChatGPTAuthMethod,
  composeSanitizedAuthStatusFromSettledResults,
} = require("./account-status");
const { createBridgePackageVersionStatusReader } = require("./package-version-status");
const { bridgeLog, redactRelayUrl } = require("./bridge-log");
const { readLocalRelayUpdateService, scheduleInstalledBridgeUpdate } = require("./bridge-release");
const { createPushNotificationServiceClient } = require("./push-notification-service-client");
const { createPushNotificationTracker } = require("./push-notification-tracker");
const { resolveCodexGeneratedImagesRoot } = require("./codex-home");
const {
  loadOrCreateBridgeDeviceState,
  rememberLastSeenClientDeviceKind,
  rememberLastSeenPhoneAppVersion,
  resolveBridgeRelaySession,
} = require("./secure-device-state");
const { createBridgeSecureTransport } = require("./secure-transport");
const { createRolloutLiveMirrorController } = require("./rollout-live-mirror");
const {
  buildCompleteThreadReadParams,
  isContextualUserText,
  isThreadTurnStateProbeRequest,
  isUserRoleItem,
  readUserItemText,
  resolveDesktopIpcMethodVersions,
  sanitizeUserRoleItem,
  visibleUserPromptText,
} = require("./desktop-ipc-shared");
const {
  createDesktopIpcActionFollower,
  seedConversationStateFromThreadRead,
} = require("./desktop-ipc-action-follower");
const { createDesktopIpcLiveOwner } = require("./desktop-ipc-live-owner");
const { createThreadRuntimeSettingsStore } = require("./thread-runtime-settings-store");
const { normalizeServiceTier, hasOwn } = require("./codex-runtime-settings");
const {
  APP_SERVER_SOURCE,
  DESKTOP_IPC_SOURCE,
  createThreadActivityProjector,
} = require("./thread-activity-projector");
const { createThreadActivityStore } = require("./thread-activity-store");
const { createThreadListProvenanceEnricher } = require("./thread-list-provenance");
const { createWorktreeOriginEnricher } = require("./worktree-origin");
const { forEachThreadRowInResponse } = require("./thread-row-enrichment");
const { version: bridgePackageVersion = "" } = require("../package.json");
const {
  MINIMUM_SUPPORTED_IOS_APP_VERSION,
  buildCachedIOSAppCompatibilityWarning,
  buildIOSAppCompatibilitySnapshot,
  normalizeVersionString,
} = require("./ios-app-compatibility");
const { createShortPairingCode, SHORT_PAIRING_CODE_LENGTH } = require("./qr");
const {
  JSONL_OLDER_HANDOFF_CURSOR,
  parseSessionJsonlTurns,
  readRecentSessionJsonlCwd,
  readRecentSessionJsonlTurns,
  readSessionJsonlMetadataFromFile,
  readThreadTurnsListPageFromSessionJsonl,
} = require("./session-jsonl-history");
const { buildApplyPatchFileChangeItem } = require("./apply-patch-changes");

const execFileAsync = promisify(execFile);
const MAX_ENDPOINT_REPLY_PLAINTEXT_BYTES = 11 * 1024 * 1024;
const BRIDGE_MANAGED_REQUEST_ID_PREFIX = "bridge-managed-";
const RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES = 4 * 1024 * 1024;
const OPEN_CODE_THREAD_LIST_CURSOR_PREFIX = "remodex-opencode-list-v1:";
const THREAD_LIST_DEFAULT_LIMIT = 100;
const RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS = 24_000;
// Recent-turn window used only when a thread/read payload already exceeds the
// relay soft budget: heavy threads first paint with this many newest turns and
// older history arrives via thread/turns/list pagination. Normal threads are
// never trimmed.
const RELAY_HISTORY_RECENT_TURN_TARGET = 16;
const RELAY_TURNS_LIST_TARGET_BUDGET_MS = 5_500;
const RELAY_TURNS_LIST_BUDGET_RESERVE_MS = 1_000;
const RELAY_TURNS_LIST_MAX_INITIAL_LIMIT = 5;
const RELAY_TURNS_LIST_MAX_OLDER_LIMIT = 20;
const RELAY_TURNS_LIST_SAFE_RETRY_LIMIT = 5;
const RELAY_JSONL_TURNS_LIST_CACHE_TTL_MS = 30_000;
const RELAY_JSONL_LATEST_TURN_MAX_TAIL_BYTES = 512 * 1024;
const RELAY_JSONL_ARTIFACT_CACHE_TTL_MS = 2_000;
const RELAY_JSONL_ARTIFACT_CACHE_MAX_ENTRIES = 128;
// Session cwd is stable for a rollout file, but the same thread can later get a
// newer rollout with a different cwd; cache entries are validated against file identity.
const RELAY_JSONL_THREAD_CWD_CACHE_TTL_MS = 5 * 60_000;
const RELAY_JSONL_THREAD_EMPTY_CWD_CACHE_TTL_MS = 30_000;
const RELAY_JSONL_FAST_FIRST_PAGE_WAIT_MS = 1_500;
// The phone may be backgrounded between the provisional JSONL page and its
// canonical reconciliation. Keep the handoff long enough that a normal
// foreground/reconnect does not turn a coherent first page into a dead cursor.
const RELAY_JSONL_CANONICAL_HANDOFF_TTL_MS = 10 * 60_000;
const RELAY_JSONL_CANONICAL_HANDOFF_MAX_ENTRIES = 32;
const JSONL_CANONICAL_HANDOFF_CURSOR_PREFIX = "remodex-jsonl-handoff-v1:";
const RELAY_JSONL_FULL_ARTIFACT_FALLBACK_MAX_BYTES = Math.max(
  0,
  bufferConstants.MAX_STRING_LENGTH - (8 * 1024 * 1024)
);
const MODELS_WITHOUT_REASONING_SUMMARY = new Set([
  "gpt-5.3-codex-spark",
]);
const RELAY_TURNS_LIST_RESULT_KEYS = ["data", "items", "turns"];
const RELAY_TURNS_LIST_PAGINATION_RESULT_KEYS = [
  "nextCursor",
  "next_cursor",
  "cursor",
  "hasNextCursor",
  "has_next_cursor",
  "hasNextPage",
  "has_next_page",
  "hasMore",
  "has_more",
  "prevCursor",
  "prev_cursor",
  "previousCursor",
  "previous_cursor",
];
const RELAY_TURNS_LIST_PREVIOUS_PAGINATION_RESULT_KEYS = new Set([
  "prevCursor",
  "prev_cursor",
  "previousCursor",
  "previous_cursor",
]);
const jsonlArtifactItemsCacheByThread = new Map();
const jsonlThreadCwdCacheByThread = new Map();
const FORWARDED_REQUEST_METHODS_MAX_SIZE = 500;
const JSONL_ROLLOUT_PATH_CACHE_MAX_SIZE = 200;

function evictOldestEntries(map, maxSize) {
  if (map.size <= maxSize) {
    return;
  }
  const excess = map.size - maxSize;
  const iterator = map.keys();
  for (let i = 0; i < excess; i += 1) {
    const key = iterator.next().value;
    map.delete(key);
  }
}


// Keep the service owner and its lock while replacing the entire paired bridge
// session and its owned app-server. Foreground and native services use the same path.
const { createHistoryRelaySanitizerModule } = require("./history-relay-sanitizer");

const {
  buildJsonlThreadCacheKey,
  compactHistoryItemForRelay,
  compactTurnsListTurnForRelay,
  isContextualUserItemNotification,
  normalizeHistoryItemToken,
  parseBridgeJSON,
  reconcileLegacyHomeThreadProject,
  relayHistoryItemText,
  sanitizeLiveGeneratedImageMessageForRelay,
  sanitizeLiveUserNotification,
  sanitizeThreadHistoryImagesForRelay,
} = createHistoryRelaySanitizerModule({
  RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES,
  RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS,
  RELAY_HISTORY_RECENT_TURN_TARGET,
  RELAY_TURNS_LIST_SAFE_RETRY_LIMIT,
  RELAY_JSONL_ARTIFACT_CACHE_TTL_MS,
  RELAY_JSONL_ARTIFACT_CACHE_MAX_ENTRIES,
  RELAY_JSONL_THREAD_CWD_CACHE_TTL_MS,
  RELAY_JSONL_THREAD_EMPTY_CWD_CACHE_TTL_MS,
  RELAY_JSONL_FULL_ARTIFACT_FALLBACK_MAX_BYTES,
  RELAY_TURNS_LIST_RESULT_KEYS,
  jsonlArtifactItemsCacheByThread,
  jsonlThreadCwdCacheByThread,
  evictOldestEntries,
  findRecentRolloutFileForContextRead,
  resolveSessionsRoot,
  normalizeNonEmptyString,
  readString,
  truncateCommandOutput,
  getCompactEmergencySingleTurnForRelay: () => compactEmergencySingleTurnForRelay,
  getHasRelayCursor: () => hasRelayCursor,
  getFindTurnsListResultKey: () => findTurnsListResultKey,
});

const { createThreadTurnsListModule } = require("./thread-turns-list");

const {
  annotateTurnStateProbeWithMirrorActiveTurn,
  buildThreadTurnsListRelaySanitizeContext,
  canonicalThreadTurnsListRequest,
  compactEmergencySingleTurnForRelay,
  createThreadTurnsListFastPageCoordinator,
  fetchAdaptiveThreadTurnsListForRelay,
  findTurnsListResultKey,
  hasRelayCursor,
  isCoherentJsonlFirstPageResponse,
  isEmptyTurnsListResponse,
  maybeMergeLatestJsonlTurnIntoTurnsListResponse,
  parseAdaptiveThreadTurnsListRequest,
  resolveJsonlTurnsListRolloutPathForFallback,
  threadIdFromRequestParams,
} = createThreadTurnsListModule({
  RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES,
  RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS,
  RELAY_TURNS_LIST_TARGET_BUDGET_MS,
  RELAY_TURNS_LIST_BUDGET_RESERVE_MS,
  RELAY_TURNS_LIST_MAX_INITIAL_LIMIT,
  RELAY_TURNS_LIST_MAX_OLDER_LIMIT,
  RELAY_TURNS_LIST_SAFE_RETRY_LIMIT,
  RELAY_JSONL_LATEST_TURN_MAX_TAIL_BYTES,
  RELAY_JSONL_FAST_FIRST_PAGE_WAIT_MS,
  RELAY_JSONL_CANONICAL_HANDOFF_TTL_MS,
  RELAY_JSONL_CANONICAL_HANDOFF_MAX_ENTRIES,
  JSONL_CANONICAL_HANDOFF_CURSOR_PREFIX,
  JSONL_OLDER_HANDOFF_CURSOR,
  RELAY_TURNS_LIST_RESULT_KEYS,
  RELAY_TURNS_LIST_PAGINATION_RESULT_KEYS,
  RELAY_TURNS_LIST_PREVIOUS_PAGINATION_RESULT_KEYS,
  evictOldestEntries,
  findRecentRolloutFileForContextRead,
  resolveSessionsRoot,
  sanitizeThreadHistoryImagesForRelay,
  normalizeNonEmptyString,
  readString,
  parseBridgeJSON,
  unwrapAppServerPayloadResult,
  threadListTimestamp,
  compactTurnsListTurnForRelay,
  compactHistoryItemForRelay,
  relayHistoryItemText,
  normalizeHistoryItemToken,
});

function createBridgeSessionSupervisor(startSession, { restartDelayMs = 500 } = {}) {
  let session;
  let restarting;
  let stopped = false;

  function scheduleRestart(afterStop, beforeStop) {
    if (restarting) return restarting;
    const previous = session;
    restarting = (async () => {
      // Allow the encrypted apply response to reach the phone first.
      await new Promise((resolve) => setTimeout(resolve, restartDelayMs));
      if (stopped) return;
      // A desktop client can start work during the encrypted reply's delivery window.
      let runtimeReady = true;
      if (beforeStop) {
        try { await beforeStop(); } catch { runtimeReady = false; }
      }
      if (stopped) return;
      await previous.stop();
      const desktopRestartFailed = !runtimeReady || (!stopped && await afterStop?.());
      if (!stopped) {
        session = startSession({ relaySessionId: previous.relaySessionId, scheduleRestart, desktopRestartFailed });
      }
    })().finally(() => { restarting = null; });
    return restarting;
  }

  session = startSession({ scheduleRestart });
  return {
    stop() {
      stopped = true;
      return session.stop();
    },
  };
}

function startBridge(options = {}) {
  const supervisor = createBridgeSessionSupervisor((lifecycle) =>
    startBridgeSession(options, { ...lifecycle, requestExit }));
  process.on("SIGINT", requestExit);
  process.on("SIGTERM", requestExit);
  return {
    stop() {
      process.off("SIGINT", requestExit);
      process.off("SIGTERM", requestExit);
      return supervisor.stop();
    },
  };

  function requestExit() {
    supervisor.stop().catch(() => {});
    setTimeout(() => process.exit(0), 100);
  }
}

function startBridgeSession({
  config: explicitConfig = null,
  printPairingQr = true,
  onPairingSession = null,
  onBridgeStatus = null,
  scheduleBridgeUpdate,
  readManagedRelay = readLocalRelayUpdateService,
}, { relaySessionId, scheduleRestart, requestExit, desktopRestartFailed = false }) {
  const config = explicitConfig || readBridgeConfig();
  const localCatalog = !config.codexEndpoint || config.codexEndpoint.startsWith("ws+unix:");
  const catalogDeletionScope = !localCatalog ? null : randomBytes(16).toString("hex");
  config.keepMacAwakeEnabled = config.keepMacAwakeEnabled === true;
  const initializeEndpoint = Boolean(config.codexEndpoint) && config.codexEndpointInitialize === true;
  const endpointMethods = new Set(
    config.codexEndpoint && Array.isArray(config.codexEndpointMethods)
      ? config.codexEndpointMethods.filter((method) => isBridgeProjectMethod(method)
        || method === "thread/contextWindow/read"
        || method === "thread/generateTitle"
        || method === "workspace/readImage")
      : []
  );
  const bridgeWakeAssertion = createMacOSBridgeWakeAssertion({
    enabled: config.keepMacAwakeEnabled,
  });
  const relayBaseUrl = config.relayUrl.replace(/\/+$/, "");
  if (!relayBaseUrl) {
    console.error("[remodex] No relay URL configured.");
    console.error("[remodex] In a source checkout, run ./run-local-remodex.sh or set REMODEX_RELAY.");
    process.exit(1);
  }

  let deviceState;
  try {
    deviceState = loadOrCreateBridgeDeviceState();
  } catch (error) {
    console.error(`[remodex] ${(error && error.message) || "Failed to load the saved bridge pairing state."}`);
    process.exit(1);
  }
  const relaySession = resolveBridgeRelaySession(deviceState);
  deviceState = relaySession.deviceState;
  let lastIOSAppCompatibilityWarning = "";
  const cachedIOSAppCompatibilityWarning = buildCachedIOSAppCompatibilityWarning({
    bridgeVersion: bridgePackageVersion,
    iosAppVersion: deviceState.lastSeenPhoneAppVersion,
  });
  logIOSAppCompatibilityWarning(cachedIOSAppCompatibilityWarning);
  const sessionId = relaySessionId ?? relaySession.sessionId;
  deviceState = { ...deviceState, relaySessionId: sessionId };
  const relaySessionUrl = `${relayBaseUrl}/${sessionId}`;
  const notificationSecret = randomBytes(24).toString("hex");
  const desktopRefresher = new CodexDesktopRefresher({
    // Opening a thread manually establishes its IPC subscription. Automatic
    // navigation and the legacy refresh workaround both require an opt-in.
    enabled: config.refreshEnabled || config.desktopAutoFollowEnabled === true,
    // With IPC live sync streaming content, deep-link refreshes are only needed
    // to navigate Desktop onto the phone-driven thread, not to reload content.
    navigationOnly: config.desktopIpcLiveSyncEnabled,
    debounceMs: config.refreshDebounceMs,
    refreshCommand: config.refreshCommand,
    bundleId: config.codexBundleId,
    appPath: config.codexAppPath,
  });
  const pushServiceClient = createPushNotificationServiceClient({
    baseUrl: config.pushServiceUrl,
    sessionId,
    notificationSecret,
  });
  const notificationsHandler = createNotificationsHandler({
    pushServiceClient,
  });
  const pushNotificationTracker = createPushNotificationTracker({
    sessionId,
    pushServiceClient,
    previewMaxChars: config.pushPreviewMaxChars,
    completionStatePath: config.pushCompletionStatePath,
    readThread: (threadId) => sendCodexRequest("thread/read", buildCompleteThreadReadParams(threadId)),
  });
  const readBridgePackageVersionStatus = createBridgePackageVersionStatusReader({
    bridgeCanInstallRelease: scheduleBridgeUpdate ? true : undefined,
  });

  // Keep the local Codex runtime alive across transient relay disconnects.
  let socket = null;
  let relayVersion = null;
  let relayVersionLookup = null;
  let pairingSession = null;
  let pairingPublished = false;
  let isShuttingDown = false;
  let reconnectAttempt = 0;
  let reconnectTimer = null;
  let relayWatchdog = null;
  let lastRelayActivityAt = 0;
  let lastConnectionStatus = null;
  let codexLaunchState = config.codexEndpoint && !initializeEndpoint ? "connected" : "starting";
  let codexHandshakeState = config.codexEndpoint ? "warm" : "cold";
  const forwardedInitializeRequestIds = new Set();
  const bridgeManagedCodexRequestWaiters = new Map();
  const forwardedRequestMethodsById = new Map();
  const pendingLocalThreadCreationRequestsById = new Map();
  const pendingLocalResumeThreadIds = new Set();
  const relaySanitizedResponseMethodsById = new Map();
  const pendingOpenCodeThreadListRequests = new Map();
  const openCodeThreadCatalog = new Map();
  const archivedOpenCodeThreadCatalog = new Map();
  let openCodeCatalogRefresh = null;
  let endpointServer = null;
  let credentialOperation = null;
  let credentialCheckRecovery = createCredentialCheckRecovery();
  let pendingCredentialReload = false;
  let credentialRestartScheduled = false;
  let shutdownPromise;
  let stopPromise;
  let resolveCodexClosed;
  const codexClosed = new Promise((resolve) => { resolveCodexClosed = resolve; });
  const desktopIpcLiveOwnerObservedInboundKeys = new Set();
  const jsonlTurnsListRolloutCacheByThread = new Map();
  const jsonlTurnsListRolloutMissCacheByThread = new Map();
  const threadTurnsListFastPageCoordinator = createThreadTurnsListFastPageCoordinator();
  const threadRuntimeSettingsStore = createThreadRuntimeSettingsStore({
    onChange(threadId, runtimeSettings) {
      sendApplicationResponse(JSON.stringify({
        method: "remodex/runtimeSettings/updated",
        params: { threadId, runtimeSettings },
      }));
    },
  });
  const threadListProvenanceEnricher = createThreadListProvenanceEnricher();
  const worktreeOriginEnricher = createWorktreeOriginEnricher();
  const legacyProjectCwdByThreadId = new Map();
  const activityProjector = createThreadActivityProjector();
  const activityStore = createThreadActivityStore({
    sendApplicationResponse,
    onEvict(threadId, source) {
      activityProjector.forget(threadId, source);
    },
  });
  const trackedForwardedRequestMethods = new Set([
    "account/login/start",
    "account/login/cancel",
    "account/logout",
  ]);
  const relaySanitizedRequestMethods = new Set([
    "thread/list",
    "thread/read",
    "thread/resume",
    "thread/turns/list",
  ]);
  const forwardedRequestMethodTTLms = 2 * 60_000;
  const pendingAuthLogin = {
    loginId: null,
    authUrl: null,
    requestId: null,
    startedAt: 0,
  };
  let activePhoneSummary = null;
  const secureTransport = createBridgeSecureTransport({
    sessionId,
    relayUrl: relayBaseUrl,
    deviceState,
    displayName: os.hostname(),
    onTrustedPhoneUpdate(nextDeviceState) {
      deviceState = nextDeviceState;
      credentialCheckRecovery = createCredentialCheckRecovery();
      sendRelayRegistrationUpdate(nextDeviceState);
    },
    onSecureSessionReady(session) {
      activityStore.resetSubscriber();
      activePhoneSummary = buildActivePhoneSummary(session, deviceState);
      const lastPublishedBridgeStatus = bridgeStatusPublisher.latest();
      if (lastPublishedBridgeStatus) {
        publishBridgeStatus(lastPublishedBridgeStatus);
      }
    },
  });
  // Keeps one stable sender identity across reconnects so buffered replay state
  // reflects what actually made it onto the current relay socket.
  function sendRelayWireMessage(wireMessage) {
    if (socket?.readyState !== WebSocket.OPEN) {
      return false;
    }

    socket.send(wireMessage);
    return true;
  }
  // Only the spawned local runtime needs rollout mirroring; a real endpoint
  // already provides the authoritative live stream for resumed threads.
  const rolloutLiveMirror = !config.codexEndpoint
    ? createRolloutLiveMirrorController({
      sendApplicationResponse,
      // One live source per thread. The follower keeps fresh/idle Desktop state
      // authoritative, but yields an active cache that stopped broadcasting;
      // a later Desktop snapshot is announced as a new source epoch so the
      // phone performs canonical repair instead of mixing both mirrors.
      shouldSuppressThread: (threadId, context) => shouldSuppressRolloutMirrorForThread(
        threadId,
        { desktopIpcActionFollower, desktopIpcLiveOwner },
        context
      ),
    })
    : null;
  const desktopIpcMethodVersions = !config.codexEndpoint ? resolveDesktopIpcMethodVersions(config.codexAppPath) : undefined;
  const desktopIpcActionFollower = !config.codexEndpoint
    ? createDesktopIpcActionFollower({
      sendApplicationResponse,
      readConversationState: async (threadId) => seedConversationStateFromThreadRead(
        await sendCodexRequest("thread/read", buildCompleteThreadReadParams(threadId))
      ),
      readThreadMetadata: async (threadId) => sendCodexRequest("thread/read", {
        threadId,
        includeTurns: false,
      }),
      async resumeThreadLocally(message) {
        if (isDesktopHandoffMutation(message)) {
          throw new Error("Wait for Desktop handoff to finish before reopening this chat.");
        }
        const threadId = message.params?.threadId;
        pendingLocalResumeThreadIds.add(threadId);
        const result = await sendCodexRequest("thread/resume", message.params)
          .finally(() => pendingLocalResumeThreadIds.delete(threadId));
        if (isShuttingDown || result?.thread?.id !== threadId) return result;
        // The private request uses a bridge-managed RPC id. Reuse the live
        // owner's normal matching-response path with the phone's original id,
        // so only this successful acquisition can claim the local stream.
        const response = { id: message.id, result };
        observeDesktopIpcLiveOwnerInbound(JSON.stringify(message), message);
        desktopIpcLiveOwner?.observeOutbound(JSON.stringify(response), response);
        rememberThreadFromMessage("codex", JSON.stringify(response), response);
        return result;
      },
      forwardToLocalCodex: (rawMessage) => {
        const message = parseBridgeMessage(rawMessage);
        if (rejectDesktopHandoffMutation(message) || handleLocalRuntimeSettingsRequest(message)) return;
        observeDesktopIpcLiveOwnerInbound(rawMessage);
        forwardInboundRequestToCodex(rawMessage);
      },
      // Threads streamed by the bridge's own app-server must never be held,
      // served from Desktop echoes, or routed over the IPC bus.
      isLocallyOwnedThread: (threadId) => Boolean(desktopIpcLiveOwner?.isThreadOwned(threadId)),
      normalizeTurnStartParams: normalizeTurnStartParamsForCodex,
      runtimeSettingsStore: threadRuntimeSettingsStore,
      methodVersions: desktopIpcMethodVersions,
      socketPath: config.desktopIpcSocketPath || undefined,
      snapshotDebounceMs: config.desktopIpcSnapshotDebounceMs,
      onFollowerStateChanged(threadId, following) {
        desktopRefresher.handleFollowerStateChanged(threadId, following);
      },
      onActivityObservation: handleDesktopActivityObservation,
    })
    : null;
  const desktopIpcLiveOwner = !config.codexEndpoint
    ? createDesktopIpcLiveOwner({
      enabled: config.desktopIpcLiveSyncEnabled !== false,
      sendApplicationResponse,
      sendCodexRequest,
      sendRawCodexMessage: (rawMessage) => codex.send(rawMessage),
      normalizeTurnStartParams: normalizeTurnStartParamsForCodex,
      runtimeSettingsStore: threadRuntimeSettingsStore,
      methodVersions: desktopIpcMethodVersions,
      socketPath: config.desktopIpcSocketPath || undefined,
      snapshotDebounceMs: config.desktopIpcSnapshotDebounceMs,
      onFollowerStateChanged(threadId, following) {
        desktopRefresher.handleFollowerStateChanged(threadId, following);
      },
    })
    : null;
  let contextUsageWatcher = null;
  let watchedContextUsageKey = null;

  const codex = createCodexTransport({
    endpoint: config.codexEndpoint,
    env: process.env,
    appPath: config.codexAppPath,
    logPrefix: "[remodex]",
  });
  const openCodeRuntime = createOpenCodeRuntime({
    onNotification(message) {
      if (message.method === "thread/started" && message.params?.thread?.id) {
        openCodeThreadCatalog.set(message.params.thread.id, message.params.thread);
      } else if (message.method === "thread/archived" && message.params?.threadId) {
        const thread = openCodeThreadCatalog.get(message.params.threadId);
        openCodeThreadCatalog.delete(message.params.threadId);
        if (thread) archivedOpenCodeThreadCatalog.set(thread.id, { ...thread, syncState: "archivedLocal" });
      } else if (message.method === "thread/unarchived") {
        refreshOpenCodeThreadCatalog();
      }
      sendApplicationResponse(JSON.stringify(message), message);
    },
  });
  const voiceHandler = createVoiceHandler({
    sendCodexRequest,
    logPrefix: "[remodex]",
  });
  const bridgeStatusPublisher = createBridgeStatusPublisher({
    onBridgeStatus,
    getCodexLaunchState: () => codexLaunchState,
  });
  bridgeStatusPublisher.startHeartbeat({
    shouldPublish: () => !isShuttingDown,
    getLastRelayActivityAt: () => lastRelayActivityAt,
  });
  publishBridgeStatus({
    state: "starting",
    connectionStatus: "starting",
    pid: process.pid,
    lastError: "",
  });

  codex.onError(handleCodexTransportError);

  function handleCodexTransportError(error) {
    if (isShuttingDown) return;
    codexLaunchState = "error";
    publishBridgeStatus({
      state: "error",
      connectionStatus: "error",
      pid: process.pid,
      lastError: error.message,
    });
    if (config.codexEndpoint) {
      console.error(`[remodex] Failed to connect to Codex endpoint: ${config.codexEndpoint}`);
    } else {
      console.error("[remodex] Failed to start `codex app-server`.");
      console.error(`[remodex] Launch command: ${codex.describe()}`);
      console.error("[remodex] Make sure the Codex CLI is installed, authenticated, and launchable on this OS.");
    }
    console.error(error.message);
    process.exit(1);
  }

  // A stock endpoint initializes once per socket, independently of phone reconnects.
  codex.onStarted(async () => {
    if (isShuttingDown) return;
    if (initializeEndpoint) {
      try {
        endpointServer = await sendCodexRequest("initialize", {
          clientInfo: { name: "remodex", version: bridgePackageVersion },
          capabilities: { experimentalApi: true },
        });
        if (isShuttingDown) return;
        codex.send(JSON.stringify({ method: "initialized" }));
      } catch (error) {
        if (!isShuttingDown) handleCodexTransportError(error);
        return;
      }
    }

    codexLaunchState = "connected";
    const lastPublishedBridgeStatus = bridgeStatusPublisher.latest();
    if (lastPublishedBridgeStatus) publishBridgeStatus(lastPublishedBridgeStatus);
    if (initializeEndpoint) connectRelay();
  });

  function clearReconnectTimer() {
    if (!reconnectTimer) {
      return;
    }

    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }

  // Tracks relay liveness locally so sleep/wake zombie sockets can be force-reconnected.
  function markRelayActivity() {
    lastRelayActivityAt = Date.now();
  }

  function clearRelayWatchdog() {
    relayWatchdog?.stop();
    relayWatchdog = null;
  }

  function prepareBridgeShutdown() {
    if (isShuttingDown) return shutdownPromise;
    isShuttingDown = true;
    bridgeWakeAssertion.stop();
    clearReconnectTimer();
    clearRelayWatchdog();
    bridgeStatusPublisher.stopHeartbeat();
    stopContextUsageWatcher();
    activityStore.dispose();
    rolloutLiveMirror?.stopAll();
    desktopIpcActionFollower?.stopAll();
    desktopIpcLiveOwner?.stopAll();
    pendingOpenCodeThreadListRequests.clear();
    archivedOpenCodeThreadCatalog.clear();
    pendingLocalThreadCreationRequestsById.clear();
    openCodeThreadCatalog.clear();
    shutdownPromise = Promise.resolve().then(() => openCodeRuntime.shutdown()).catch((error) => {
      console.warn(`[remodex] OpenCode shutdown failed: ${error?.message || "unknown error"}`);
    });
    return shutdownPromise;
  }

  function stopBridge() {
    if (stopPromise) return stopPromise;

    const openCodeClosed = prepareBridgeShutdown();
    desktopRefresher.handleTransportReset();
    failBridgeManagedCodexRequests(new Error("Bridge stopped before the request completed."));
    forwardedRequestMethodsById.clear();

    const closingSocket = socket;
    const relayClosed = closingSocket && closingSocket.readyState !== WebSocket.CLOSED
      ? new Promise((resolve) => closingSocket.once("close", resolve))
      : Promise.resolve();
    closingSocket?.terminate();
    codex.shutdown({ forceAfterMs: 5_000 });
    let timeout;
    stopPromise = Promise.race([
      Promise.all([relayClosed, openCodeClosed, codexClosed]),
      new Promise((_, reject) => {
        timeout = setTimeout(() => reject(new Error("Timed out stopping the old bridge and Codex runtime.")), 12_000);
      }),
    ]).finally(() => clearTimeout(timeout));
    return stopPromise;
  }

  function startRelayWatchdog(trackedSocket) {
    clearRelayWatchdog();
    markRelayActivity();

    relayWatchdog = createRelayWatchdog({
      socket: trackedSocket,
      getLastActivityAt: () => lastRelayActivityAt,
      shouldRun: () => !isShuttingDown && socket === trackedSocket,
      onStale() {
        console.warn("[remodex] relay heartbeat stalled; forcing reconnect");
        logConnectionStatus("disconnected");
      },
    });
  }

  // Keeps npm start output compact by emitting only high-signal connection states.
  function logConnectionStatus(status) {
    if (lastConnectionStatus === status) {
      return;
    }

    lastConnectionStatus = status;
    if (status !== "connected") {
      activePhoneSummary = null;
    }
    publishBridgeStatus({
      state: "running",
      connectionStatus: status,
      pid: process.pid,
      lastError: "",
    });
    bridgeLog("log", status);
  }

  // Retries the relay socket while preserving the active Codex process and session id.
  function scheduleRelayReconnect(closeCode) {
    if (isShuttingDown) {
      return;
    }

    if (closeCode === 4000 || closeCode === 4001) {
      bridgeLog("warn", `relay closed with terminal code=${closeCode}; stopping bridge`);
      logConnectionStatus("disconnected");
      requestExit();
      return;
    }

    if (reconnectTimer) {
      return;
    }

    reconnectAttempt += 1;
    const baseDelayMs = Math.min(1_000 * reconnectAttempt, 5_000);
    const jitterMs = Math.floor(Math.random() * Math.min(baseDelayMs, 2_000));
    const delayMs = baseDelayMs + jitterMs;
    bridgeLog(
      "log",
      `scheduling relay reconnect in ${delayMs}ms (attempt=${reconnectAttempt}, closeCode=${closeCode ?? "none"})`
    );
    logConnectionStatus("connecting");
    reconnectTimer = setTimeout(() => {
      reconnectTimer = null;
      connectRelay();
    }, delayMs);
  }

  function connectRelay() {
    if (isShuttingDown) {
      return;
    }

    if (!pairingSession || (!pairingPublished && pairingSession.pairingPayload.expiresAt <= Date.now())) {
      pairingSession = {
        pairingPayload: secureTransport.createPairingPayload(),
        pairingCode: createShortPairingCode({ length: SHORT_PAIRING_CODE_LENGTH }),
      };
    }
    bridgeLog(
      "log",
      `connecting to relay ${redactRelayUrl(relaySessionUrl)} (attempt=${reconnectAttempt})`
    );
    logConnectionStatus("connecting");
    const nextSocket = new WebSocket(relaySessionUrl, {
      perMessageDeflate: {
        zlibDeflateOptions: { level: 6 },
        threshold: 256,
        concurrencyLimit: 4,
      },
      // The relay uses this per-session secret to authenticate the first push registration.
      headers: {
        "x-role": "mac",
        "x-notification-secret": notificationSecret,
        ...buildMacRegistrationHeaders(deviceState, pairingSession),
      },
    });
    socket = nextSocket;
    relayVersion = null;
    relayVersionLookup = null;
    nextSocket.on("upgrade", (response) => {
      if (socket === nextSocket) {
        relayVersion = componentVersion(response.headers["x-remodex-relay-version"]);
      }
    });

    nextSocket.on("unexpected-response", (_request, response) => {
      bridgeLog(
        "warn",
        `relay upgrade unexpected HTTP response status=${response?.statusCode || "unknown"} ${response?.statusMessage || ""}`.trim()
      );
    });

    nextSocket.on("open", () => {
      if (isShuttingDown || socket !== nextSocket) return;
      if (!relayVersion) {
        relayVersionLookup = readRelayHealthVersion(relayBaseUrl).then((version) => {
          if (socket === nextSocket) relayVersion = version;
        });
      }
      markRelayActivity();
      clearReconnectTimer();
      reconnectAttempt = 0;
      startRelayWatchdog(nextSocket);
      secureTransport.bindLiveSendWireMessage(sendRelayWireMessage);
      sendRelayRegistrationUpdate(deviceState);
      if (!pairingPublished) {
        pairingPublished = true;
        onPairingSession?.(pairingSession);
        if (printPairingQr) printQR(pairingSession);
      }
      bridgeLog("log", `relay socket open (relayVersion=${relayVersion || "unknown"})`);
      logConnectionStatus("connected");
    });

    nextSocket.on("message", (data) => {
      if (isShuttingDown) return;
      markRelayActivity();
      const message = typeof data === "string" ? data : data.toString("utf8");
      if (secureTransport.handleIncomingWireMessage(message, {
        sendControlMessage(controlMessage) {
          if (nextSocket.readyState === WebSocket.OPEN) {
            nextSocket.send(JSON.stringify(controlMessage));
          }
        },
        onApplicationMessage(plaintextMessage) {
          handleApplicationMessage(plaintextMessage);
        },
      })) {
        return;
      }
    });

    nextSocket.on("ping", () => {
      markRelayActivity();
    });

    nextSocket.on("pong", () => {
      markRelayActivity();
    });

    nextSocket.on("close", (code, reasonBuffer) => {
      const reason = Buffer.isBuffer(reasonBuffer)
        ? reasonBuffer.toString("utf8").trim()
        : typeof reasonBuffer === "string"
          ? reasonBuffer.trim()
          : "";
      bridgeLog(
        "warn",
        `relay socket closed code=${code}${reason ? ` reason=${reason}` : ""}`
      );
      if (socket === nextSocket) {
        clearRelayWatchdog();
      }
      logConnectionStatus("disconnected");
      if (socket === nextSocket) {
        socket = null;
      }
      stopContextUsageWatcher();
      // Relay reconnects are transport-only: keep local live observers running
      // so their output can enter secure replay and catch up on the next resume.
      scheduleRelayReconnect(code);
    });

    nextSocket.on("error", (error) => {
      const codePart = error?.code ? ` code=${error.code}` : "";
      bridgeLog("error", `relay socket error${codePart}: ${error?.message || "unknown error"}`);
      if (socket === nextSocket) {
        clearRelayWatchdog();
      }
      logConnectionStatus("disconnected");
    });
  }

  pushServiceClient.logUnavailable();
  if (!initializeEndpoint) connectRelay();

  codex.onMessage((message) => {
    // Streaming deltas make this the hottest path in the bridge: parse the
    // envelope once and share the read-only object with every observer.
    const parsedMessage = parseBridgeMessage(message);
    if (parsedMessage?.method === "thread/settings/updated"
      && parsedMessage.params?.threadSettings) {
      threadRuntimeSettingsStore.observe(parsedMessage.params.threadId, parsedMessage.params.threadSettings);
    }
    if (parsedMessage?.method === "thread/closed" || parsedMessage?.method === "thread/archived") {
      desktopIpcActionFollower?.releaseLocallyAcquiredThread(parsedMessage.params?.threadId);
    }
    if (parsedMessage?.id != null) {
      const requestId = String(parsedMessage.id);
      if (pendingLocalThreadCreationRequestsById.delete(requestId)
        && !parsedMessage.error
        && config.desktopIpcLiveSyncEnabled === false) {
        desktopIpcActionFollower?.claimNewLocalThread(parsedMessage.result?.thread?.id);
      }
    }
    if (handleBridgeManagedCodexResponse(message, parsedMessage)) {
      return;
    }
    updatePendingAuthLoginFromCodexMessage(message, parsedMessage);
    if (normalizeForwardedInitializeResponse(parsedMessage)) {
      message = JSON.stringify(parsedMessage);
    }
    desktopRefresher.handleOutbound(message, parsedMessage);
    desktopIpcLiveOwner?.observeOutbound(message, parsedMessage);
    observeAppServerActivity(parsedMessage);
    rememberThreadFromMessage("codex", message, parsedMessage);
    queueApplicationMessageWithOpenCodeList(message, parsedMessage);
  });

  codex.onClose(() => {
    resolveCodexClosed();
    activityStore.markSourceStale(APP_SERVER_SOURCE);
    const wasShuttingDown = isShuttingDown;
    clearRelayWatchdog();
    bridgeStatusPublisher.stopHeartbeat();
    logConnectionStatus("disconnected");
    const lastError = wasShuttingDown
      ? ""
      : "Codex transport closed unexpectedly.";
    publishBridgeStatus({
      state: wasShuttingDown ? "stopped" : "error",
      connectionStatus: "disconnected",
      pid: process.pid,
      lastError,
    });
    if (!wasShuttingDown) {
      console.error(`[remodex] ${lastError}`);
      process.exitCode = 1;
    }
    prepareBridgeShutdown();
    desktopRefresher.handleTransportReset();
    failBridgeManagedCodexRequests(new Error("Codex transport closed before the bridge request completed."));
    forwardedRequestMethodsById.clear();
    if (socket?.readyState === WebSocket.OPEN || socket?.readyState === WebSocket.CONNECTING) {
      socket.close();
    }
  });

  // Routes decrypted app payloads through the same bridge handlers as before.
  function handleApplicationMessage(rawMessage) {
    rawMessage = normalizePhoneRuntimeRequest(rawMessage);
    const parsedMessage = parseBridgeMessage(rawMessage);
    if (handleCredentialRequest(parsedMessage)) return;
    if ((credentialOperation === "apply" || pendingCredentialReload)
      && ["turn/start", "turn/steer", "review/start"].includes(parsedMessage?.method)
      && (credentialRestartScheduled || !isOpenCodeRequest(parsedMessage, openCodeRuntime))) {
      if (parsedMessage.id != null) {
        const message = pendingCredentialReload
          ? (credentialRestartScheduled
            ? "This device is restarting to use the new Codex credential."
            : "Restart Remodex on this device to use the new Codex credential.")
          : "A Codex credential is being applied on this device. Try again shortly.";
        sendApplicationResponse(createJsonRpcErrorResponse(parsedMessage.id,
          accountError("account_restart_required", message), "account_restart_required"));
      }
      return;
    }
    // Register history/list response shaping before either runtime can reply.
    rememberForwardedRequestMethod(rawMessage);
    if (rejectDesktopHandoffMutation(parsedMessage)) return;
    if (parsedMessage?.method === "thread/list"
      && typeof parsedMessage.params?.cursor === "string"
      && parsedMessage.params.cursor.startsWith(OPEN_CODE_THREAD_LIST_CURSOR_PREFIX)) {
      const mixedCursor = decodeOpenCodeThreadListCursor(parsedMessage.params.cursor);
      if (!mixedCursor || mixedCursor.archived !== (parsedMessage.params?.archived === true)) {
        sendApplicationResponse(createJsonRpcErrorResponse(
          parsedMessage.id, new Error("Invalid mixed thread list cursor"), "invalid_thread_list_cursor"
        ));
        return;
      }
      if (mixedCursor.codexCursor == null) {
        sendApplicationResponse(JSON.stringify({
          id: parsedMessage.id,
          result: { data: [], nextCursor: null },
        }));
        return;
      }
      // The app-server only understands its own opaque cursor. Our cursor also
      // carries the OpenCode offset, which stays private to the bridge.
      codex.send(JSON.stringify({
        ...parsedMessage,
        params: { ...parsedMessage.params, cursor: mixedCursor.codexCursor },
      }));
      return;
    }
    if (parsedMessage?.id != null && !parsedMessage.method
      && openCodeRuntime.ownsClientResponse(parsedMessage)) {
      Promise.resolve().then(() => openCodeRuntime.handleClientResponse(parsedMessage)).catch((error) => {
        console.warn(`[remodex] OpenCode response failed: ${error?.message || "unknown error"}`);
      });
      return;
    }
    if (isOpenCodeRequest(parsedMessage, openCodeRuntime)) {
      Promise.resolve().then(() => openCodeRuntime.handleRequest(parsedMessage)).then((result) => {
        if (parsedMessage.id != null) {
          sendApplicationResponse(JSON.stringify({ id: parsedMessage.id, result }));
        }
      }).catch((error) => {
        if (parsedMessage.id != null) {
          sendApplicationResponse(createJsonRpcErrorResponse(parsedMessage.id, error, "opencode_request_failed"));
        }
      });
      return;
    }
    if (activityStore.handleRequest(parsedMessage)) {
      return;
    }
    if (handleBridgeManagedHandshakeMessage(rawMessage, sendApplicationResponse, parsedMessage)) {
      return;
    }
    if (handleBridgeManagedAccountRequest(rawMessage, sendApplicationResponse, parsedMessage)) {
      return;
    }
    if (voiceHandler.handleVoiceRequest(rawMessage, sendApplicationResponse, parsedMessage)) {
      return;
    }
    if (endpointMethods.has(parsedMessage?.method)
      && !(parsedMessage.method === "workspace/readImage" && parsedMessage.params?.chatFileLink)
      && !isWorkspaceHistoryImageRead(parsedMessage.method, parsedMessage.params)) {
      forwardInboundRequestToCodex(rawMessage);
      return;
    }
    if (handleThreadContextRequest(rawMessage, sendApplicationResponse, parsedMessage)) {
      return;
    }
    if (handleWorkspaceRequest(rawMessage, sendApplicationResponse, secureTransport.captureTransientApplicationSender, async (threadId) => {
      const result = await openCodeRuntime.handleRequest({ method: "thread/read", params: { threadId, includeTurns: true } });
      return result.thread;
    })) {
      return;
    }
    if (handleProjectRequest(rawMessage, sendApplicationResponse)) {
      return;
    }
    if (handlePetRequest(rawMessage, sendApplicationResponse)) {
      return;
    }
    if (notificationsHandler.handleNotificationsRequest(rawMessage, sendApplicationResponse)) {
      return;
    }
    if (handleDesktopRequest(rawMessage, sendApplicationResponse, {
      bundleId: config.codexBundleId,
      appPath: config.codexAppPath,
      readBridgePreferences,
      updateBridgePreferences,
      readPackageVersions,
      updateBridgePackageAndRestart,
      withThreadHandoff: desktopIpcLiveOwner ? (threadId, openThread) => {
        if (pendingLocalResumeThreadIds.has(threadId)) {
          throw Object.assign(new Error("Wait for this chat to finish reopening, then try again."), {
            errorCode: "handoff_thread_busy",
          });
        }
        return desktopIpcLiveOwner.withThreadHandoff(threadId, openThread);
      } : undefined,
    })) {
      return;
    }
    if (process.env.REMODEX_ENABLE_GIT === "1") {
      if (handleGitRequest(rawMessage, sendApplicationResponse, {
        codexAppPath: config.codexAppPath,
        sendCodexRequest,
        listOpenCodeSessions: () => openCodeRuntime.listAllSessions(),
      })) {
        return;
      }
    } else if (typeof parsedMessage?.method === "string" && parsedMessage.method.startsWith("git/")) {
      if (parsedMessage.id != null) {
        sendApplicationResponse(JSON.stringify({
          id: parsedMessage.id,
          error: {
            code: -32601,
            message: "Git integration is disabled.",
            data: { errorCode: "git_disabled" },
          },
        }));
      }
      return;
    }
    desktopRefresher.handleInbound(rawMessage, parsedMessage);
    rolloutLiveMirror?.observeInbound(rawMessage, parsedMessage);
    // Track the request method BEFORE follower interception: responses the
    // follower serves from projected Desktop state must hit the same relay
    // sanitize/trim budget as app-server responses, or heavy threads ship as
    // one oversized frame and kill the phone's websocket (EMSGSIZE).
    if (desktopIpcActionFollower?.observeInbound(rawMessage, parsedMessage)) {
      return;
    }
    if (handleLocalRuntimeSettingsRequest(parsedMessage)) return;
    observeDesktopIpcLiveOwnerInbound(rawMessage, parsedMessage);
    if (handleBridgeManagedThreadTurnsListRequest(rawMessage, sendApplicationResponse)) {
      return;
    }
    forwardInboundRequestToCodex(rawMessage);
  }

  function isDesktopHandoffMutation(message) {
    const method = message?.method;
    if (typeof method !== "string") return false;
    const threadId = message.params?.threadId || message.params?.thread_id;
    return desktopIpcLiveOwner?.isThreadHandoffInProgress(threadId)
      && (method.startsWith("turn/") || method === "review/start"
        || (method.startsWith("thread/") && !/\/(?:read|list|get)$/.test(method)));
  }

  function rejectDesktopHandoffMutation(message) {
    if (!isDesktopHandoffMutation(message)) return false;
    if (message.id != null) {
      sendApplicationResponse(createJsonRpcErrorResponse(message.id,
        new Error("Wait for Desktop handoff to finish before changing this chat."), "handoff_in_progress"));
    }
    return true;
  }

  function handleLocalRuntimeSettingsRequest(parsedMessage) {
    return routeLocalRuntimeSettingsRequest(parsedMessage, {
      desktopIpcLiveOwner,
      desktopIpcActionFollower,
      sendCodexRequest,
      threadRuntimeSettingsStore,
      sendApplicationResponse,
      createJsonRpcErrorResponse,
    });
  }

  function forwardInboundRequestToCodex(rawMessage) {
    const codexRequest = normalizeTurnStartForCodex(rawMessage);
    const parsedRequest = parseBridgeMessage(codexRequest);
    if (parsedRequest?.id != null
      && (parsedRequest.method === "thread/start" || parsedRequest.method === "thread/fork")) {
      pendingLocalThreadCreationRequestsById.set(String(parsedRequest.id), true);
      evictOldestEntries(pendingLocalThreadCreationRequestsById, FORWARDED_REQUEST_METHODS_MAX_SIZE);
    }
    rememberForwardedRequestMethod(rawMessage);
    rememberThreadFromMessage("phone", codexRequest);
    codex.send(codexRequest);
  }

  // Held Desktop-ownership probes can later fall back locally, so observe each
  // phone request at most once in the live owner even if it passes both paths.
  function observeDesktopIpcLiveOwnerInbound(rawMessage, parsedMessage = null) {
    if (!desktopIpcLiveOwner) {
      return;
    }
    const inboundKey = desktopIpcLiveOwnerInboundKey(rawMessage, parsedMessage);
    if (inboundKey) {
      if (desktopIpcLiveOwnerObservedInboundKeys.has(inboundKey)) {
        return;
      }
      desktopIpcLiveOwnerObservedInboundKeys.add(inboundKey);
      evictOldestEntries(desktopIpcLiveOwnerObservedInboundKeys, FORWARDED_REQUEST_METHODS_MAX_SIZE);
    }
    desktopIpcLiveOwner.observeInbound(rawMessage, parsedMessage);
  }

  function desktopIpcLiveOwnerInboundKey(rawMessage, parsedMessage = null) {
    const parsed = parsedMessage ?? safeParseJSON(rawMessage);
    const method = typeof parsed?.method === "string" ? parsed.method : "";
    if (!method || parsed?.id == null) {
      return "";
    }
    // extractThreadId only understands turn/thread start and completion params;
    // archive, steer, interrupt, and compact requests need the generic fields so
    // same-id requests for different threads never share a dedupe key.
    const threadId = extractThreadId(method, parsed.params)
      || readString(parsed?.params?.threadId)
      || readString(parsed?.params?.thread_id)
      || readString(parsed?.params?.conversationId)
      || readString(parsed?.params?.conversation_id)
      || "";
    return `${method}:${threadId}:${String(parsed.id)}`;
  }

  function parseBridgeMessage(rawMessage) {
    try {
      return JSON.parse(rawMessage);
    } catch {
      return null;
    }
  }

  function observeAppServerActivity(message) {
    if (isShuttingDown) {
      return;
    }
    const projection = activityProjector.observeAppServer(message);
    if (projection?.entry) {
      const entry = projection.entry;
      const previous = activityStore.get(entry.threadId);
      if (previous?.source === DESKTOP_IPC_SOURCE
          && !desktopIpcLiveOwner?.isThreadOwned(entry.threadId)) {
        // Catalog changes do not transfer runtime ownership to this app-server.
        if (message.method === "thread/name/updated" || message.method === "thread/started") {
          activityStore.upsert({
            ...previous,
            ...(entry.title ? { title: entry.title } : {}),
            ...(entry.cwd ? { cwd: entry.cwd } : {}),
          });
        }
        return;
      }
      activityStore.upsert({
        ...(previous?.title ? { title: previous.title } : {}),
        ...(previous?.cwd ? { cwd: previous.cwd } : {}),
        ...entry,
      });
    } else if (projection?.removedThreadId) {
      activityStore.remove(projection.removedThreadId);
    }
  }

  function handleDesktopActivityObservation(observation) {
    if (isShuttingDown) {
      return;
    }
    if (observation?.type === "state") {
      const entry = activityProjector.projectDesktopState(
        observation.threadId,
        observation.state,
        observation.sourceGeneration
      );
      activityStore.upsert(entry);
      return;
    }
    if (observation?.type === "disconnected") {
      activityStore.markSourceStale(DESKTOP_IPC_SOURCE, observation.sourceGeneration);
      return;
    }
    if (observation?.type === "removed") {
      activityStore.remove(observation.threadId, { source: DESKTOP_IPC_SOURCE });
    }
  }

  // Encrypts bridge-generated responses instead of letting the relay see plaintext.
  function sendApplicationResponse(rawMessage, parsedMessage = null) {
    queueApplicationMessageWithOpenCodeList(rawMessage, parsedMessage);
  }

  function queueApplicationMessageWithOpenCodeList(rawMessage, parsedMessage = null) {
    const outboundMessage = parsedMessage || parseBridgeMessage(rawMessage);
    pushNotificationTracker.handleOutbound(rawMessage, outboundMessage);
    const responseId = outboundMessage?.id;
    const replyId = config.codexEndpoint && responseId != null
      && (hasOwn(outboundMessage, "result") || hasOwn(outboundMessage, "error") || hasOwn(outboundMessage, "payload"))
      ? responseId : null;
    const requestKey = responseId == null ? "" : String(responseId);
    const listRequest = pendingOpenCodeThreadListRequests.get(requestKey);
    const sanitizedMessage = sanitizeRelayBoundCodexMessage(rawMessage, outboundMessage);
    if (!listRequest || !sanitizedMessage) {
      queueEndpointBoundResponse(sanitizedMessage, replyId);
      return;
    }

    pendingOpenCodeThreadListRequests.delete(requestKey);
    if (safeParseJSON(sanitizedMessage)?.error) {
      queueEndpointBoundResponse(sanitizedMessage, replyId);
      return;
    }
    const sendMerged = () => queueEndpointBoundResponse(
      mergeOpenCodeThreadsIntoListResponse(
        sanitizedMessage,
        [...(listRequest.archived ? archivedOpenCodeThreadCatalog : openCodeThreadCatalog).values()],
        listRequest
      ),
      replyId
    );
    if (listRequest.cursor) {
      sendMerged();
      return;
    }
    const refresh = refreshOpenCodeThreadCatalog();
    const timeoutMs = listRequest.archived ? 2_500 : 750;
    Promise.race([
      refresh,
      new Promise((resolve) => setTimeout(resolve, timeoutMs)),
    ]).then(sendMerged);
  }

  function queueEndpointBoundResponse(payload, replyId) {
    if (replyId != null && payload && Buffer.byteLength(payload) > RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES
      && Buffer.byteLength(JSON.stringify(payload)) > MAX_ENDPOINT_REPLY_PLAINTEXT_BYTES) {
      // Keep room for the encrypted base64 envelope under the phone's 16 MiB frame limit.
      payload = createJsonRpcErrorResponse(
        replyId, new Error("The Codex endpoint response is too large to send to the phone."), "relay_response_too_large"
      );
    }
    secureTransport.queueOutboundApplicationMessage(payload, sendRelayWireMessage);
  }

  function refreshOpenCodeThreadCatalog() {
    if (openCodeCatalogRefresh) return openCodeCatalogRefresh;
    openCodeCatalogRefresh = Promise.resolve().then(() => openCodeRuntime.listThreadCatalog()).then(({ active, archived }) => {
      const previousIds = new Set(openCodeThreadCatalog.keys());
      openCodeThreadCatalog.clear();
      archivedOpenCodeThreadCatalog.clear();
      for (const thread of archived) archivedOpenCodeThreadCatalog.set(thread.id, thread);
      for (const thread of active) {
        openCodeThreadCatalog.set(thread.id, thread);
        if (!previousIds.has(thread.id)) {
          sendApplicationResponse(JSON.stringify({
            method: "thread/started",
            params: { thread, remodexDesktopMirror: true },
          }));
        }
      }
      // A Mac-side archive can happen while SSE or the phone is disconnected.
      // Reconcile removed active rows explicitly because iOS preserves local
      // rows missing from a paginated thread/list response.
      for (const threadId of previousIds) {
        if (!openCodeThreadCatalog.has(threadId) && archivedOpenCodeThreadCatalog.has(threadId)) {
          sendApplicationResponse(JSON.stringify({
            method: "thread/archived",
            params: { threadId },
          }));
        }
      }
    }).catch(() => {
      // An unavailable optional runtime must not stall Codex's thread catalog.
    }).finally(() => {
      openCodeCatalogRefresh = null;
    });
    return openCodeCatalogRefresh;
  }

  function handleBridgeManagedThreadTurnsListRequest(rawMessage, sendResponse = sendApplicationResponse) {
    const request = parseAdaptiveThreadTurnsListRequest(rawMessage);
    if (!request) {
      return false;
    }

    rememberThreadFromMessage("phone", rawMessage);
    (async () => {
      let didRespond = false;
      const respondOnce = (payload) => {
        if (didRespond) {
          return;
        }
        didRespond = true;
        sendResponse(payload);
      };
      try {
        const selection = await threadTurnsListFastPageCoordinator.resolve(request, {
          fetchCanonical: (canonicalRequest) => fetchAdaptiveThreadTurnsListForRelay(canonicalRequest, {
            fetchPage: (params) => sendCodexRequest("thread/turns/list", params),
          }),
          readJsonl: (jsonlRequest) => maybeBuildJsonlThreadTurnsListFallback(jsonlRequest, null),
        });
        sendBridgeManagedThreadTurnsListResponse(request, selection.response, respondOnce, {
          skipJsonlArtifactAugmentation: selection.usesJsonl,
        });
      } catch (error) {
        const jsonlFallback = maybeBuildJsonlThreadTurnsListFallback(request, null);
        if (jsonlFallback?.response && isCoherentJsonlFirstPageResponse(jsonlFallback.response)) {
          sendBridgeManagedThreadTurnsListResponse(request, jsonlFallback.response, respondOnce, {
            skipJsonlArtifactAugmentation: true,
          });
          return;
        }
        respondOnce(createJsonRpcErrorResponse(
          request.id,
          error,
          "thread_turns_list_failed"
        ));
      }
    })();

    return true;
  }

  function sendBridgeManagedThreadTurnsListResponse(request, response, sendResponse, {
    skipJsonlArtifactAugmentation = false,
  } = {}) {
    response = annotateTurnStateProbeWithMirrorActiveTurn(
      request,
      response,
      (threadId) => rolloutLiveMirror?.getActiveTurnId(threadId) || null
    );
    const finalSanitizeContext = buildThreadTurnsListRelaySanitizeContext(request, {
      skipJsonlArtifactAugmentation,
    });
    let payload = sanitizeThreadHistoryImagesForRelay(
      JSON.stringify(response),
      "thread/turns/list",
      finalSanitizeContext
    );
    const params = request.params;
    if (!skipJsonlArtifactAugmentation && !isEmptyTurnsListResponse(response)
      && !hasRelayCursor(params.cursor) && params.remodexRequireCanonical !== true
      && (params.sortDirection == null || params.sortDirection === "desc")
      && (params.itemsView == null || params.itemsView === "full")
      && !isThreadTurnStateProbeRequest(request)) {
      // The normal artifact pass can warm the rollout path even on a cold
      // first page. Recovery only uses an already known path and a small tail.
      const merged = maybeBuildJsonlThreadTurnsListFallback(request, parseBridgeJSON(payload));
      const mergedPayload = merged ? JSON.stringify(merged.response) : "";
      if (mergedPayload && Buffer.byteLength(mergedPayload) <= RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
        // The canonical rows already carry their artifacts; only apply relay
        // sanitization to the combined page without reading them again.
        finalSanitizeContext.skipJsonlArtifactAugmentation = true;
        payload = sanitizeThreadHistoryImagesForRelay(mergedPayload, "thread/turns/list", finalSanitizeContext);
      }
    }
    relaySanitizedResponseMethodsById.set(String(request.id), {
      method: "thread/turns/list",
      ...finalSanitizeContext,
      createdAt: Date.now(),
    });
    sendResponse(payload);
  }

  function maybeBuildJsonlThreadTurnsListFallback(request, response) {
    const params = request?.params || {};
    const threadId = normalizeNonEmptyString(params.threadId)
      || normalizeNonEmptyString(params.thread_id);
    if (!threadId || hasRelayCursor(params.cursor) || params.remodexRequireCanonical === true) {
      return null;
    }

    try {
      const responseIsEmpty = response == null || isEmptyTurnsListResponse(response);
      const rolloutPath = resolveJsonlTurnsListRolloutPathForFallback({
        threadId,
        responseIsEmpty,
        readCachedPath: readCachedJsonlTurnsListRolloutPath,
        findAndCachePath: findAndCacheJsonlTurnsListRolloutPath,
      });
      if (!rolloutPath) {
        return null;
      }

      // A first page is the local baseline for a newly opened thread. Honor a
      // caller's larger request, but never manufacture the old one-turn tail:
      // it has no room to preserve surrounding history while canonical data is
      // still catching up.
      const requestedLimit = Number.isInteger(params.limit) && params.limit > 0
        ? params.limit
        : RELAY_TURNS_LIST_MAX_INITIAL_LIMIT;
      const firstPageLimit = params.cursor == null
        ? Math.max(requestedLimit, RELAY_TURNS_LIST_MAX_INITIAL_LIMIT)
        : requestedLimit;
      const result = readThreadTurnsListPageFromSessionJsonl(rolloutPath, {
        threadId,
        limit: responseIsEmpty ? firstPageLimit : 1,
        maxLimit: RELAY_TURNS_LIST_MAX_INITIAL_LIMIT,
        cursor: params.cursor,
        ...(responseIsEmpty ? {} : { maxTailBytes: RELAY_JSONL_LATEST_TURN_MAX_TAIL_BYTES }),
      });
      const turnsKey = findTurnsListResultKey(result);
      if (!turnsKey || result[turnsKey].length === 0) {
        return null;
      }

      if (!responseIsEmpty) {
        const mergedResponse = maybeMergeLatestJsonlTurnIntoTurnsListResponse(request, response, result);
        return mergedResponse ? { response: mergedResponse, usesJsonl: true } : null;
      }

      return {
        response: {
          id: request.id,
          result,
        },
        usesJsonl: true,
      };
    } catch (error) {
      jsonlTurnsListRolloutCacheByThread.delete(threadId);
      console.warn(`[remodex] thread/turns/list jsonl fallback failed: ${error.message}`);
      return null;
    }
  }

  function findAndCacheJsonlTurnsListRolloutPath(threadId) {
    if (hasFreshJsonlTurnsListRolloutMiss(threadId)) {
      return "";
    }

    const rolloutPath = findRecentRolloutFileForContextRead(resolveSessionsRoot(), { threadId });
    if (rolloutPath) {
      jsonlTurnsListRolloutMissCacheByThread.delete(threadId);
      jsonlTurnsListRolloutCacheByThread.set(threadId, {
        rolloutPath,
        cachedAt: Date.now(),
      });
    } else {
      jsonlTurnsListRolloutMissCacheByThread.set(threadId, Date.now());
    }
    return rolloutPath;
  }

  function readCachedJsonlTurnsListRolloutPath(threadId) {
    const cached = jsonlTurnsListRolloutCacheByThread.get(threadId);
    if (cached && Date.now() - cached.cachedAt <= RELAY_JSONL_TURNS_LIST_CACHE_TTL_MS) {
      return cached.rolloutPath;
    }
    if (cached) jsonlTurnsListRolloutCacheByThread.delete(threadId);

    const key = buildJsonlThreadCacheKey(resolveSessionsRoot(), threadId);
    return jsonlArtifactItemsCacheByThread.get(key)?.rolloutPath
      || jsonlThreadCwdCacheByThread.get(key)?.rolloutPath
      || "";
  }

  function hasFreshJsonlTurnsListRolloutMiss(threadId) {
    const missedAt = jsonlTurnsListRolloutMissCacheByThread.get(threadId);
    if (!missedAt) {
      return false;
    }
    if (Date.now() - missedAt <= RELAY_JSONL_TURNS_LIST_CACHE_TTL_MS) {
      return true;
    }
    jsonlTurnsListRolloutMissCacheByThread.delete(threadId);
    return false;
  }

  // ─── Bridge-owned auth snapshot ─────────────────────────────

  function handleCredentialRequest(parsed) {
    const autoRestart = parsed?.method === "remodex/accountCredential/applyAndRestart";
    const isApply = autoRestart || parsed?.method === "remodex/accountCredential/apply";
    if (!isApply && parsed?.method !== "remodex/accountCredential/check") return false;
    if (parsed.id == null) return true;
    const reply = secureTransport.captureTransientApplicationSender();
    const fail = (error) => reply(createJsonRpcErrorResponse(parsed.id,
      error?.errorCode ? error : accountError("account_credential_failed", "The paired device could not complete the credential operation."),
      "account_credential_failed"));
    if (parsed.params?.deviceId !== deviceState.macDeviceId) {
      fail(accountError("account_wrong_device", "The connected device does not match the selected device."));
      return true;
    }
    if (credentialOperation || credentialRestartScheduled) {
      fail(accountError("account_operation_busy", "This device is already handling a credential operation."));
      return true;
    }
    credentialOperation = isApply ? "apply" : "check";
    const recovery = isApply ? null : credentialCheckRecovery;
    const submittedCredential = parsed.params?.credential;
    Promise.resolve().then(() => {
      const cached = recovery && typeof submittedCredential === "string"
        && Buffer.byteLength(submittedCredential) <= 128 * 1024
        ? recovery.read(submittedCredential) : null;
      if (cached) return cached;
      return handleCredentialOperation(parsed.params, isApply, autoRestart).then((result) => {
        recovery?.remember(submittedCredential, result);
        return result;
      });
    })
      .then((result) => {
        const restartScheduled = autoRestart && result.restartRequired;
        credentialRestartScheduled = restartScheduled;
        try {
          reply(JSON.stringify({ id: parsed.id, result: autoRestart ? { restartScheduled } : result }));
        } finally {
          if (restartScheduled) {
            scheduleRestart(async () => {
              try {
                if (result.restartSharedDaemon) {
                  await result.restartSharedDaemon();
                  return false;
                }
                await restartRunningCodexDesktop({
                  codexHome: resolveCodexHome(),
                  appPath: config.codexAppPath,
                  bundleId: config.codexBundleId,
                });
                return false;
              } catch {
                console.warn("[remodex] The Codex runtime did not complete the account switch.");
                return true;
              }
            }, result.restartSharedDaemon ? () => requireIdleThreads(sendCodexRequest) : undefined).catch((error) => {
              console.error(`[remodex] Credential restart failed: ${error.message}`);
              process.exit(1);
            });
          }
        }
      })
      .catch(fail)
      .finally(() => { credentialOperation = null; });
    return true;
  }

  async function handleCredentialOperation(params, isApply, autoRestart) {
    const identity = credentialIdentity(params.credential);
    if (!identity) throw accountError("invalid_account_credential", "Select a Codex ChatGPT auth.json file.");
    const home = resolveCodexHome();
    const shared = { home, endpoint: config.codexEndpoint, server: endpointServer };
    const localDaemon = codex.mode !== "spawn" && isLocalSharedCodex(shared);
    if (isApply) {
      if (codex.mode !== "spawn" && !(localDaemon && autoRestart)) {
        throw accountError("account_external_runtime", "Credential replacement requires a Codex process managed by this bridge.");
      }
      const configSnapshot = await sendCodexRequest("config/read", { includeLayers: false });
      const storageMode = configSnapshot?.config?.cli_auth_credentials_store
        ?? configSnapshot?.config?.cliAuthCredentialsStore;
      if ((localDaemon || storageMode) && storageMode !== "file") {
        throw accountError("account_file_storage_required", "Set Codex credential storage to file on this device before replacing its credential.");
      }
      if (pendingAuthLogin.requestId || pendingAuthLogin.loginId
        || activityStore.snapshot().entries.some((entry) => entry.runtime === "active"
          && entry.source === DESKTOP_IPC_SOURCE && entry.freshness !== "stale")) {
        throw accountError("account_runtime_busy", "Finish active Codex runs and sign-ins before applying a credential.");
      }
      await requireIdleThreads(sendCodexRequest);
      if (localDaemon) {
        if (readInstalledCredential(home) === params.credential
          && await readActiveCredentialFingerprint() === credentialFingerprint(params.credential)) {
          await sendCodexRequest("account/rateLimits/read", {});
          return { restartRequired: false };
        }
        const restartSharedDaemon = await prepareSharedAccountSwitch({
          ...shared, credential: params.credential, appPath: config.codexAppPath, rpc: sendCodexRequest,
        });
        pendingCredentialReload = true;
        return { restartRequired: true, restartSharedDaemon };
      }
      const result = replaceCodexCredential(home, params.credential);
      if (result.restartRequired) pendingCredentialReload = true;
      if (!pendingCredentialReload) {
        const fingerprint = await readActiveCredentialFingerprint();
        pendingCredentialReload = desktopRestartFailed || fingerprint !== credentialFingerprint(params.credential);
      }
      return { restartRequired: pendingCredentialReload };
    }

    let installed;
    try { installed = readInstalledCredential(home); } catch {}
    let matchesInstalled = false;
    if (installed) {
      try { matchesInstalled = credentialIdentity(installed) === identity; } catch {}
    }
    if (!matchesInstalled || (codex.mode !== "spawn" && !localDaemon)) {
      return queryCredential(params.credential, { renew: params.renew === true, appPath: config.codexAppPath });
    }
    if (pendingCredentialReload) {
      throw accountError("account_restart_required", "Restart Remodex on this device before checking the new Codex account.");
    }
    const [userId, workspaceId] = JSON.parse(identity);
    const account = await sendCodexRequest("account/read", { refreshToken: false });
    if (account?.account?.type !== "chatgpt" || (account.userId && account.userId !== userId)
      || (workspaceId && account.workspaceRouting?.chatgptAccountId && account.workspaceRouting.chatgptAccountId !== workspaceId)) {
      throw accountError("account_restart_required", "Restart Remodex on this device before checking the new Codex account.");
    }
    const result = {};
    if (params.renew === true) {
      try { await sendCodexRequest("account/read", { refreshToken: true }); }
      catch { result.renewalFailed = true; }
    }
    try { result.usage = await sendCodexRequest("account/rateLimits/read", {}); }
    catch { result.usageUnavailable = true; }
    const latest = readInstalledCredential(home);
    if (latest && latest !== params.credential && credentialIdentity(latest) === identity) result.credential = latest;
    if (params.renew === true && latest === installed) result.renewalFailed = true;
    return result;
  }

  // Handles the bridge-owned auth status wrappers without exposing tokens to the phone.
  // This dispatcher stays synchronous so non-account messages can continue down the normal routing chain.
  function handleBridgeManagedAccountRequest(rawMessage, sendResponse, parsedMessage = null) {
    const parsed = parsedMessage || parseBridgeMessage(rawMessage);
    if (!parsed) {
      return false;
    }

    const method = typeof parsed?.method === "string" ? parsed.method.trim() : "";
    if (method !== "account/status/read"
      && method !== "getAuthStatus"
      && method !== "account/login/openOnMac"
      && method !== "voice/resolveAuth") {
      return false;
    }

    const requestId = parsed.id;
    const shouldRespond = requestId != null;
    readBridgeManagedAccountResult(method, parsed.params || {})
      .then((result) => {
        if (shouldRespond) {
          sendResponse(JSON.stringify({ id: requestId, result }));
        }
      })
      .catch((error) => {
        if (shouldRespond) {
          sendResponse(createJsonRpcErrorResponse(requestId, error, "auth_status_failed"));
        }
      });

    return true;
  }

  // Resolves bridge-owned account helpers like status reads and Mac-side browser opening.
  async function readBridgeManagedAccountResult(method, params) {
    switch (method) {
      case "account/status/read":
      case "getAuthStatus":
        return readSanitizedAuthStatus();
      case "account/login/openOnMac":
        return openPendingAuthLoginOnMac(params);
      case "voice/resolveAuth":
        return resolveVoiceAuth();
      default:
        throw new Error(`Unsupported bridge-managed account method: ${method}`);
    }
  }

  // Combines account/read + getAuthStatus into one safe snapshot for the phone UI.
  // The two RPCs are settled independently so one transient failure does not hide the other.
  async function readSanitizedAuthStatus() {
    if (pendingCredentialReload && credentialRestartScheduled) {
      throw accountError("account_restart_in_progress", "This device is restarting to use the new Codex credential.");
    }
    const [accountReadResult, authStatusResult, bridgeVersionInfoResult] = await Promise.allSettled([
      sendCodexRequest("account/read", {
        refreshToken: false,
      }),
      sendCodexRequest("getAuthStatus", {
        includeToken: true,
        refreshToken: false,
      }),
      readBridgePackageVersionStatus(),
    ]);

    const snapshot = composeSanitizedAuthStatusFromSettledResults({
      accountReadResult: accountReadResult.status === "fulfilled"
        ? {
          status: "fulfilled",
          value: normalizeAccountRead(accountReadResult.value),
        }
        : accountReadResult,
      authStatusResult,
      loginInFlight: Boolean(pendingAuthLogin.loginId),
      bridgeVersionInfo: bridgeVersionInfoResult.status === "fulfilled"
        ? bridgeVersionInfoResult.value
        : null,
      transportMode: codex.mode,
      hostPlatform: process.platform,
    });
    const account = accountReadResult.value;
    const authStatus = authStatusResult.value;
    if (pendingCredentialReload) return snapshot;
    const { email } = await readLiveAccountIdentity(account, authStatus,
      () => sendCodexRequest("accountSession/list", { refreshWorkspaceMetadata: false }, { timeoutMs: 4000 }));
    const fingerprint = usableCredentialFingerprint(account, authStatus);
    if (email) snapshot.email = email;
    if (fingerprint) {
      snapshot.managedCredentialStatus = { fingerprint, desktopRestartFailed };
    } else if (accountReadResult.status === "fulfilled" && authStatusResult.status === "fulfilled"
      && !isChatGPTAuthMethod(account?.account?.type) && !isChatGPTAuthMethod(authStatus?.authMethod)) {
      snapshot.managedCredentialStatus = { signedIn: false };
    }
    return snapshot;
  }

  async function readActiveCredentialFingerprint() {
    try {
      const snapshot = await readSanitizedAuthStatus();
      return snapshot.managedCredentialStatus?.fingerprint ?? null;
    } catch {
      return null;
    }
  }

  // Opens the ChatGPT sign-in URL in the default browser on the bridge Mac.
  async function openPendingAuthLoginOnMac(params) {
    if (process.platform !== "darwin") {
      const error = new Error("Opening ChatGPT sign-in on the bridge is only supported on macOS.");
      error.errorCode = "unsupported_platform";
      throw error;
    }

    const authUrl = readString(params?.authUrl) || pendingAuthLogin.authUrl;
    if (!authUrl) {
      const error = new Error("No pending ChatGPT sign-in URL is available on this bridge.");
      error.errorCode = "missing_auth_url";
      throw error;
    }

    await execFileAsync("open", [authUrl], { timeout: 15_000 });
    return {
      success: true,
      openedOnMac: true,
    };
  }

  function normalizeAccountRead(payload) {
    if (!payload || typeof payload !== "object") {
      return {
        account: null,
        requiresOpenaiAuth: true,
      };
    }

    return {
      account: payload.account && typeof payload.account === "object" ? payload.account : null,
      requiresOpenaiAuth: Boolean(payload.requiresOpenaiAuth),
    };
  }

  function createJsonRpcErrorResponse(requestId, error, defaultErrorCode) {
    return JSON.stringify({
      id: requestId,
      error: {
        code: -32000,
        message: error?.userMessage || error?.message || "Bridge request failed.",
        data: {
          errorCode: error?.errorCode || defaultErrorCode,
        },
      },
    });
  }

  function rememberForwardedRequestMethod(rawMessage) {
    const parsed = safeParseJSON(rawMessage);
    const method = typeof parsed?.method === "string" ? parsed.method.trim() : "";
    const requestId = parsed?.id;
    if (!method || requestId == null) {
      return;
    }

    pruneExpiredForwardedRequestMethods();
    if (trackedForwardedRequestMethods.has(method)) {
      forwardedRequestMethodsById.set(String(requestId), {
        method,
        createdAt: Date.now(),
      });
    }
    if (method === "workspace/readImage" && endpointMethods.has(method)) {
      const dimension = parsed.params?.maxPixelDimension || parsed.params?.previewMaxPixelDimension;
      relaySanitizedResponseMethodsById.set(String(requestId), {
        method,
        maxPixelDimension: typeof dimension === "number" || typeof dimension === "string"
          ? Number(dimension) : undefined,
        createdAt: Date.now(),
      });
    } else if (relaySanitizedRequestMethods.has(method)) {
      const trackedRequest = {
        method,
        isActiveThreadCatalog: method === "thread/list"
          && parsed.params?.archived !== true
          && !parsed.params?.cursor,
        threadListLimit: method === "thread/list" ? parsed.params?.limit : undefined,
        threadId: method === "thread/turns/list" || method === "thread/read" || method === "thread/resume"
          ? threadIdFromRequestParams(parsed.params)
          : "",
        explicitResumeCwd: method === "thread/resume" && Boolean(normalizeNonEmptyString(parsed.params?.cwd)),
        createdAt: Date.now(),
      };
      if (method === "thread/turns/list") {
        trackedRequest.skipJsonlArtifactAugmentation = false;
      }
      relaySanitizedResponseMethodsById.set(String(requestId), trackedRequest);
    }
    if (method === "thread/list") {
      const mixedCursor = decodeOpenCodeThreadListCursor(parsed.params?.cursor);
      pendingOpenCodeThreadListRequests.set(String(requestId), {
        cursor: Boolean(parsed.params?.cursor),
        archived: parsed.params?.archived === true,
        limit: parsed.params?.limit,
        openCodeOffset: mixedCursor?.openCodeOffset
          ?? (parsed.params?.cursor ? Number.MAX_SAFE_INTEGER : 0),
      });
      evictOldestEntries(pendingOpenCodeThreadListRequests, FORWARDED_REQUEST_METHODS_MAX_SIZE);
    }
  }

  // Replaces huge inline desktop-history images with lightweight references before relay encryption.
  function sanitizeRelayBoundCodexMessage(rawMessage, parsedMessage = null) {
    pruneExpiredForwardedRequestMethods();
    let normalizedMessage = normalizeRelayBoundJsonRpcMessage(rawMessage, {
      pendingRequestMethodsById: relaySanitizedResponseMethodsById,
      parsedMessage,
    });
    if (!normalizedMessage) {
      return null;
    }

    // Streaming deltas hit this path dozens of times per second; when the
    // envelope passed through normalization untouched, reuse the parse the
    // caller already paid for instead of re-parsing the same bytes.
    let parsed = normalizedMessage === rawMessage && parsedMessage
      ? parsedMessage
      : safeParseJSON(normalizedMessage);
    const sanitizedLiveMessage = sanitizeLiveUserNotification(parsed);
    if (!sanitizedLiveMessage) {
      return null;
    }
    if (sanitizedLiveMessage !== parsed) {
      parsed = sanitizedLiveMessage;
      normalizedMessage = JSON.stringify(parsed);
    }
    const responseId = parsed?.id;
    if (responseId == null) {
      return sanitizeLiveGeneratedImageMessageForRelay(normalizedMessage);
    }

    const trackedRequest = relaySanitizedResponseMethodsById.get(String(responseId));
    if (!trackedRequest) {
      return normalizedMessage;
    }
    relaySanitizedResponseMethodsById.delete(String(responseId));

    if (trackedRequest.method === "workspace/readImage") {
      if (!workspaceImageResponseFits(trackedRequest, parsed.result, Buffer.byteLength(normalizedMessage))) {
        return createJsonRpcErrorResponse(
          responseId, new Error("This image is too large to send to the phone."), "image_too_large"
        );
      }
      return normalizedMessage;
    }

    if (trackedRequest.method === "thread/list"
      || trackedRequest.method === "thread/read"
      || trackedRequest.method === "thread/resume") {
      // One walk over the rows for both enrichers instead of one traversal each.
      forEachThreadRowInResponse(trackedRequest.method, parsed, (thread) => {
        if (thread.runtimeProvider === "opencode") {
          return;
        }
        if (localCatalog) {
          reconcileLegacyHomeThreadProject(thread, legacyProjectCwdByThreadId, trackedRequest.explicitResumeCwd);
        }
        if (initializeEndpoint && trackedRequest.method === "thread/resume" && parsed.result.model) {
          threadRuntimeSettingsStore.observe(thread.id, parsed.result);
        }
        threadRuntimeSettingsStore.attachToThread(thread, {
          readCurrentSettings: trackedRequest.method !== "thread/list",
        });
        threadListProvenanceEnricher.attachToThread(thread);
        worktreeOriginEnricher.attachToThread(thread);
        if (trackedRequest.method !== "thread/list") {
          desktopIpcActionFollower?.observeThreadMetadata(thread);
        }
      });
      if (trackedRequest.method === "thread/list" && parsed.result && !Array.isArray(parsed.result)
        && typeof parsed.result === "object") {
        // The local runtime's missing-thread response is meaningful only for
        // chats previously observed in this bridge process's Codex store.
        parsed.result.remodexCatalogDeletionScope = catalogDeletionScope;
      }
      normalizedMessage = JSON.stringify(parsed);
      if (trackedRequest.isActiveThreadCatalog) {
        desktopIpcActionFollower?.observeThreadListResponse(parsed.result, { limit: trackedRequest.threadListLimit });
      }
    }

    return sanitizeThreadHistoryImagesForRelay(normalizedMessage, trackedRequest.method, trackedRequest);
  }

  function updatePendingAuthLoginFromCodexMessage(rawMessage, parsedMessage = null) {
    pruneExpiredForwardedRequestMethods();
    const parsed = parsedMessage ?? safeParseJSON(rawMessage);
    const responseId = parsed?.id;
    if (responseId != null) {
      const trackedRequest = forwardedRequestMethodsById.get(String(responseId));
      if (trackedRequest) {
        forwardedRequestMethodsById.delete(String(responseId));
        const requestMethod = trackedRequest.method;

        if (requestMethod === "account/login/start") {
          const loginId = readString(parsed?.result?.loginId);
          const authUrl = readString(parsed?.result?.authUrl);
          if (!loginId || !authUrl) {
            clearPendingAuthLogin();
            return;
          }
          pendingAuthLogin.loginId = loginId || null;
          pendingAuthLogin.authUrl = authUrl || null;
          pendingAuthLogin.requestId = String(responseId);
          pendingAuthLogin.startedAt = Date.now();
          return;
        }

        if (requestMethod === "account/login/cancel" || requestMethod === "account/logout") {
          clearPendingAuthLogin();
          return;
        }
      }
    }

    const method = typeof parsed?.method === "string" ? parsed.method.trim() : "";
    if (method === "account/login/completed") {
      clearPendingAuthLogin();
      return;
    }

    if (method === "account/updated") {
      clearPendingAuthLogin();
    }
  }

  function clearPendingAuthLogin() {
    pendingAuthLogin.loginId = null;
    pendingAuthLogin.authUrl = null;
    pendingAuthLogin.requestId = null;
    pendingAuthLogin.startedAt = 0;
  }

  function pruneExpiredForwardedRequestMethods(now = Date.now()) {
    const expiredForwarded = [];
    for (const [requestId, trackedRequest] of forwardedRequestMethodsById.entries()) {
      if (!trackedRequest || (now - trackedRequest.createdAt) >= forwardedRequestMethodTTLms) {
        expiredForwarded.push(requestId);
      }
    }
    for (const id of expiredForwarded) {
      forwardedRequestMethodsById.delete(id);
    }

    const expiredSanitized = [];
    for (const [requestId, trackedRequest] of relaySanitizedResponseMethodsById.entries()) {
      if (!trackedRequest || (now - trackedRequest.createdAt) >= forwardedRequestMethodTTLms) {
        expiredSanitized.push(requestId);
      }
    }
    for (const id of expiredSanitized) {
      relaySanitizedResponseMethodsById.delete(id);
    }

    evictOldestEntries(forwardedRequestMethodsById, FORWARDED_REQUEST_METHODS_MAX_SIZE);
    evictOldestEntries(relaySanitizedResponseMethodsById, FORWARDED_REQUEST_METHODS_MAX_SIZE);
    evictOldestEntries(jsonlArtifactItemsCacheByThread, RELAY_JSONL_ARTIFACT_CACHE_MAX_ENTRIES);
    evictOldestEntries(jsonlTurnsListRolloutCacheByThread, JSONL_ROLLOUT_PATH_CACHE_MAX_SIZE);
    evictOldestEntries(jsonlTurnsListRolloutMissCacheByThread, JSONL_ROLLOUT_PATH_CACHE_MAX_SIZE);
    evictOldestEntries(jsonlThreadCwdCacheByThread, JSONL_ROLLOUT_PATH_CACHE_MAX_SIZE);
  }

  function safeParseJSON(value) {
    try {
      return JSON.parse(value);
    } catch {
      return null;
    }
  }

  function rememberThreadFromMessage(source, rawMessage, parsedMessage = null) {
    const context = extractBridgeMessageContext(rawMessage, parsedMessage);
    if (!context.threadId) {
      return;
    }

    rememberActiveThread(context.threadId, source);
    if (shouldStartContextUsageWatcher(context)) {
      ensureContextUsageWatcher(context);
    }
  }

  // Mirrors CodexMonitor's persisted token_count fallback so the phone keeps
  // receiving context-window usage even when the runtime omits live thread usage.
  function ensureContextUsageWatcher({ threadId, turnId }) {
    const normalizedThreadId = readString(threadId);
    const normalizedTurnId = readString(turnId);
    if (!normalizedThreadId) {
      return;
    }

    const nextWatcherKey = `${normalizedThreadId}|${normalizedTurnId || "pending-turn"}`;
    if (watchedContextUsageKey === nextWatcherKey && contextUsageWatcher) {
      return;
    }

    stopContextUsageWatcher();
    watchedContextUsageKey = nextWatcherKey;
    contextUsageWatcher = createThreadRolloutActivityWatcher({
      threadId: normalizedThreadId,
      turnId: normalizedTurnId,
      onUsage: ({ threadId: usageThreadId, usage }) => {
        sendContextUsageNotification(usageThreadId, usage);
      },
      onIdle: () => {
        if (watchedContextUsageKey === nextWatcherKey) {
          stopContextUsageWatcher();
        }
      },
      onTimeout: () => {
        if (watchedContextUsageKey === nextWatcherKey) {
          stopContextUsageWatcher();
        }
      },
      onError: () => {
        if (watchedContextUsageKey === nextWatcherKey) {
          stopContextUsageWatcher();
        }
      },
    });
  }

  function stopContextUsageWatcher() {
    if (contextUsageWatcher) {
      contextUsageWatcher.stop();
    }

    contextUsageWatcher = null;
    watchedContextUsageKey = null;
  }

  function sendContextUsageNotification(threadId, usage) {
    if (!threadId || !usage) {
      return;
    }

    sendApplicationResponse(JSON.stringify({
      method: "thread/tokenUsage/updated",
      params: {
        threadId,
        usage,
      },
    }));
  }

  // The spawned/shared Codex app-server stays warm across phone reconnects.
  // When iPhone reconnects it sends initialize again, but forwarding that to the
  // already-initialized Codex transport only produces "Already initialized".
  function handleBridgeManagedHandshakeMessage(rawMessage, sendResponse = sendApplicationResponse, parsedMessage = null) {
    const parsed = parsedMessage || parseBridgeMessage(rawMessage);
    if (!parsed) {
      return false;
    }

    const method = typeof parsed?.method === "string" ? parsed.method.trim() : "";
    if (!method) {
      return false;
    }

    if (method === "initialize" && parsed.id != null) {
      const compatibilityError = bridgeManagedInitializeCompatibilityError(parsed.params || {});
      if (compatibilityError) {
        sendResponse(JSON.stringify({
          id: parsed.id,
          error: compatibilityError,
        }));
        return true;
      }

      if (codexHandshakeState !== "warm") {
        forwardedInitializeRequestIds.add(String(parsed.id));
        return false;
      }

      sendResponse(JSON.stringify({
        id: parsed.id,
        result: bridgeManagedInitializeResult(),
      }));
      return true;
    }

    if (method === "initialized") {
      return codexHandshakeState === "warm";
    }

    return false;
  }

  // Blocks bridge/app version skew before the phone starts calling newer bridge APIs.
  function bridgeManagedInitializeCompatibilityError(params) {
    const clientInfo = params && typeof params === "object" ? params.clientInfo : null;
    const clientName = normalizeNonEmptyString(clientInfo?.name);
    const clientDeviceKind = classifyClientDeviceKind(clientName);
    if (clientDeviceKind) {
      deviceState = rememberLastSeenClientDeviceKind(deviceState, clientDeviceKind);
      if (activePhoneSummary?.connected) {
        activePhoneSummary = {
          ...activePhoneSummary,
          deviceKind: clientDeviceKind,
        };
        const lastPublishedBridgeStatus = bridgeStatusPublisher.latest();
        if (lastPublishedBridgeStatus) {
          publishBridgeStatus(lastPublishedBridgeStatus);
        }
      }
    }
    if (clientName !== "codexmobile_ios") {
      return null;
    }

    const clientVersion = normalizeVersionString(clientInfo?.version);
    if (clientVersion) {
      deviceState = rememberLastSeenPhoneAppVersion(deviceState, clientVersion);
    }

    const compatibility = buildIOSAppCompatibilitySnapshot({
      bridgeVersion: bridgePackageVersion,
      iosAppVersion: clientVersion,
    });
    if (!compatibility.requiresAppUpdate) {
      return null;
    }

    logIOSAppCompatibilityWarning(buildCachedIOSAppCompatibilityWarning({
      bridgeVersion: bridgePackageVersion,
      iosAppVersion: clientVersion,
    }));

    return {
      code: -32001,
      message: compatibility.message,
      data: {
        errorCode: "ios_app_update_required",
        minimumSupportedAppVersion: MINIMUM_SUPPORTED_IOS_APP_VERSION,
        bridgeVersion: normalizeVersionString(bridgePackageVersion) || null,
        clientVersion,
        compatibleBridgeVersion: compatibility.legacyBridgeVersion,
        downgradeCommand: compatibility.downgradeCommand,
      },
    };
  }

  function logIOSAppCompatibilityWarning(warning) {
    const normalizedWarning = typeof warning === "string" ? warning.trim() : "";
    if (!normalizedWarning || normalizedWarning === lastIOSAppCompatibilityWarning) {
      return;
    }

    lastIOSAppCompatibilityWarning = normalizedWarning;
    console.warn(normalizedWarning);
  }

  function bridgeManagedInitializeResult() {
    return {
      bridgeManaged: true,
      remodexRuntimeSettingsVersion: 2,
      ...(initializeEndpoint ? { remodexSharedAppServer: true } : {}),
    };
  }

  // A phone can reconnect before the first initialize reply reaches the
  // bridge. Stock app-server accepts the first request and rejects the second
  // as already initialized even though the same transport is ready to use.
  function normalizeForwardedInitializeResponse(response) {
    if (response?.id == null || response.method != null
      || !forwardedInitializeRequestIds.delete(String(response.id))) {
      return false;
    }
    if (response.result != null) {
      codexHandshakeState = "warm";
      response.result.remodexRuntimeSettingsVersion = 2;
      return true;
    }
    if (response.error?.code === -32600 && response.error.message === "Already initialized") {
      codexHandshakeState = "warm";
      delete response.error;
      response.result = bridgeManagedInitializeResult();
      return true;
    }
    return false;
  }

  // Runs bridge-private JSON-RPC calls against the local app-server so token-bearing responses
  // can power bridge features like transcription without ever reaching the phone.
  function sendCodexRequest(method, params, { timeoutMs = 20_000 } = {}) {
    const requestId = `${BRIDGE_MANAGED_REQUEST_ID_PREFIX}${randomBytes(12).toString("hex")}`;
    const payload = JSON.stringify({
      id: requestId,
      method,
      params,
    });

    return new Promise((resolve, reject) => {
      const timeout = setTimeout(() => {
        bridgeManagedCodexRequestWaiters.delete(requestId);
        reject(new Error(`Codex request timed out: ${method}`));
      }, timeoutMs);

      bridgeManagedCodexRequestWaiters.set(requestId, {
        method,
        resolve,
        reject,
        timeout,
      });

      try {
        codex.send(payload);
      } catch (error) {
        clearTimeout(timeout);
        bridgeManagedCodexRequestWaiters.delete(requestId);
        reject(error);
      }
    });
  }

  // Intercepts responses for bridge-private requests so only user-visible app-server traffic
  // is forwarded back through secure transport.
  function handleBridgeManagedCodexResponse(rawMessage, parsedMessage = null) {
    const parsed = parsedMessage ?? safeParseJSON(rawMessage);
    if (!parsed) {
      return false;
    }

    const responseId = typeof parsed?.id === "string" ? parsed.id : null;
    if (!responseId?.startsWith(BRIDGE_MANAGED_REQUEST_ID_PREFIX)) {
      return false;
    }
    if (typeof parsed.method === "string"
      && !hasOwn(parsed, "result") && !hasOwn(parsed, "error") && !hasOwn(parsed, "payload")) {
      return false;
    }

    const waiter = bridgeManagedCodexRequestWaiters.get(responseId);
    if (!waiter) {
      // Private replies can carry credentials even after their caller timed out.
      return true;
    }

    bridgeManagedCodexRequestWaiters.delete(responseId);
    clearTimeout(waiter.timeout);

    if (parsed.error) {
      const error = new Error(parsed.error.message || `Codex request failed: ${waiter.method}`);
      error.code = parsed.error.code;
      error.data = parsed.error.data;
      waiter.reject(error);
      return true;
    }

    waiter.resolve(readBridgeManagedSuccessPayload(parsed));
    return true;
  }

  // Normalizes private app-server responses before the bridge re-wraps them for iOS.
  function readBridgeManagedSuccessPayload(parsed) {
    if (Object.prototype.hasOwnProperty.call(parsed, "result")) {
      return parsed.result ?? null;
    }
    if (Object.prototype.hasOwnProperty.call(parsed, "payload")) {
      return parsed.payload ?? null;
    }
    return null;
  }

  function failBridgeManagedCodexRequests(error) {
    for (const waiter of bridgeManagedCodexRequestWaiters.values()) {
      clearTimeout(waiter.timeout);
      waiter.reject(error);
    }
    bridgeManagedCodexRequestWaiters.clear();
  }

  function publishBridgeStatus(status) {
    bridgeStatusPublisher.publish({
      ...status,
      activeDevice: activePhoneSummary,
      activePhone: activePhoneSummary,
    });
  }

  // Refreshes the relay's trusted-mac index after the QR bootstrap locks in a phone identity.
  function sendRelayRegistrationUpdate(nextDeviceState) {
    deviceState = nextDeviceState;
    if (socket?.readyState !== WebSocket.OPEN) {
      return;
    }

    socket.send(JSON.stringify({
      kind: "relayMacRegistration",
      registration: buildMacRegistration(nextDeviceState, pairingSession),
    }));
  }

  function readBridgePreferences() {
    return {
      success: true,
      preferences: {
        keepMacAwake: config.keepMacAwakeEnabled !== false,
      },
      applied: bridgeWakeAssertion.active,
    };
  }

  function updateBridgePreferences(preferences = {}) {
    const nextKeepMacAwakeEnabled = preferences.keepMacAwake !== false;
    config.keepMacAwakeEnabled = nextKeepMacAwakeEnabled;
    bridgeWakeAssertion.setEnabled?.(nextKeepMacAwakeEnabled);

    try {
      persistBridgePreferences({
        keepMacAwakeEnabled: nextKeepMacAwakeEnabled,
      });
    } catch (error) {
      const nextError = new Error("Could not save the bridge preference on this Mac.");
      nextError.errorCode = "bridge_preferences_persist_failed";
      nextError.userMessage = nextError.message;
      nextError.cause = error;
      throw nextError;
    }

    return readBridgePreferences();
  }

  let bridgeUpdatePending = false;
  async function readPackageVersions() {
    const [bridge] = await Promise.all([readBridgePackageVersionStatus(), relayVersionLookup]);
    const localRelay = bridge.bridgeCanInstallRelease ? readManagedRelay() : null;
    return {
      ...bridge,
      ...bridgeHostMetadata(process.platform, codex.mode, bridge.bridgeCanInstallRelease),
      relayVersion,
      managedRelayVersion: componentVersion(localRelay?.version),
      relayCanInstallRelease: Boolean(localRelay),
    };
  }

  async function updateBridgePackageAndRestart({ includeRelay = false } = {}) {
    if (bridgeUpdatePending) {
      throw Object.assign(new Error("A bridge update is already scheduled."), { errorCode: "bridge_update_in_progress" });
    }
    bridgeUpdatePending = true;
    try {
      if (includeRelay && !readManagedRelay()) {
        throw new Error("No active Relay from this server kit is managed by this user.");
      }
      const version = scheduleBridgeUpdate
        ? await scheduleBridgeUpdate({ includeRelay })
        : await scheduleInstalledBridgeUpdate({ logsDir: resolveBridgeLogsDir(), includeRelay });
      // Keep an installation in flight while its independent worker takes over.
      const reset = setTimeout(() => { bridgeUpdatePending = false; }, 5 * 60_000);
      reset.unref();
      return { success: true, version, restartScheduled: true, ...(includeRelay ? { relayVersion: version } : {}) };
    } catch (error) {
      bridgeUpdatePending = false;
      const message = truncateCommandOutput(error?.stderr || error?.message) || "Could not schedule the bridge update.";
      throw Object.assign(new Error(message, { cause: error }), {
        errorCode: "bridge_update_failed",
        userMessage: message,
      });
    }
  }

  return {
    relaySessionId: sessionId,
    stop: stopBridge,
  };
}

function componentVersion(value) {
  return typeof value === "string" && /^\d{1,6}\.\d{1,6}\.\d{1,6}$/.test(value) ? value : null;
}

// Some reverse proxies strip custom WebSocket upgrade headers but forward
// ordinary HTTP response headers. Query only the configured relay's health URL.
async function readRelayHealthVersion(relayBaseUrl) {
  try {
    const url = new URL(relayBaseUrl);
    if (url.protocol !== "ws:" && url.protocol !== "wss:") return null;
    url.protocol = url.protocol === "wss:" ? "https:" : "http:";
    url.pathname = url.pathname.replace(/(?:\/relay)?\/?$/, "/health");
    url.search = "";
    url.hash = "";
    url.username = "";
    url.password = "";
    const response = await fetch(url, {
      method: "HEAD", redirect: "error", cache: "no-store", signal: AbortSignal.timeout(1_500),
    });
    return response.ok ? componentVersion(response.headers.get("x-remodex-relay-version")) : null;
  } catch {
    return null;
  }
}

// Holds a single macOS idle-sleep assertion for as long as the bridge process stays alive.
function createMacOSBridgeWakeAssertion({
  platform = process.platform,
  pid = process.pid,
  spawnImpl = spawn,
  consoleImpl = console,
  enabled = true,
} = {}) {
  if (platform !== "darwin") {
    return {
      active: false,
      enabled: false,
      setEnabled() {
        return { active: false, enabled: false };
      },
      stop() {},
    };
  }

  let desiredEnabled = Boolean(enabled);
  let child = null;

  function stop() {
    if (!child || child.killed || typeof child.kill !== "function") {
      child = null;
      return;
    }

    try {
      child.kill();
    } catch {}
    child = null;
  }

  function start() {
    if (!desiredEnabled || child) {
      return;
    }

    try {
      const nextChild = spawnImpl("/usr/bin/caffeinate", ["-i", "-w", String(pid)], {
        stdio: "ignore",
      });

      nextChild.on?.("error", (error) => {
        consoleImpl.warn(`[remodex] Failed to hold the Mac awake while the bridge is active: ${error.message}`);
      });
      nextChild.on?.("exit", () => {
        if (child === nextChild) {
          child = null;
        }
      });
      nextChild.unref?.();
      child = nextChild;
    } catch (error) {
      consoleImpl.warn(
        `[remodex] Failed to start the bridge wake assertion: ${(error && error.message) || "unknown error"}`
      );
      child = null;
    }
  }

  function setEnabled(nextEnabled) {
    desiredEnabled = Boolean(nextEnabled);
    if (desiredEnabled) {
      start();
    } else {
      stop();
    }

    return {
      active: Boolean(child && !child.killed),
      enabled: desiredEnabled,
    };
  }

  start();

  return {
    get active() {
      return Boolean(child && !child.killed);
    },
    get enabled() {
      return desiredEnabled;
    },
    setEnabled,
    stop,
  };
}

// Registers the canonical Mac identity and the one trusted phone allowed for auto-resolve.
function buildMacRegistrationHeaders(deviceState, pairingSession) {
  const registration = buildMacRegistration(deviceState, pairingSession);
  const headers = {
    "x-mac-device-id": registration.macDeviceId,
    "x-mac-identity-public-key": registration.macIdentityPublicKey,
    "x-machine-name": registration.displayName,
    "x-pairing-code": registration.pairingCode,
    "x-pairing-version": registration.pairingVersion ? String(registration.pairingVersion) : "",
    "x-pairing-expires-at": registration.pairingExpiresAt ? String(registration.pairingExpiresAt) : "",
  };
  if (registration.trustedPhoneDeviceId && registration.trustedPhonePublicKey) {
    headers["x-trusted-phone-device-id"] = registration.trustedPhoneDeviceId;
    headers["x-trusted-phone-public-key"] = registration.trustedPhonePublicKey;
  }
  return headers;
}

function buildMacRegistration(deviceState, pairingSession) {
  const trustedPhoneEntry = Object.entries(deviceState?.trustedPhones || {})[0] || null;
  return {
    macDeviceId: normalizeNonEmptyString(deviceState?.macDeviceId),
    macIdentityPublicKey: normalizeNonEmptyString(deviceState?.macIdentityPublicKey),
    displayName: normalizeNonEmptyString(os.hostname()),
    trustedPhoneDeviceId: normalizeNonEmptyString(trustedPhoneEntry?.[0]),
    trustedPhonePublicKey: normalizeNonEmptyString(trustedPhoneEntry?.[1]),
    pairingCode: normalizeNonEmptyString(pairingSession?.pairingCode),
    pairingVersion: Number.isInteger(pairingSession?.pairingPayload?.v) ? pairingSession.pairingPayload.v : 0,
    pairingExpiresAt: Number.isFinite(pairingSession?.pairingPayload?.expiresAt)
      ? pairingSession.pairingPayload.expiresAt
      : 0,
  };
}

function buildActivePhoneSummary(session, deviceState = null) {
  const phoneFingerprint = shortFingerprint(session?.phoneDeviceId);
  if (!phoneFingerprint) {
    return null;
  }

  return {
    connected: true,
    phoneFingerprint,
    deviceKind: normalizeNonEmptyString(deviceState?.lastSeenDeviceKind) || null,
    handshakeMode: normalizeNonEmptyString(session?.handshakeMode) || null,
    keyEpoch: Number.isFinite(session?.keyEpoch) ? session.keyEpoch : null,
    updatedAt: new Date().toISOString(),
  };
}

function classifyClientDeviceKind(clientName) {
  const normalized = normalizeNonEmptyString(clientName).toLowerCase();
  if (!normalized) {
    return null;
  }
  if (normalized.includes("android")) {
    return "android";
  }
  if (normalized.includes("ios") || normalized.includes("iphone")) {
    return "iphone";
  }
  if (normalized.includes("macos") || normalized.includes("mac")) {
    return "mac";
  }
  return null;
}

function shortFingerprint(value) {
  const normalized = normalizeNonEmptyString(value);
  if (!normalized) {
    return null;
  }
  return createHash("sha256").update(normalized).digest("hex").slice(0, 8);
}

// Forces app-server summary generation off for models whose Responses API calls
// reject reasoning.summary, while leaving the phone-facing runtime choice intact.
function disableUnsupportedReasoningSummaryForTurnStart(rawMessage) {
  const parsed = parseBridgeJSON(rawMessage);
  if (!parsed || parsed.method !== "turn/start") {
    return rawMessage;
  }

  const params = parsed.params && typeof parsed.params === "object" && !Array.isArray(parsed.params)
    ? parsed.params
    : null;
  if (!params || params.summary === "none") {
    return rawMessage;
  }

  const model = readTurnStartModel(params);
  if (!MODELS_WITHOUT_REASONING_SUMMARY.has(model)) {
    return rawMessage;
  }

  return JSON.stringify({
    ...parsed,
    params: {
      ...params,
      summary: "none",
    },
  });
}

// Upgrade the old phone wire convention once at ingress. Internally an omitted
// speed always inherits; modern clients distinguish that from explicit Standard.
function normalizePhoneRuntimeRequest(rawMessage) {
  const parsed = parseBridgeJSON(rawMessage);
  if (!parsed || !["turn/start", "thread/start", "thread/settings/update"].includes(parsed.method)
    || !parsed.params || typeof parsed.params !== "object") return rawMessage;
  const params = { ...parsed.params };
  if (parsed.method === "turn/start" && params.remodexRuntimeSettingsVersion !== 2
    && !hasOwn(params, "serviceTier") && !hasOwn(params, "service_tier")) {
    params.serviceTier = "default";
  }
  delete params.remodexRuntimeSettingsVersion;
  if (hasOwn(params, "serviceTier") && params.serviceTier != null) {
    params.serviceTier = normalizeServiceTier(params.serviceTier)
      ?? (parsed.method === "thread/settings/update" ? null : "default");
  }
  return JSON.stringify({ ...parsed, params });
}

function normalizeTurnStartParamsForCodex(params) {
  const normalizedRawMessage = normalizeTurnStartForCodex(JSON.stringify({
    method: "turn/start",
    params,
  }));
  const parsed = parseBridgeJSON(normalizedRawMessage);
  return parsed?.params && typeof parsed.params === "object" && !Array.isArray(parsed.params)
    ? parsed.params
    : params;
}

// A turn/start can carry the same runtime choice twice: in the legacy top-level
// model/effort fields and in collaborationMode.settings. Codex treats the nested
// collaboration settings as authoritative, so a stale Desktop value there can
// silently override the model selected on the phone. Keep both representations
// aligned before either direct app-server forwarding or Desktop-follower routing.
function normalizeTurnStartForCodex(rawMessage) {
  const parsed = parseBridgeJSON(rawMessage);
  if (!parsed || parsed.method !== "turn/start") {
    return rawMessage;
  }

  const params = parsed.params && typeof parsed.params === "object" && !Array.isArray(parsed.params)
    ? parsed.params
    : null;
  if (!params) {
    return rawMessage;
  }

  const model = normalizeNonEmptyString(params.model);
  const effort = normalizeNonEmptyString(params.effort);
  let changed = false;
  let nextParams = params;

  for (const collaborationKey of ["collaborationMode", "collaboration_mode"]) {
    const collaborationMode = nextParams[collaborationKey];
    const settings = collaborationMode?.settings;
    if (!settings || typeof settings !== "object" || Array.isArray(settings)) {
      continue;
    }

    const nextSettings = { ...settings };
    let settingsChanged = false;
    if (model && normalizeNonEmptyString(settings.model) !== model) {
      nextSettings.model = model;
      settingsChanged = true;
    }
    if (effort && normalizeNonEmptyString(settings.reasoning_effort) !== effort) {
      nextSettings.reasoning_effort = effort;
      settingsChanged = true;
    }
    if (!settingsChanged) {
      continue;
    }

    nextParams = {
      ...nextParams,
      [collaborationKey]: {
        ...collaborationMode,
        settings: nextSettings,
      },
    };
    changed = true;
  }

  const alignedRawMessage = changed
    ? JSON.stringify({ ...parsed, params: nextParams })
    : rawMessage;
  return disableUnsupportedReasoningSummaryForTurnStart(alignedRawMessage);
}

function readTurnStartModel(params) {
  return normalizeNonEmptyString(params?.model).toLowerCase()
    || normalizeNonEmptyString(params?.collaborationMode?.settings?.model).toLowerCase()
    || normalizeNonEmptyString(params?.collaboration_mode?.settings?.model).toLowerCase();
}

function extractBridgeMessageContext(rawMessage, parsedMessage = null) {
  const parsed = parsedMessage ?? parseBridgeJSON(rawMessage);
  if (!parsed) {
    return { method: "", threadId: null, turnId: null };
  }

  const method = parsed?.method;
  const params = parsed?.params;
  const threadId = extractThreadId(method, params);
  const turnId = extractTurnId(method, params);

  return {
    method: typeof method === "string" ? method : "",
    threadId,
    turnId,
  };
}

function shouldStartContextUsageWatcher(context) {
  if (!context?.threadId) {
    return false;
  }

  return context.method === "turn/start"
    || context.method === "turn/started";
}

function extractThreadId(method, params) {
  if (method === "turn/start" || method === "turn/started") {
    return (
      readString(params?.threadId)
      || readString(params?.thread_id)
      || readString(params?.turn?.threadId)
      || readString(params?.turn?.thread_id)
    );
  }

  if (method === "thread/start" || method === "thread/started") {
    return (
      readString(params?.threadId)
      || readString(params?.thread_id)
      || readString(params?.thread?.id)
      || readString(params?.thread?.threadId)
      || readString(params?.thread?.thread_id)
    );
  }

  if (method === "turn/completed") {
    return (
      readString(params?.threadId)
      || readString(params?.thread_id)
      || readString(params?.turn?.threadId)
      || readString(params?.turn?.thread_id)
    );
  }

  return null;
}

function extractTurnId(method, params) {
  if (method === "turn/started" || method === "turn/completed") {
    return (
      readString(params?.turnId)
      || readString(params?.turn_id)
      || readString(params?.id)
      || readString(params?.turn?.id)
      || readString(params?.turn?.turnId)
      || readString(params?.turn?.turn_id)
    );
  }

  return null;
}

function readString(value) {
  return typeof value === "string" && value ? value : null;
}

function normalizeNonEmptyString(value) {
  return typeof value === "string" && value.trim() ? value.trim() : "";
}

function truncateCommandOutput(value, maxChars = 1_200) {
  const normalized = normalizeNonEmptyString(value);
  if (!normalized || normalized.length <= maxChars) {
    return normalized;
  }
  return `...${normalized.slice(-maxChars)}`;
}


// Keeps app-server responses in the JSON-RPC shape that the App Store iOS client decodes.
function normalizeRelayBoundJsonRpcMessage(rawMessage, {
  pendingRequestMethodsById = null,
  // Optional pre-parsed envelope shared by the caller; treated as read-only.
  parsedMessage = null,
} = {}) {
  const parsed = parsedMessage ?? parseBridgeJSON(rawMessage);
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return null;
  }

  const hasMethod = typeof parsed.method === "string" && parsed.method.length > 0;
  const hasResponseId = parsed.id !== undefined && parsed.id !== null;
  const hasResult = Object.prototype.hasOwnProperty.call(parsed, "result");
  const hasError = Object.prototype.hasOwnProperty.call(parsed, "error");
  const hasPayload = Object.prototype.hasOwnProperty.call(parsed, "payload");
  if (hasResponseId && !hasMethod && !hasResult && !hasError && hasPayload) {
    const { payload, ...rest } = parsed;
    return JSON.stringify({
      ...rest,
      result: payload ?? null,
    });
  }

  if (hasResponseId && !hasMethod && hasResult && !hasError) {
    const unwrappedResult = unwrapAppServerPayloadResult(parsed.result);
    if (unwrappedResult !== parsed.result) {
      return JSON.stringify({
        ...parsed,
        result: unwrappedResult,
      });
    }
  }

  if (hasMethod && hasResponseId && !isRelayBoundServerRequestMethod(parsed.method)) {
    const trackedRequest = pendingRequestMethodsById?.get(String(parsed.id));
    const isTrackedResponse = trackedRequest?.method === parsed.method
      && (hasResult || hasError || hasPayload);
    if (isTrackedResponse) {
      const { method, payload, ...rest } = parsed;
      if (!hasResult && !hasError && hasPayload) {
        return JSON.stringify({
          ...rest,
          result: payload ?? null,
        });
      }
      if (hasResult && !hasError) {
        return JSON.stringify({
          ...rest,
          result: unwrapAppServerPayloadResult(rest.result),
        });
      }
      return JSON.stringify(rest);
    }

    return null;
  }

  if (!hasMethod && !hasResponseId) {
    return null;
  }

  return rawMessage;
}

function unwrapAppServerPayloadResult(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return value;
  }
  if (!Object.prototype.hasOwnProperty.call(value, "payload")) {
    return value;
  }

  const payload = value.payload;
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return value;
  }

  const directPayloadKeys = [
    "data",
    "items",
    "threads",
    "turns",
    "thread",
  ];
  const hasDirectResultPayload = directPayloadKeys.some((key) => (
    Object.prototype.hasOwnProperty.call(payload, key)
  ));
  if (!hasDirectResultPayload) {
    return value;
  }

  return {
    ...value,
    ...payload,
  };
}

function isRelayBoundServerRequestMethod(method) {
  return method === "item/tool/requestUserInput"
    || method === "tool/requestUserInput"
    || method.endsWith("requestApproval");
}

function persistBridgePreferences(
  {
    keepMacAwakeEnabled,
  },
  {
    readDaemonConfigImpl = readDaemonConfig,
    writeDaemonConfigImpl = writeDaemonConfig,
  } = {}
) {
  writeDaemonConfigImpl({
    ...(readDaemonConfigImpl() || {}),
    keepMacAwakeEnabled,
  });
}

function shouldSuppressRolloutMirrorForThread(
  threadId,
  { desktopIpcActionFollower = null, desktopIpcLiveOwner = null } = {},
  context = {}
) {
  // Desktop ownership is an expiring live lease, not a permanent boolean. A
  // stale IPC snapshot used to mute an actively growing rollout forever.
  const followerIsFresh = typeof desktopIpcActionFollower?.hasFreshLiveThreadState === "function"
    ? desktopIpcActionFollower.hasFreshLiveThreadState(threadId, context)
    : desktopIpcActionFollower?.hasLiveThreadState(threadId);
  const ownerIsFresh = typeof desktopIpcLiveOwner?.isFreshThreadOwned === "function"
    ? desktopIpcLiveOwner.isFreshThreadOwned(threadId)
    : false;
  return Boolean(followerIsFresh) || Boolean(ownerIsFresh);
}

function isOpenCodeRequest(message, runtime) {
  const method = readString(message?.method);
  if (!method || method.startsWith("workspace/")) {
    return false;
  }
  if (method === "remodex/opencode/models") {
    return true;
  }
  if (method === "thread/start" && message?.params?.runtimeProvider === "opencode") {
    return true;
  }
  const threadId = threadIdFromRequestParams(message?.params)
    || readString(message?.params?.conversationId);
  return Boolean(threadId && runtime.handlesThreadId(threadId));
}

function routeLocalRuntimeSettingsRequest(message, {
  desktopIpcLiveOwner,
  desktopIpcActionFollower,
  sendCodexRequest,
  threadRuntimeSettingsStore,
  sendApplicationResponse,
  createJsonRpcErrorResponse,
}) {
  if (message?.method !== "thread/settings/update" || message.id == null) {
    return false;
  }
  const { threadId, ...settings } = message.params || {};
  // A missing Desktop snapshot after bridge restart is not proof the local
  // app-server owns this task. The follower handles known Desktop tasks before
  // this branch; unknown ownership must not create a competing local writer.
  const liveOwnerHasThread = Boolean(desktopIpcLiveOwner?.isThreadOwned(threadId));
  const acquiredByLocalResume = Boolean(desktopIpcActionFollower?.isLocallyAcquiredThread(threadId));
  if (desktopIpcLiveOwner && !liveOwnerHasThread && !acquiredByLocalResume) {
    sendApplicationResponse(JSON.stringify({
      id: message.id,
      error: {
        code: -32000,
        message: "Could not confirm this task's owner yet. Reopen the task and retry.",
      },
    }));
    return true;
  }
  const update = liveOwnerHasThread && desktopIpcLiveOwner?.updateThreadSettings
    ? desktopIpcLiveOwner.updateThreadSettings(threadId, settings)
    : sendCodexRequest("thread/settings/update", { threadId, ...settings }).then(() => ({
      runtimeSettings: threadRuntimeSettingsStore.commit(threadId, settings, { source: "phone" }),
    }));
  Promise.resolve(update).then((result) => {
    sendApplicationResponse(JSON.stringify({ id: message.id, result }));
  }).catch((error) => {
    sendApplicationResponse(createJsonRpcErrorResponse(message.id, error, "runtime_settings_update_failed"));
  });
  return true;
}

// Keep Codex's page intact. Fill only its free slots with OpenCode rows, then
// carry the OpenCode offset alongside Codex's opaque cursor. This bounds each
// relay frame without losing either provider's older pages.
function mergeOpenCodeThreadsIntoListResponse(rawMessage, openCodeThreads, options = {}) {
  const response = safeParseBridgeResponse(rawMessage);
  if (!response?.result || !Array.isArray(openCodeThreads)) {
    return rawMessage;
  }
  const result = response.result;
  const key = Array.isArray(result.data) ? "data"
    : Array.isArray(result.items) ? "items"
      : Array.isArray(result.threads) ? "threads"
        : null;
  if (!key) {
    return rawMessage;
  }
  const limit = Number.isSafeInteger(options.limit) && options.limit > 0
    ? options.limit : THREAD_LIST_DEFAULT_LIMIT;
  const codexRows = result[key];
  if (codexRows.length > limit) {
    return oversizedThreadListError(response.id, "Codex returned more thread rows than the requested limit");
  }
  const openCodeRows = openCodeThreads
    .filter((row) => row && typeof row.id === "string")
    .sort((a, b) => threadListTimestamp(b.updatedAt ?? b.createdAt)
      - threadListTimestamp(a.updatedAt ?? a.createdAt) || a.id.localeCompare(b.id));
  const seen = new Set(codexRows.map((row) => row?.id));
  const rows = codexRows.slice();
  let offset = Math.min(Math.max(0, options.openCodeOffset || 0), openCodeRows.length);
  const codexCursor = result.nextCursor ?? result.next_cursor ?? null;
  const setPage = () => {
    const merged = rows.slice().sort((a, b) =>
      threadListTimestamp(b.updatedAt ?? b.createdAt) - threadListTimestamp(a.updatedAt ?? a.createdAt)
    );
    result[key] = merged;
    if (result.payload && Array.isArray(result.payload[key])) result.payload[key] = merged;
    result.nextCursor = offset < openCodeRows.length
      ? encodeOpenCodeThreadListCursor({ codexCursor, openCodeOffset: offset, archived: options.archived === true })
      : codexCursor;
    if (Object.hasOwn(result, "next_cursor")) result.next_cursor = result.nextCursor;
    return JSON.stringify(response);
  };
  let encoded = setPage();
  if (Buffer.byteLength(encoded, "utf8") > RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
    return oversizedThreadListError(response.id, "Codex thread list exceeds the relay payload budget");
  }
  while (rows.length < limit && offset < openCodeRows.length) {
    const row = openCodeRows[offset];
    offset += 1;
    if (seen.has(row.id)) continue;
    rows.push(row);
    seen.add(row.id);
    const candidate = setPage();
    if (Buffer.byteLength(candidate, "utf8") > RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
      rows.pop();
      seen.delete(row.id);
      offset -= 1;
      break;
    }
    encoded = candidate;
  }
  if (offset < openCodeRows.length) {
    encoded = setPage();
    if (rows.length === 0 && codexCursor == null) {
      return oversizedThreadListError(response.id, "OpenCode thread row exceeds the relay payload budget");
    }
  }
  return encoded;
}

function encodeOpenCodeThreadListCursor({ codexCursor, openCodeOffset, archived }) {
  return OPEN_CODE_THREAD_LIST_CURSOR_PREFIX + Buffer.from(JSON.stringify({
    c: codexCursor,
    o: openCodeOffset,
    a: archived,
  })).toString("base64url");
}

function decodeOpenCodeThreadListCursor(value) {
  if (typeof value !== "string" || !value.startsWith(OPEN_CODE_THREAD_LIST_CURSOR_PREFIX)) return null;
  try {
    const cursor = JSON.parse(Buffer.from(value.slice(OPEN_CODE_THREAD_LIST_CURSOR_PREFIX.length), "base64url").toString("utf8"));
    if (!cursor || !Number.isSafeInteger(cursor.o) || cursor.o < 0 || typeof cursor.a !== "boolean") return null;
    if (cursor.c != null && typeof cursor.c !== "string"
      && (typeof cursor.c !== "object" || Array.isArray(cursor.c))) return null;
    return { codexCursor: cursor.c, openCodeOffset: cursor.o, archived: cursor.a };
  } catch {
    return null;
  }
}

function oversizedThreadListError(id, message) {
  return JSON.stringify({ id, error: { code: -32000, message } });
}

function safeParseBridgeResponse(rawMessage) {
  try {
    return JSON.parse(rawMessage);
  } catch {
    return null;
  }
}

function threadListTimestamp(value) {
  if (typeof value === "number" && Number.isFinite(value)) {
    return Math.abs(value) < 10_000_000_000 ? value * 1_000 : value;
  }
  if (typeof value === "string") {
    const numeric = Number(value);
    if (Number.isFinite(numeric) && value.trim()) {
      return threadListTimestamp(numeric);
    }
    return Date.parse(value) || 0;
  }
  return 0;
}

module.exports = {
  annotateTurnStateProbeWithMirrorActiveTurn,
  buildThreadTurnsListRelaySanitizeContext,
  buildHeartbeatBridgeStatus,
  canonicalThreadTurnsListRequest,
  createBridgeSessionSupervisor,
  createMacOSBridgeWakeAssertion,
  createThreadTurnsListFastPageCoordinator,
  decodeOpenCodeThreadListCursor,
  disableUnsupportedReasoningSummaryForTurnStart,
  fetchAdaptiveThreadTurnsListForRelay,
  hasRelayConnectionGoneStale,
  isContextualUserItemNotification,
  isOpenCodeRequest,
  mergeOpenCodeThreadsIntoListResponse,
  maybeMergeLatestJsonlTurnIntoTurnsListResponse,
  normalizeTurnStartForCodex,
  normalizePhoneRuntimeRequest,
  normalizeRelayBoundJsonRpcMessage,
  persistBridgePreferences,
  resolveJsonlTurnsListRolloutPathForFallback,
  routeLocalRuntimeSettingsRequest,
  sanitizeLiveGeneratedImageMessageForRelay,
  sanitizeLiveUserNotification,
  sanitizeThreadHistoryImagesForRelay,
  shouldSuppressRolloutMirrorForThread,
  startBridge,
};
