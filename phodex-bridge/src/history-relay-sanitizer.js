// FILE: history-relay-sanitizer.js
// Purpose: Sanitizes, compacts, and augments thread/read and thread/turns/list payloads for relay delivery.
// Layer: Bridge service module
// Exports: createHistoryRelaySanitizerModule

const fs = require("fs");
const os = require("os");
const path = require("path");
const { sanitizeInlineHistoryImageContentItem } = require("./history-image");
const { resolveCodexGeneratedImagesRoot } = require("./codex-home");
const {
  isContextualUserText,
  isUserRoleItem,
  readUserItemText,
  sanitizeUserRoleItem,
  visibleUserPromptText,
} = require("./desktop-ipc-shared");
const {
  parseSessionJsonlTurns,
  readRecentSessionJsonlCwd,
  readRecentSessionJsonlTurns,
  readSessionJsonlMetadataFromFile,
} = require("./session-jsonl-history");
const { hasOwn } = require("./codex-runtime-settings");
const { buildApplyPatchFileChangeItem } = require("./apply-patch-changes");

const JSONL_ROLLOUT_PATH_CACHE_MAX_SIZE = 200;

function createHistoryRelaySanitizerModule({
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
  getCompactEmergencySingleTurnForRelay,
  getHasRelayCursor,
  getFindTurnsListResultKey,
}) {
// Shrinks thread history snapshots/pages for mobile relay delivery.
// This elides bulky blobs and replaces oversized older history with a compact marker.
function sanitizeThreadHistoryImagesForRelay(rawMessage, requestMethod, requestContext = {}) {
  if (requestMethod === "thread/turns/list") {
    return sanitizeThreadTurnsListForRelay(rawMessage, requestContext);
  }

  if (requestMethod !== "thread/read" && requestMethod !== "thread/resume") {
    return rawMessage;
  }

  const parsed = parseBridgeJSON(rawMessage);
  const thread = parsed?.result?.thread;
  if (!thread || typeof thread !== "object" || !Array.isArray(thread.turns)) {
    return rawMessage;
  }

  const threadId = normalizeNonEmptyString(requestContext?.threadId)
    || normalizeNonEmptyString(thread.id)
    || normalizeNonEmptyString(thread.threadId)
    || normalizeNonEmptyString(thread.thread_id);

  // Oversized histories get their turn window trimmed before the per-turn sanitize
  // and augment passes so full-history work is not spent on turns the payload
  // budget discards anyway. The byte-budget trim below still enforces the cap.
  const didPreTrimTurnWindow = Buffer.byteLength(rawMessage, "utf8") > RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES
    && thread.turns.length > RELAY_HISTORY_RECENT_TURN_TARGET;
  const workingTurns = didPreTrimTurnWindow
    ? thread.turns.slice(-RELAY_HISTORY_RECENT_TURN_TARGET)
    : thread.turns;
  const workingThread = didPreTrimTurnWindow ? { ...thread, turns: workingTurns } : thread;
  const trimOptions = didPreTrimTurnWindow
    ? {
      preOmittedTurnCount: thread.turns.length - workingTurns.length,
      compactionIdSource: thread.turns[0],
    }
    : {};

  const { turns: sanitizedTurns, didSanitize } = sanitizeRelayHistoryTurns(workingTurns, threadId);
  // Modern app-server rows carry project ownership. Their current cwd (or the
  // explicit resume selection) can differ from the rollout's original cwd.
  const preserveCwd = requestContext.explicitResumeCwd
    || (hasOwn(workingThread, "projectId") && path.isAbsolute(normalizeNonEmptyString(workingThread.cwd)));
  const { thread: threadWithJsonlMetadata, didAugment: didAugmentThreadMetadata } = preserveCwd
    ? { thread: workingThread, didAugment: false }
    : augmentRelayThreadWithJsonlMetadata(workingThread, threadId);
  const { turns: augmentedTurns, didAugment } = augmentRelayHistoryTurnsWithJsonlArtifacts(
    sanitizedTurns,
    threadId,
    { includeHistoryItems: true }
  );

  if (!didSanitize && !didAugment && !didAugmentThreadMetadata && !didPreTrimTurnWindow) {
    const trimmedPayload = trimThreadPayloadForRelay(parsed, thread);
    return trimmedPayload == null ? rawMessage : trimmedPayload;
  }

  const sanitizedPayload = JSON.stringify({
    ...parsed,
    result: {
      ...parsed.result,
      thread: {
        ...threadWithJsonlMetadata,
        turns: augmentedTurns,
      },
    },
  });

  return trimThreadPayloadForRelay(parseBridgeJSON(sanitizedPayload), null, trimOptions) ?? sanitizedPayload;
}

function sanitizeThreadTurnsListForRelay(rawMessage, requestContext = {}) {
  const parsed = parseBridgeJSON(rawMessage);
  const result = parsed?.result;
  if (!result || typeof result !== "object" || Array.isArray(result)) {
    return rawMessage;
  }

  const turnsKey = ["data", "items", "turns"].find((key) => Array.isArray(result[key]));
  if (!turnsKey) {
    return rawMessage;
  }

  const threadId = normalizeNonEmptyString(requestContext?.threadId)
    || normalizeNonEmptyString(result.threadId)
    || normalizeNonEmptyString(result.thread_id)
    || normalizeNonEmptyString(result.thread?.id)
    || normalizeNonEmptyString(result.thread?.threadId)
    || normalizeNonEmptyString(result.thread?.thread_id)
    || inferThreadIdFromTurns(result[turnsKey]);
  const { turns: sanitizedTurns, didSanitize } = sanitizeRelayHistoryTurns(result[turnsKey], threadId);
  const shouldAugmentJsonlArtifacts = requestContext?.skipJsonlArtifactAugmentation !== true;
  const { turns: augmentedTurns, didAugment } = shouldAugmentJsonlArtifacts
    ? augmentRelayHistoryTurnsWithJsonlArtifacts(sanitizedTurns, threadId)
    : { turns: sanitizedTurns, didAugment: false };
  const didChange = didSanitize || didAugment;
  const sanitizedParsed = didChange
    ? {
      ...parsed,
      result: {
        ...result,
        [turnsKey]: augmentedTurns,
      },
    }
    : parsed;

  return trimTurnsListPayloadForRelay(sanitizedParsed, turnsKey, didChange ? null : rawMessage);
}

function augmentRelayThreadWithJsonlMetadata(thread, threadId = "") {
  const cwd = readJsonlThreadCwd(threadId);
  if (!cwd || !thread || typeof thread !== "object") {
    return { thread, didAugment: false };
  }

  if (normalizeNonEmptyString(thread.cwd) === cwd
    && normalizeNonEmptyString(thread.current_working_directory) === cwd) {
    return { thread, didAugment: false };
  }

  return {
    thread: {
      ...thread,
      cwd,
      current_working_directory: cwd,
    },
    didAugment: true,
  };
}

function reconcileLegacyHomeThreadProject(thread, cwdCache, explicitResumeCwd) {
  const cwd = normalizeNonEmptyString(thread.cwd);
  const home = path.resolve(os.homedir());
  if (!path.isAbsolute(cwd) || path.resolve(cwd) !== home) {
    return;
  }

  // Old Remodex chats inherited HOME. Keep that runtime cwd and annotate the
  // catalog so the phone doesn't present the user's home as a project.
  if (explicitResumeCwd || normalizeNonEmptyString(thread.projectId)) {
    thread.metadata = { ...thread.metadata, remodexLegacyProjectlessCwd: null };
  } else if (thread.projectId === null) {
    thread.metadata = { ...thread.metadata, remodexLegacyProjectlessCwd: cwd };
  }

  const threadId = normalizeNonEmptyString(thread.id);
  const rolloutPath = normalizeNonEmptyString(thread.path) || normalizeNonEmptyString(thread.rolloutPath);
  if (explicitResumeCwd || !threadId || !normalizeNonEmptyString(thread.projectId) || !path.isAbsolute(rolloutPath)) {
    return;
  }

  const stat = statJsonlRollout(rolloutPath);
  if (!stat?.isFile()) {
    return;
  }
  const cached = cwdCache.get(threadId);
  const currentCwd = cached?.rolloutPath === rolloutPath && cached.inode === stat.ino
    && cached.mtimeMs === stat.mtimeMs && cached.size === stat.size
    ? cached.cwd
    : readRecentSessionJsonlCwd(rolloutPath, threadId, home);
  cwdCache.delete(threadId);
  cwdCache.set(threadId, {
    rolloutPath, cwd: currentCwd, inode: stat.ino, mtimeMs: stat.mtimeMs, size: stat.size,
  });
  evictOldestEntries(cwdCache, 4096);
  if (currentCwd) {
    thread.cwd = currentCwd;
  }
}

function readJsonlThreadCwd(threadId) {
  const normalizedThreadId = normalizeNonEmptyString(threadId);
  if (!normalizedThreadId) {
    return "";
  }

  const sessionsRoot = resolveSessionsRoot();
  const cacheKey = buildJsonlThreadCacheKey(sessionsRoot, normalizedThreadId);

  try {
    const rolloutPath = findRecentRolloutFileForContextRead(sessionsRoot, { threadId: normalizedThreadId });
    if (!rolloutPath) {
      return "";
    }

    const cached = readCachedJsonlThreadCwd(cacheKey, rolloutPath);
    if (cached) {
      return cached.cwd;
    }

    return readAndCacheJsonlThreadCwd(cacheKey, rolloutPath);
  } catch {
    return "";
  }
}

function readCachedJsonlThreadCwd(cacheKey, rolloutPath) {
  const cached = jsonlThreadCwdCacheByThread.get(cacheKey);
  if (!cached || cached.rolloutPath !== rolloutPath) {
    return null;
  }

  const stat = statJsonlRollout(rolloutPath);
  if (!stat) {
    jsonlThreadCwdCacheByThread.delete(cacheKey);
    return null;
  }

  if (stat.mtimeMs !== cached.mtimeMs || stat.size !== cached.size) {
    return null;
  }

  const ttl = cached.cwd ? RELAY_JSONL_THREAD_CWD_CACHE_TTL_MS : RELAY_JSONL_THREAD_EMPTY_CWD_CACHE_TTL_MS;
  if (Date.now() - cached.checkedAt > ttl) {
    return null;
  }

  return { cwd: cached.cwd };
}

function readAndCacheJsonlThreadCwd(cacheKey, rolloutPath, stat = null) {
  const rolloutStat = stat || statJsonlRollout(rolloutPath);
  if (!rolloutStat) {
    jsonlThreadCwdCacheByThread.delete(cacheKey);
    return "";
  }

  let cwd = "";
  try {
    const metadata = readSessionJsonlMetadataFromFile(rolloutPath);
    const parsedCwd = normalizeNonEmptyString(metadata?.cwd);
    cwd = parsedCwd && path.isAbsolute(parsedCwd) ? parsedCwd : "";
  } catch {
    cwd = "";
  }

  rememberJsonlThreadCwdCache(cacheKey, {
    rolloutPath,
    cwd,
    mtimeMs: rolloutStat.mtimeMs,
    size: rolloutStat.size,
    checkedAt: Date.now(),
  });
  return cwd;
}

function rememberJsonlThreadCwdCache(cacheKey, entry) {
  jsonlThreadCwdCacheByThread.set(cacheKey, entry);
  while (jsonlThreadCwdCacheByThread.size > JSONL_ROLLOUT_PATH_CACHE_MAX_SIZE) {
    const oldestKey = jsonlThreadCwdCacheByThread.keys().next().value;
    if (oldestKey == null) {
      break;
    }
    jsonlThreadCwdCacheByThread.delete(oldestKey);
  }
}

function augmentRelayHistoryTurnsWithJsonlArtifacts(turns, threadId = "", {
  includeHistoryItems = false,
} = {}) {
  const normalizedThreadId = normalizeNonEmptyString(threadId);
  if (!normalizedThreadId || !Array.isArray(turns) || turns.length === 0) {
    return { turns, didAugment: false };
  }

  const requestedTurnIds = new Set(turns.map((turn) => (
    normalizeNonEmptyString(turn?.id)
      || normalizeNonEmptyString(turn?.turnId)
      || normalizeNonEmptyString(turn?.turn_id)
  )).filter(Boolean));
  const jsonlArtifactsByTurnId = readJsonlArtifactItemsByTurnId(
    normalizedThreadId,
    requestedTurnIds
  );
  if (jsonlArtifactsByTurnId.size === 0) {
    return { turns, didAugment: false };
  }

  let didAugment = false;
  const augmentedTurns = turns.map((turn) => {
    const turnId = normalizeNonEmptyString(turn?.id)
      || normalizeNonEmptyString(turn?.turnId)
      || normalizeNonEmptyString(turn?.turn_id);
    const artifacts = turnId ? jsonlArtifactsByTurnId.get(turnId) : null;
    if (!artifacts || !turn || typeof turn !== "object") {
      return turn;
    }

    const items = Array.isArray(turn.items) ? turn.items : [];
    const merged = mergeRelayHistoryItemsWithJsonlItems(
      items,
      artifacts.timelineItems,
      normalizedThreadId,
      {
        includeJsonlItem: includeHistoryItems
          ? () => true
          : isJsonlHistoryArtifactItem,
      }
    );
    const nextItems = merged.items;

    if (nextItems === items) {
      return turn;
    }

    didAugment = true;
    return {
      ...turn,
      items: nextItems,
    };
  });

  return { turns: didAugment ? augmentedTurns : turns, didAugment };
}

function readJsonlArtifactItemsByTurnId(threadId, requestedTurnIds = new Set()) {
  const emptyArtifactsByTurnId = new Map();
  const normalizedThreadId = normalizeNonEmptyString(threadId);
  if (!normalizedThreadId) {
    return emptyArtifactsByTurnId;
  }

  const sessionsRoot = resolveSessionsRoot();
  const cacheKey = buildJsonlArtifactItemsCacheKey(sessionsRoot, normalizedThreadId);
  const cachedArtifacts = readCachedJsonlArtifactItems(
    cacheKey,
    normalizedThreadId,
    requestedTurnIds
  );
  if (cachedArtifacts) {
    return cachedArtifacts;
  }

  try {
    const rolloutPath = findRecentRolloutFileForContextRead(sessionsRoot, { threadId: normalizedThreadId });
    if (!rolloutPath) {
      jsonlArtifactItemsCacheByThread.delete(cacheKey);
      return emptyArtifactsByTurnId;
    }

    return readAndCacheJsonlArtifactItems(
      cacheKey,
      rolloutPath,
      normalizedThreadId,
      null,
      requestedTurnIds
    );
  } catch (error) {
    jsonlArtifactItemsCacheByThread.delete(cacheKey);
    console.warn(`[remodex] history jsonl artifact augmentation failed for ${normalizedThreadId}: ${error.message}`);
  }

  return emptyArtifactsByTurnId;
}

function buildJsonlArtifactItemsCacheKey(sessionsRoot, threadId) {
  return buildJsonlThreadCacheKey(sessionsRoot, threadId);
}

function buildJsonlThreadCacheKey(sessionsRoot, threadId) {
  return `${sessionsRoot}\0${threadId}`;
}

function readCachedJsonlArtifactItems(cacheKey, threadId, requestedTurnIds = new Set()) {
  const cached = jsonlArtifactItemsCacheByThread.get(cacheKey);
  if (!cached) {
    return null;
  }

  const stat = statJsonlRollout(cached.rolloutPath);
  if (!stat) {
    jsonlArtifactItemsCacheByThread.delete(cacheKey);
    return null;
  }

  if (stat.mtimeMs !== cached.mtimeMs || stat.size !== cached.size) {
    try {
      return readAndCacheJsonlArtifactItems(
        cacheKey,
        cached.rolloutPath,
        threadId,
        stat,
        requestedTurnIds
      );
    } catch (error) {
      jsonlArtifactItemsCacheByThread.delete(cacheKey);
      console.warn(`[remodex] history jsonl artifact cache refresh failed for ${threadId}: ${error.message}`);
      return null;
    }
  }

  const now = Date.now();
  const coversRequestedTurns = cached.coversEntireRollout
    || [...requestedTurnIds].every((turnId) => cached.coveredTurnIds?.has(turnId));
  if (!coversRequestedTurns) {
    return null;
  }
  if (now - cached.checkedAt <= RELAY_JSONL_ARTIFACT_CACHE_TTL_MS) {
    return cached.artifactsByTurnId;
  }

  cached.checkedAt = now;
  return null;
}

function readAndCacheJsonlArtifactItems(
  cacheKey,
  rolloutPath,
  threadId,
  stat = null,
  requestedTurnIds = new Set()
) {
  const rolloutStat = stat || fs.statSync(rolloutPath);
  const artifactsByTurnId = new Map();
  let coveredTurnIds = new Set();
  let coversEntireRollout = false;
  try {
    const recent = readRecentSessionJsonlTurns(rolloutPath, {
      threadId,
      limit: RELAY_TURNS_LIST_SAFE_RETRY_LIMIT,
    });
    let turns = recent?.turns || [];
    coversEntireRollout = recent ? !recent.hasOlderTurns : false;
    coveredTurnIds = new Set(turns.map((turn) => normalizeNonEmptyString(turn?.id)).filter(Boolean));
    const missesRequestedTurn = [...requestedTurnIds].some((turnId) => !coveredTurnIds.has(turnId));

    // Preserve the old exact artifact behavior for files V8 can safely decode,
    // but only pay that cost when an older cursor page actually asks for a turn
    // outside the fast tail. Multi-gigabyte files never enter this path.
    if (!coversEntireRollout
        && missesRequestedTurn
        && rolloutStat.size <= RELAY_JSONL_FULL_ARTIFACT_FALLBACK_MAX_BYTES) {
      turns = parseSessionJsonlTurns(fs.readFileSync(rolloutPath, "utf8"), { threadId });
      coversEntireRollout = true;
      coveredTurnIds = new Set(turns.map((turn) => normalizeNonEmptyString(turn?.id)).filter(Boolean));
    }
    for (const turn of turns) {
      const turnId = normalizeNonEmptyString(turn?.id);
      const turnItems = Array.isArray(turn?.items) ? turn.items : [];
      if (!turnId || turnItems.length === 0) {
        continue;
      }

      const timelineItems = buildOrderedJsonlTimelineItems(turnItems, turnId);
      if (timelineItems.length > 0) {
        artifactsByTurnId.set(turnId, { timelineItems });
      }
    }
  } catch (error) {
    jsonlArtifactItemsCacheByThread.delete(cacheKey);
    throw error;
  }

  rememberJsonlArtifactItemsCache(cacheKey, {
    rolloutPath,
    mtimeMs: rolloutStat.mtimeMs,
    size: rolloutStat.size,
    checkedAt: Date.now(),
    artifactsByTurnId,
    coveredTurnIds,
    coversEntireRollout,
  });
  return artifactsByTurnId;
}

function statJsonlRollout(rolloutPath) {
  try {
    return fs.statSync(rolloutPath);
  } catch {
    return null;
  }
}

function rememberJsonlArtifactItemsCache(cacheKey, entry) {
  jsonlArtifactItemsCacheByThread.set(cacheKey, entry);
  while (jsonlArtifactItemsCacheByThread.size > RELAY_JSONL_ARTIFACT_CACHE_MAX_ENTRIES) {
    const oldestKey = jsonlArtifactItemsCacheByThread.keys().next().value;
    if (oldestKey == null) {
      break;
    }
    jsonlArtifactItemsCacheByThread.delete(oldestKey);
  }
}

// Keeps JSONL-only rows in rollout order while treating app-server rows as the
// authoritative spine. Matching anchors let us place missing rows without ever
// moving server-only findings, messages, or richer tool records to the tail.
function mergeRelayHistoryItemsWithJsonlItems(existingItems, jsonlItems, threadId = "", {
  includeJsonlItem = () => true,
} = {}) {
  if (!Array.isArray(existingItems) || !Array.isArray(jsonlItems) || jsonlItems.length === 0) {
    return { items: existingItems, didMerge: false };
  }

  const sanitizedJsonlItems = jsonlItems
    .map((item) => sanitizeJsonlHistoryItemForRelayMerge(item, threadId))
    .filter(Boolean);
  if (sanitizedJsonlItems.length === 0) {
    return { items: existingItems, didMerge: false };
  }

  if (existingItems.length === 0) {
    const insertedItems = sanitizedJsonlItems.filter(includeJsonlItem);
    return insertedItems.length > 0
      ? { items: insertedItems, didMerge: true }
      : { items: existingItems, didMerge: false };
  }

  const usedExistingIndices = new Set();
  const resolvedExistingItems = existingItems.slice();
  const insertionsBefore = new Map();
  const insertionsAfter = new Map();
  let pendingItems = [];
  let previousMatchedIndex = null;
  let matchedAnchorCount = 0;
  let didReplaceMatchedItem = false;

  // The rollout's turn+text alias is the only identity shared across the
  // live-owner (item_N) and rollout (msg_...) views of one assistant reply.
  // Carrying it onto the matched server row lets the phone join this item
  // with its other-source representations instead of duplicating it.
  const adoptJsonlSourceAlias = (index, jsonlItem) => {
    const sourceKey = normalizeNonEmptyString(jsonlItem?.remodexSourceItemKey);
    const existing = resolvedExistingItems[index];
    if (!sourceKey || !existing || typeof existing !== "object"
      || normalizeNonEmptyString(existing.remodexSourceItemKey)) {
      return;
    }
    resolvedExistingItems[index] = { ...existing, remodexSourceItemKey: sourceKey };
    didReplaceMatchedItem = true;
  };

  const placePendingItems = () => {
    if (pendingItems.length === 0) {
      return;
    }
    if (previousMatchedIndex == null) {
      insertionsBefore.set(0, pendingItems);
    } else {
      const existing = insertionsAfter.get(previousMatchedIndex) || [];
      insertionsAfter.set(previousMatchedIndex, existing.concat(pendingItems));
    }
    pendingItems = [];
  };

  for (const jsonlItem of sanitizedJsonlItems) {
    const unusedMatch = (candidate, index) => !usedExistingIndices.has(index);
    const eligibleMatch = (candidate, index) => (
      (previousMatchedIndex == null || index > previousMatchedIndex)
      && unusedMatch(candidate, index)
    );
    let existingIndex = findRelayHistoryExactMatchIndex(existingItems, jsonlItem, eligibleMatch);
    if (existingIndex === -1) {
      // Exact identity remains authoritative even when server and rollout order
      // disagree. Consume that occurrence before considering a later semantic
      // lookalike, otherwise repeated rows can bind to the wrong server item.
      const representedExactIndex = findRelayHistoryExactMatchIndex(
        existingItems,
        jsonlItem,
        unusedMatch
      );
      if (representedExactIndex !== -1) {
        usedExistingIndices.add(representedExactIndex);
        if (isProgressPlanItem(jsonlItem)) {
          resolvedExistingItems[representedExactIndex] = resolvedProgressPlanHistoryItem(
            existingItems[representedExactIndex],
            jsonlItem
          );
          didReplaceMatchedItem = true;
        }
        adoptJsonlSourceAlias(representedExactIndex, jsonlItem);
        continue;
      }
      existingIndex = findRelayHistorySemanticMatchIndex(existingItems, jsonlItem, eligibleMatch);
    }
    if (existingIndex === -1) {
      // The row can already exist before the monotonic placement frontier when
      // server and rollout order disagree. Consume each represented occurrence
      // once; an extra identical JSONL occurrence must remain visible instead
      // of repeatedly matching the same server row and disappearing.
      const representedIndex = findRelayHistorySemanticMatchIndex(
        existingItems,
        jsonlItem,
        unusedMatch
      );
      if (representedIndex !== -1) {
        usedExistingIndices.add(representedIndex);
        if (isProgressPlanItem(jsonlItem)) {
          resolvedExistingItems[representedIndex] = resolvedProgressPlanHistoryItem(
            existingItems[representedIndex],
            jsonlItem
          );
          didReplaceMatchedItem = true;
        }
        adoptJsonlSourceAlias(representedIndex, jsonlItem);
        continue;
      }
      if (includeJsonlItem(jsonlItem)) {
        pendingItems.push(jsonlItem);
      }
      continue;
    }

    placePendingItems();
    usedExistingIndices.add(existingIndex);
    if (isProgressPlanItem(jsonlItem)) {
      resolvedExistingItems[existingIndex] = resolvedProgressPlanHistoryItem(
        existingItems[existingIndex],
        jsonlItem
      );
      didReplaceMatchedItem = true;
    }
    adoptJsonlSourceAlias(existingIndex, jsonlItem);
    previousMatchedIndex = existingIndex;
    matchedAnchorCount += 1;
  }

  if (matchedAnchorCount === 0) {
    const unanchoredArtifacts = sanitizedJsonlItems.filter((item) => (
      includeJsonlItem(item) && isJsonlHistoryArtifactItem(item)
    ));
    if (unanchoredArtifacts.length === 0) {
      return { items: existingItems, didMerge: false };
    }
    const firstAssistantIndex = existingItems.findIndex(isRelayAssistantHistoryItem);
    const insertionIndex = firstAssistantIndex === -1 ? existingItems.length : firstAssistantIndex;
    return {
      items: existingItems.slice(0, insertionIndex)
        .concat(unanchoredArtifacts, existingItems.slice(insertionIndex)),
      didMerge: true,
    };
  }
  if (pendingItems.length > 0 && previousMatchedIndex != null) {
    const existing = insertionsAfter.get(previousMatchedIndex) || [];
    insertionsAfter.set(previousMatchedIndex, existing.concat(pendingItems));
  }

  if (insertionsBefore.size === 0 && insertionsAfter.size === 0 && !didReplaceMatchedItem) {
    return { items: existingItems, didMerge: false };
  }

  const mergedItems = [];
  for (const [index, item] of resolvedExistingItems.entries()) {
    mergedItems.push(...(insertionsBefore.get(index) || []));
    mergedItems.push(item);
    mergedItems.push(...(insertionsAfter.get(index) || []));
  }
  return { items: mergedItems, didMerge: true };
}

function buildOrderedJsonlTimelineItems(turnItems, turnId) {
  if (!Array.isArray(turnItems) || turnItems.length === 0) {
    return [];
  }

  let latestProgressPlanIndex = -1;
  for (const [index, item] of turnItems.entries()) {
    if (isProgressPlanItem(item)) {
      latestProgressPlanIndex = index;
    }
  }

  let imageViewIndex = 0;
  return turnItems.flatMap((item, index) => {
    if (!shouldIncludeJsonlTimelineItem(item)) {
      return [];
    }
    if (isProgressPlanItem(item) && index !== latestProgressPlanIndex) {
      return [];
    }

    const itemType = normalizeHistoryItemToken(item?.type);
    if (isProgressPlanItem(item)) {
      return [{
        ...item,
        id: normalizeNonEmptyString(item?.id) || `remodex-jsonl-progress-plan-${turnId}`,
        remodexProgressPlan: true,
        remodexJsonlProgressPlan: true,
      }];
    }
    if (itemType === "imageview") {
      imageViewIndex += 1;
      return [{
        ...item,
        id: normalizeNonEmptyString(item?.id)
          || `remodex-jsonl-image-view-${turnId}-${imageViewIndex}`,
      }];
    }
    return [item];
  });
}

function shouldIncludeJsonlTimelineItem(item) {
  const itemType = normalizeHistoryItemToken(item?.type);
  return Boolean(itemType)
    && itemType !== "toolcalloutput"
    && itemType !== "functioncalloutput"
    && itemType !== "customtoolcalloutput";
}

function isJsonlHistoryArtifactItem(item) {
  const itemType = normalizeHistoryItemToken(item?.type);
  return itemType === "filechange"
    || itemType === "imageview"
    || isProgressPlanItem(item);
}

function isProgressPlanItem(item) {
  const itemType = normalizeHistoryItemToken(item?.type);
  return (itemType === "plan" || itemType === "todolist")
    && (item?.remodexJsonlProgressPlan === true || item?.remodexProgressPlan === true);
}

function resolvedProgressPlanHistoryItem(existingItem, jsonlItem) {
  return {
    ...existingItem,
    text: jsonlItem.text,
    explanation: jsonlItem.explanation,
    plan: jsonlItem.plan,
    remodexProgressPlan: true,
    remodexJsonlProgressPlan: true,
  };
}

function findRelayHistoryExactMatchIndex(items, incomingItem, predicate = () => true) {
  return items.findIndex((candidate, index) => (
    predicate(candidate, index) && relayHistoryItemsHaveExactIdentity(candidate, incomingItem)
  ));
}

function findRelayHistorySemanticMatchIndex(items, incomingItem, predicate = () => true) {
  return items.findIndex((candidate, index) => (
    predicate(candidate, index) && areEquivalentRelayHistoryItems(candidate, incomingItem)
  ));
}

function relayHistoryItemsHaveExactIdentity(first, second) {
  const firstIdentity = relayHistoryItemIdentity(first);
  const secondIdentity = relayHistoryItemIdentity(second);
  if (firstIdentity && secondIdentity && firstIdentity === secondIdentity) {
    return true;
  }
  const firstCallId = relayHistoryItemCallId(first);
  const secondCallId = relayHistoryItemCallId(second);
  return Boolean(firstCallId && secondCallId && firstCallId === secondCallId);
}

function isRelayAssistantHistoryItem(item) {
  const role = normalizeNonEmptyString(item?.role).toLowerCase();
  const itemType = normalizeHistoryItemToken(item?.type);
  return role === "assistant"
    || itemType === "assistantmessage"
    || itemType === "agentmessage"
    || (itemType === "message" && role !== "user");
}

function sanitizeJsonlHistoryItemForRelayMerge(item, threadId) {
  const sanitizedTurn = sanitizeRelayHistoryTurn({ items: [item] }, threadId);
  return sanitizedTurn?.items?.[0] || item;
}

function areEquivalentRelayHistoryItems(first, second) {
  const firstIdentity = relayHistoryItemIdentity(first);
  const secondIdentity = relayHistoryItemIdentity(second);
  if (firstIdentity && secondIdentity && firstIdentity === secondIdentity) {
    return true;
  }

  const firstCallId = relayHistoryItemCallId(first);
  const secondCallId = relayHistoryItemCallId(second);
  if (firstCallId && secondCallId && firstCallId === secondCallId) {
    return true;
  }

  if (isProgressPlanItem(first) && isProgressPlanItem(second)) {
    return true;
  }

  // JSONL line ids are source-local fallbacks, not provider identities. They
  // may reconcile semantically with a real app-server id; occurrence tracking
  // in the merge keeps intentional repeated rows distinct. Assistant messages
  // are exempt from the two-stable-ids refusal: the live-owner state keys them
  // by app-server event id (item_N) while the rollout records the provider id
  // (msg_...), so the same reply legitimately carries two stable identities.
  if (relayHistoryIdentityIsStable(firstIdentity)
    && relayHistoryIdentityIsStable(secondIdentity)
    && !(isRelayAssistantHistoryItem(first) && isRelayAssistantHistoryItem(second))) {
    return false;
  }
  if (relayHistoryIdentityIsStable(firstCallId)
    && relayHistoryIdentityIsStable(secondCallId)) {
    return false;
  }

  const firstType = normalizeHistoryItemToken(first?.type);
  const secondType = normalizeHistoryItemToken(second?.type);
  if (firstType === "imageview" && secondType === "imageview") {
    const firstPath = normalizeImageViewPathKey(first);
    const secondPath = normalizeImageViewPathKey(second);
    if (firstPath && firstPath === secondPath) {
      return true;
    }
  }
  if (firstType === "filechange" && secondType === "filechange") {
    const firstPaths = fileChangePathSet(first);
    const secondPaths = fileChangePathSet(second);
    if (firstPaths.size > 0
      && firstPaths.size === secondPaths.size
      && Array.from(firstPaths).every((pathKey) => secondPaths.has(pathKey))) {
      return true;
    }
  }

  const firstText = relayHistoryItemText(first);
  const secondText = relayHistoryItemText(second);
  if (!firstText || !secondText || firstText !== secondText) {
    return false;
  }

  return relayHistoryItemKindsCompatible(first, second);
}

function relayHistoryItemKindsCompatible(first, second) {
  const firstType = normalizeHistoryItemToken(first?.type);
  const secondType = normalizeHistoryItemToken(second?.type);
  if (firstType && secondType && firstType === secondType) {
    return true;
  }

  const firstRole = normalizeNonEmptyString(first?.role).toLowerCase();
  const secondRole = normalizeNonEmptyString(second?.role).toLowerCase();
  if (firstRole && secondRole && firstRole === secondRole) {
    return true;
  }

  return isRelayMessageLikeHistoryType(firstType) && isRelayMessageLikeHistoryType(secondType);
}

function isRelayMessageLikeHistoryType(itemType) {
  return itemType === "message"
    || itemType === "assistantmessage"
    || itemType === "agentmessage"
    || itemType === "usermessage";
}

function relayHistoryItemIdentity(item) {
  return normalizeNonEmptyString(item?.id)
    || normalizeNonEmptyString(item?.itemId)
    || normalizeNonEmptyString(item?.item_id);
}

function relayHistoryIdentityIsStable(identity) {
  const normalizedIdentity = normalizeNonEmptyString(identity);
  if (!normalizedIdentity) {
    return false;
  }
  return !/^(?:user-message-line|response-item-line|apply-patch-line)-\d+$/.test(normalizedIdentity);
}

function relayHistoryItemCallId(item) {
  return normalizeNonEmptyString(item?.call_id)
    || normalizeNonEmptyString(item?.callId);
}

function relayHistoryItemText(item) {
  if (!item || typeof item !== "object" || Array.isArray(item)) {
    return "";
  }

  for (const key of ["text", "message", "summary", "output", "outputText", "output_text", "command"]) {
    const value = normalizeNonEmptyString(item[key]);
    if (value) {
      return value;
    }
  }

  if (Array.isArray(item.content)) {
    return item.content
      .map(relayHistoryItemText)
      .filter(Boolean)
      .join("\n");
  }

  return "";
}

function normalizeImageViewPathKey(item) {
  return normalizeNonEmptyString(item?.path)
    || normalizeNonEmptyString(item?.saved_path)
    || normalizeNonEmptyString(item?.savedPath)
    || normalizeNonEmptyString(item?.file_path)
    || normalizeNonEmptyString(item?.filePath);
}

function fileChangePathSet(item) {
  const paths = new Set();
  const changes = Array.isArray(item?.changes) ? item.changes : [];
  for (const change of changes) {
    const pathKey = normalizeFileChangePathKey(change?.path || change?.file || change?.filePath || change?.file_path);
    if (pathKey) {
      paths.add(pathKey);
    }
  }
  return paths;
}

function normalizeFileChangePathKey(value) {
  return normalizeNonEmptyString(value).replace(/\\/g, "/").replace(/^\/+/, "").toLowerCase();
}

function inferThreadIdFromTurns(turns) {
  if (!Array.isArray(turns)) {
    return "";
  }
  for (const turn of turns) {
    const threadId = normalizeNonEmptyString(turn?.threadId)
      || normalizeNonEmptyString(turn?.thread_id)
      || normalizeNonEmptyString(turn?.thread?.id)
      || normalizeNonEmptyString(turn?.thread?.threadId)
      || normalizeNonEmptyString(turn?.thread?.thread_id);
    if (threadId) {
      return threadId;
    }
  }
  return "";
}

function sanitizeRelayHistoryTurns(turns, threadId = "") {
  let didSanitize = false;
  const sanitizedTurns = turns.map((turn) => {
    const sanitizedTurn = sanitizeRelayHistoryTurn(turn, threadId);
    if (sanitizedTurn !== turn) {
      didSanitize = true;
    }
    return sanitizedTurn;
  });

  return { turns: sanitizedTurns, didSanitize };
}

function sanitizeRelayHistoryTurn(turn, threadId = "") {
  if (!turn || typeof turn !== "object" || !Array.isArray(turn.items)) {
    return turn;
  }

  let turnDidChange = false;
  const turnThreadId = normalizeNonEmptyString(threadId)
    || normalizeNonEmptyString(turn.threadId)
    || normalizeNonEmptyString(turn.thread_id);
  const sanitizedItems = turn.items.map((item) => {
    if (!item || typeof item !== "object") {
      return item;
    }

    let itemDidChange = false;
    let sanitizedItem = sanitizeUserRoleItem(item);
    if (!sanitizedItem) {
      turnDidChange = true;
      return null;
    }
    if (sanitizedItem !== item) {
      itemDidChange = true;
    }

    sanitizedItem = convertApplyPatchHistoryItem(sanitizedItem) || sanitizedItem;
    if (sanitizedItem !== item) {
      itemDidChange = true;
    }

    sanitizedItem = annotateImageGenerationHistoryItem(sanitizedItem, turnThreadId);
    if (sanitizedItem !== item) {
      itemDidChange = true;
    }

    if (Array.isArray(sanitizedItem.content)) {
      const sanitizedContent = sanitizedItem.content.map((contentItem) => {
        const sanitizedEntry = sanitizeInlineHistoryImageContentItem(contentItem);
        if (sanitizedEntry !== contentItem) {
          itemDidChange = true;
        }
        return sanitizedEntry;
      });

      if (itemDidChange) {
        sanitizedItem = {
          ...sanitizedItem,
          content: sanitizedContent,
        };
      }
    }

    const sanitizedCompactionItem = sanitizeCompactionHistoryItem(sanitizedItem);
    if (sanitizedCompactionItem !== sanitizedItem) {
      sanitizedItem = sanitizedCompactionItem;
      itemDidChange = true;
    }

    if (itemDidChange) {
      turnDidChange = true;
    }

    return itemDidChange ? sanitizedItem : item;
  }).filter(Boolean);

  return turnDidChange
    ? {
      ...turn,
      items: sanitizedItems,
    }
    : turn;
}

// Compatibility predicate for callers that only need a drop/no-drop decision.
// The full sanitizer below also rewrites mixed items without losing attachments.
const LIVE_ITEM_LIFECYCLE_METHODS = new Set([
  "item/started",
  "item/updated",
  "item/completed",
]);

function isContextualUserItemNotification(parsed) {
  const method = typeof parsed?.method === "string" ? parsed.method : "";
  if (!LIVE_ITEM_LIFECYCLE_METHODS.has(method)) {
    return false;
  }
  const item = parsed?.params?.item;
  if (!isUserRoleItem(item)) {
    return false;
  }
  return isContextualUserText(readUserItemText(item));
}

// Sanitizes both raw app-server item events and fallback user_message events
// before they can become mobile bubbles. Structured attachments stay intact.
function sanitizeLiveUserNotification(parsed) {
  if (!parsed || typeof parsed !== "object") {
    return parsed;
  }
  const method = typeof parsed.method === "string" ? parsed.method : "";
  if (LIVE_ITEM_LIFECYCLE_METHODS.has(method)) {
    const item = parsed?.params?.item;
    if (!isUserRoleItem(item)) {
      return parsed;
    }
    let sanitizedItem = sanitizeUserRoleItem(item);
    if (!sanitizedItem) {
      return null;
    }
    if (Array.isArray(sanitizedItem.content)) {
      const content = sanitizedItem.content.map(sanitizeInlineHistoryImageContentItem);
      if (content.some((part, index) => part !== sanitizedItem.content[index])) {
        sanitizedItem = { ...sanitizedItem, content };
      }
    }
    return sanitizedItem === item ? parsed : {
      ...parsed,
      params: { ...parsed.params, item: sanitizedItem },
    };
  }

  if (method !== "codex/event/user_message") {
    return parsed;
  }
  const key = typeof parsed?.params?.message === "string"
    ? "message"
    : (typeof parsed?.params?.text === "string" ? "text" : "");
  if (!key) {
    return parsed;
  }
  const visible = visibleUserPromptText(parsed.params[key]);
  if (!visible) {
    return null;
  }
  return visible === parsed.params[key] ? parsed : {
    ...parsed,
    params: { ...parsed.params, [key]: visible },
  };
}

function convertApplyPatchHistoryItem(item) {
  const itemType = normalizeHistoryItemToken(item?.type);
  const toolName = normalizeNonEmptyString(item?.name);
  if (toolName !== "apply_patch" || itemType !== "customtoolcall") {
    return null;
  }

  const fileChangeItem = buildApplyPatchFileChangeItem({
    callId: normalizeNonEmptyString(item.call_id) || normalizeNonEmptyString(item.callId) || normalizeNonEmptyString(item.id),
    patch: normalizeNonEmptyString(item.input),
    status: normalizeNonEmptyString(item.status) || "completed",
    idFallback: normalizeNonEmptyString(item.id) || "history-apply-patch-file-change",
  });
  return fileChangeItem ? { ...item, ...fileChangeItem } : null;
}

function normalizeHistoryItemToken(value) {
  return normalizeNonEmptyString(value).toLowerCase().replace(/[\s_-]+/g, "");
}

// Annotates live image-generation notifications so the phone can render a local-file
// preview and does not receive the bulky inline base64 result over the relay.
function sanitizeLiveGeneratedImageMessageForRelay(rawMessage) {
  const parsed = parseBridgeJSON(rawMessage);
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return rawMessage;
  }

  const params = parsed.params;
  if (!params || typeof params !== "object" || Array.isArray(params)) {
    return rawMessage;
  }

  const sanitizedParams = sanitizeLiveGeneratedImageParams(params);
  if (sanitizedParams === params) {
    return rawMessage;
  }

  return JSON.stringify({
    ...parsed,
    params: sanitizedParams,
  });
}

function sanitizeLiveGeneratedImageParams(params) {
  const threadId = liveGeneratedImageThreadId(params);
  let nextParams = params;
  let didChange = false;

  const item = params.item;
  if (item && typeof item === "object" && !Array.isArray(item)) {
    const sanitizedItem = annotateImageGenerationPayload(item, threadId);
    if (sanitizedItem !== item) {
      nextParams = { ...nextParams, item: sanitizedItem };
      didChange = true;
    }
  }

  const event = params.event;
  if (event && typeof event === "object" && !Array.isArray(event)) {
    const sanitizedEvent = sanitizeNestedGeneratedImagePayloads(event, threadId);
    if (sanitizedEvent !== event) {
      nextParams = { ...nextParams, event: sanitizedEvent };
      didChange = true;
    }
  }

  const sanitizedDirectParams = annotateImageGenerationPayload(nextParams, threadId);
  if (sanitizedDirectParams !== nextParams) {
    nextParams = sanitizedDirectParams;
    didChange = true;
  }

  return didChange ? nextParams : params;
}

function sanitizeNestedGeneratedImagePayloads(value, threadId) {
  let nextValue = annotateImageGenerationPayload(value, threadId);
  let didChange = nextValue !== value;

  for (const key of ["item", "payload", "data"]) {
    const nested = nextValue?.[key];
    if (!nested || typeof nested !== "object" || Array.isArray(nested)) {
      continue;
    }
    const sanitizedNested = sanitizeNestedGeneratedImagePayloads(nested, threadId);
    if (sanitizedNested !== nested) {
      if (!didChange) {
        nextValue = { ...nextValue };
        didChange = true;
      }
      nextValue[key] = sanitizedNested;
    }
  }

  return didChange ? nextValue : value;
}

// Drops huge replacement-history blobs from compaction items because the phone only needs
// the compacted marker itself, not the entire pre-compaction transcript snapshot.
function sanitizeCompactionHistoryItem(item) {
  if (!item || typeof item !== "object" || Array.isArray(item)) {
    return item;
  }

  let sanitizedItem = omitCompactionReplacementHistory(item);
  const payload = sanitizedItem.payload;
  if (payload && typeof payload === "object" && !Array.isArray(payload)) {
    const sanitizedPayload = omitCompactionReplacementHistory(payload);
    if (sanitizedPayload !== payload) {
      sanitizedItem = {
        ...sanitizedItem,
        payload: sanitizedPayload,
      };
    }
  }

  return sanitizedItem;
}

function omitCompactionReplacementHistory(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return value;
  }

  let nextValue = value;
  let didChange = false;
  for (const key of ["replacement_history", "replacementHistory"]) {
    if (Object.prototype.hasOwnProperty.call(nextValue, key)) {
      if (!didChange) {
        nextValue = { ...nextValue };
        didChange = true;
      }
      delete nextValue[key];
    }
  }

  return didChange ? nextValue : value;
}

function annotateImageGenerationHistoryItem(item, threadId) {
  if (!item || typeof item !== "object") {
    return item;
  }

  const normalizedType = normalizeRelayHistoryContentType(item.type);
  if (!isGeneratedImageRelayType(normalizedType)) {
    return item;
  }

  return annotateImageGenerationPayload(item, threadId);
}

function annotateImageGenerationPayload(item, threadId) {
  if (!item || typeof item !== "object" || Array.isArray(item)) {
    return item;
  }

  const normalizedType = normalizeRelayHistoryContentType(item.type);
  if (!isGeneratedImageRelayType(normalizedType)) {
    return item;
  }

  let nextItem = item;
  let didChange = false;
  const existingPath = normalizeNonEmptyString(item.saved_path)
    || normalizeNonEmptyString(item.savedPath)
    || normalizeNonEmptyString(item.path)
    || normalizeNonEmptyString(item.file_path);
  const generatedPath = existingPath || generatedImagePathForHistoryItem(item, threadId);
  if (generatedPath && !existingPath) {
    nextItem = {
      ...nextItem,
      saved_path: generatedPath,
    };
    didChange = true;
  }

  if (typeof nextItem.result === "string" && nextItem.result.length > 0) {
    const {
      result: _result,
      ...withoutInlineResult
    } = nextItem;
    nextItem = {
      ...withoutInlineResult,
      result_elided_for_relay: true,
    };
    didChange = true;
  }

  return didChange ? nextItem : item;
}

function generatedImagePathForHistoryItem(item, threadId) {
  const resolvedThreadId = normalizeNonEmptyString(threadId);
  const normalizedType = normalizeRelayHistoryContentType(item.type);
  const callId = normalizedType === "imagegenerationend"
    ? normalizeNonEmptyString(item.call_id)
      || normalizeNonEmptyString(item.callId)
      || normalizeNonEmptyString(item.itemId)
      || normalizeNonEmptyString(item.item_id)
      || normalizeNonEmptyString(item.id)
    : normalizeNonEmptyString(item.id)
      || normalizeNonEmptyString(item.call_id)
      || normalizeNonEmptyString(item.callId)
      || normalizeNonEmptyString(item.itemId)
      || normalizeNonEmptyString(item.item_id);
  if (!resolvedThreadId || !callId) {
    return "";
  }

  return path.join(resolveCodexGeneratedImagesRoot(), resolvedThreadId, `${callId}.png`);
}

function isGeneratedImageRelayType(normalizedType) {
  return normalizedType === "imagegeneration"
    || normalizedType === "imagegenerationcall"
    || normalizedType === "imagegenerationend"
    || normalizedType === "imageview";
}

function liveGeneratedImageThreadId(params) {
  const event = params?.event && typeof params.event === "object" && !Array.isArray(params.event)
    ? params.event
    : null;
  const item = params?.item && typeof params.item === "object" && !Array.isArray(params.item)
    ? params.item
    : null;

  return normalizeNonEmptyString(params?.threadId)
    || normalizeNonEmptyString(params?.thread_id)
    || normalizeNonEmptyString(params?.conversationId)
    || normalizeNonEmptyString(params?.conversation_id)
    || normalizeNonEmptyString(event?.threadId)
    || normalizeNonEmptyString(event?.thread_id)
    || normalizeNonEmptyString(event?.conversationId)
    || normalizeNonEmptyString(event?.conversation_id)
    || normalizeNonEmptyString(item?.threadId)
    || normalizeNonEmptyString(item?.thread_id)
    || "";
}

function normalizeRelayHistoryContentType(value) {
  return typeof value === "string"
    ? value.toLowerCase().replace(/[\s_-]+/g, "")
    : "";
}

function parseBridgeJSON(value) {
  try {
    return JSON.parse(value);
  } catch {
    return null;
  }
}

function trimThreadPayloadForRelay(parsed, explicitThread = undefined, options = {}) {
  const thread = explicitThread ?? parsed?.result?.thread;
  if (!parsed || !thread || typeof thread !== "object" || !Array.isArray(thread.turns)) {
    return null;
  }

  // Callers that pre-trimmed the turn window pass the dropped count and the original
  // first turn here so compaction markers keep reporting whole-thread numbers.
  const preOmittedTurnCount = Math.max(0, options.preOmittedTurnCount ?? 0);
  const compactionIdSource = options.compactionIdSource ?? null;

  let workingThread = thread;
  let encoded = encodeRelayThreadPayload(parsed, workingThread);
  if (encoded == null) {
    return null;
  }

  if (Buffer.byteLength(encoded, "utf8") <= RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
    if (preOmittedTurnCount <= 0) {
      return explicitThread === undefined ? null : encoded;
    }
    const compactedThread = buildRelayHistoryCompactedThread(
      thread,
      buildRelayCompactedHistoryTurns(thread.turns, thread.turns, preOmittedTurnCount, compactionIdSource),
      preOmittedTurnCount,
      thread.turns.length
    );
    return encodeRelayThreadPayload(parsed, compactedThread) ?? encoded;
  }

  const turns = thread.turns;
  let trimmedTurns = turns.length > RELAY_HISTORY_RECENT_TURN_TARGET
    ? turns.slice(-RELAY_HISTORY_RECENT_TURN_TARGET)
    : turns.slice();
  while (trimmedTurns.length > 1) {
    if (trimmedTurns.length === turns.length) {
      trimmedTurns = trimmedTurns.slice(1);
    }
    const candidateThread = buildRelayHistoryCompactedThread(
      thread,
      buildRelayCompactedHistoryTurns(turns, trimmedTurns, preOmittedTurnCount, compactionIdSource),
      preOmittedTurnCount + Math.max(0, turns.length - trimmedTurns.length),
      trimmedTurns.length
    );
    encoded = encodeRelayThreadPayload(parsed, candidateThread);
    if (encoded != null && Buffer.byteLength(encoded, "utf8") <= RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
      return encoded;
    }
    workingThread = candidateThread;
    trimmedTurns = trimmedTurns.slice(1);
  }

  const newestTurn = trimmedTurns[0];
  if (!newestTurn || typeof newestTurn !== "object" || !Array.isArray(newestTurn.items)) {
    return encodeRelayThreadPayload(parsed, workingThread);
  }

  let trimmedItems = newestTurn.items.slice();
  while (trimmedItems.length > 1) {
    trimmedItems = trimmedItems.slice(1);
    const compactedTurnPrefix = buildRelayHistoryCompactionTurn(
      preOmittedTurnCount + Math.max(0, turns.length - 1),
      1,
      compactionIdSource ?? thread
    );
    const candidateThread = buildRelayHistoryCompactedThread(
      thread,
      compactedTurnPrefix ? [compactedTurnPrefix, {
        ...newestTurn,
        items: trimmedItems,
      }] : [{
        ...newestTurn,
        items: trimmedItems,
      }],
      preOmittedTurnCount + Math.max(0, turns.length - 1),
      1
    );
    encoded = encodeRelayThreadPayload(parsed, candidateThread);
    if (encoded != null && Buffer.byteLength(encoded, "utf8") <= RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
      return encoded;
    }
    workingThread = candidateThread;
  }

  const mostRecentItem = trimmedItems[0];
  if (!mostRecentItem || typeof mostRecentItem !== "object") {
    return encodeRelayThreadPayload(parsed, workingThread);
  }

  const truncatedItem = truncateHistoryItemTextForRelay(
    mostRecentItem,
    RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS
  );
  let candidateThread = buildRelayHistoryCompactedThread(
    thread,
    [
      ...buildRelayCompactedHistoryTurns(turns, [newestTurn], preOmittedTurnCount, compactionIdSource).slice(0, -1),
      {
        ...newestTurn,
        items: [truncatedItem],
      },
    ],
    preOmittedTurnCount + Math.max(0, turns.length - 1),
    1
  );
  encoded = encodeRelayThreadPayload(parsed, candidateThread);
  if (encoded != null && Buffer.byteLength(encoded, "utf8") <= RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
    return encoded;
  }

  candidateThread = buildRelayHistoryCompactedThread(
    thread,
    [
      ...buildRelayCompactedHistoryTurns(turns, [newestTurn], preOmittedTurnCount, compactionIdSource).slice(0, -1),
      {
        ...newestTurn,
        items: [compactHistoryItemForRelay(mostRecentItem, RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS)],
      },
    ],
    preOmittedTurnCount + Math.max(0, turns.length - 1),
    1
  );
  return encodeRelayThreadPayload(parsed, candidateThread);
}

function trimTurnsListPayloadForRelay(parsed, turnsKey, originalRawMessage = null) {
  const result = parsed?.result;
  const turns = result?.[turnsKey];
  if (!parsed || !result || !Array.isArray(turns)) {
    return originalRawMessage ?? JSON.stringify(parsed);
  }

  const encoded = JSON.stringify(parsed);
  if (Buffer.byteLength(encoded, "utf8") <= RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
    return originalRawMessage ?? encoded;
  }

  let fallbackCompactedPayload = null;
  for (const maxChars of [
    RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS,
    Math.floor(RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS / 4),
    1_000,
    0,
  ]) {
    const compactedTurns = turns.map((turn) => compactTurnsListTurnForRelay(turn, maxChars));
    const compactedPayload = JSON.stringify({
      ...parsed,
      result: {
        ...result,
        [turnsKey]: compactedTurns,
        remodexPageCompactedForRelay: true,
      },
    });
    fallbackCompactedPayload = compactedPayload;
    if (Buffer.byteLength(compactedPayload, "utf8") <= RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
      return compactedPayload;
    }
  }

  // A bounded JSONL first page can still describe one exceptionally large
  // turn with many small items. Keep that provisional response relay-safe while
  // preserving its handoff flags/cursor; the canonical background page will
  // replace it with the authoritative history.
  if (result.remodexJsonlFallback === true) {
    for (const maxItems of [64, 16, 4, 1]) {
      for (const maxChars of [1_000, 0]) {
        const emergencyTurns = turns.map((turn) => (
          getCompactEmergencySingleTurnForRelay()(turn, maxChars, maxItems)
        ));
        const emergencyPayload = JSON.stringify({
          ...parsed,
          result: {
            ...result,
            [turnsKey]: emergencyTurns,
            remodexPageCompactedForRelay: true,
            remodexEmergencyJsonlPageForRelay: true,
          },
        });
        if (Buffer.byteLength(emergencyPayload, "utf8") <= RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES) {
          return emergencyPayload;
        }
      }
    }
  }

  return fallbackCompactedPayload ?? (originalRawMessage ?? encoded);
}

function compactTurnsListTurnForRelay(turn, maxChars) {
  if (!turn || typeof turn !== "object" || !Array.isArray(turn.items)) {
    return turn;
  }

  return {
    ...turn,
    items: turn.items.map((item) => compactHistoryItemForRelay(item, maxChars)),
    remodexPageCompactedForRelay: true,
  };
}

function buildRelayHistoryCompactedThread(thread, turns, omittedTurnCount, keptTurnCount) {
  return {
    ...thread,
    turns,
    historyTailTruncatedForRelay: true,
    remodexHistoryCompacted: omittedTurnCount > 0,
    remodexOmittedTurnCount: omittedTurnCount,
    remodexKeptTurnCount: keptTurnCount,
  };
}

function buildRelayCompactedHistoryTurns(allTurns, keptTurns, preOmittedTurnCount = 0, idSourceOverride = null) {
  const omittedTurnCount = preOmittedTurnCount + Math.max(0, allTurns.length - keptTurns.length);
  const compactionTurn = buildRelayHistoryCompactionTurn(
    omittedTurnCount,
    keptTurns.length,
    idSourceOverride ?? allTurns[0]
  );
  return compactionTurn ? [compactionTurn, ...keptTurns] : keptTurns;
}

function buildRelayHistoryCompactionTurn(omittedTurnCount, keptTurnCount, idSource = {}) {
  if (omittedTurnCount <= 0) {
    return null;
  }

  const baseId = normalizeNonEmptyString(idSource?.id)
    || normalizeNonEmptyString(idSource?.turnId)
    || normalizeNonEmptyString(idSource?.turn_id)
    || "history";
  const text = [
    "Earlier conversation compacted for mobile loading.",
    "",
    `Older turns omitted: ${omittedTurnCount}`,
    `Recent turns kept: ${keptTurnCount}`,
    "Full history remains available on the Mac runtime.",
  ].join("\n");

  return {
    id: `remodex-history-compacted-${baseId}`,
    // A status-less turn reads as interruptible/running to the phone's
    // turn-state snapshot, flagging idle heavy threads as "thinking".
    status: "completed",
    remodexSynthetic: true,
    remodexHistoryCompacted: true,
    remodexOmittedTurnCount: omittedTurnCount,
    remodexKeptTurnCount: keptTurnCount,
    items: [
      {
        id: `remodex-history-compacted-item-${baseId}`,
        type: "assistant_message",
        role: "assistant",
        text,
        remodexSynthetic: true,
        remodexHistoryCompacted: true,
      },
    ],
  };
}

function encodeRelayThreadPayload(parsed, thread) {
  try {
    return JSON.stringify({
      ...parsed,
      result: {
        ...parsed.result,
        thread,
      },
    });
  } catch {
    return null;
  }
}

function truncateHistoryItemTextForRelay(item, maxChars) {
  if (!item || typeof item !== "object" || Array.isArray(item)) {
    return item;
  }

  let didChange = false;
  let nextItem = item;
  const textKeys = ["text", "message", "summary", "output", "outputText", "output_text"];

  for (const key of textKeys) {
    if (typeof item[key] === "string" && item[key].length > maxChars) {
      nextItem = {
        ...nextItem,
        [key]: truncateRelayTextTail(item[key], maxChars),
      };
      didChange = true;
    }
  }

  if (Array.isArray(item.content)) {
    const nextContent = item.content.map((entry) => {
      if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
        return entry;
      }

      const truncatedEntry = truncateHistoryItemTextForRelay(entry, maxChars);
      if (truncatedEntry !== entry) {
        didChange = true;
      }
      return truncatedEntry;
    });

    if (didChange) {
      nextItem = {
        ...nextItem,
        content: nextContent,
      };
    }
  }

  return didChange
    ? {
      ...nextItem,
      relayTextTailTruncated: true,
    }
    : item;
}

function compactHistoryItemForRelay(item, maxChars) {
  const compactItem = {
    id: typeof item?.id === "string" ? item.id : undefined,
    type: typeof item?.type === "string" ? item.type : "relay_truncated_item",
    role: typeof item?.role === "string" ? item.role : undefined,
    itemId: typeof item?.itemId === "string" ? item.itemId : undefined,
    turnId: typeof item?.turnId === "string" ? item.turnId : undefined,
    turn_id: typeof item?.turn_id === "string" ? item.turn_id : undefined,
    createdAt: relayScalarHistoryMetadata(item?.createdAt),
    created_at: relayScalarHistoryMetadata(item?.created_at),
    startedAt: relayScalarHistoryMetadata(item?.startedAt),
    started_at: relayScalarHistoryMetadata(item?.started_at),
    completedAt: relayScalarHistoryMetadata(item?.completedAt),
    completed_at: relayScalarHistoryMetadata(item?.completed_at),
    timestamp: relayScalarHistoryMetadata(item?.timestamp),
    time: relayScalarHistoryMetadata(item?.time),
    timeZoneIdentifier: relayScalarHistoryMetadata(item?.timeZoneIdentifier),
    timeZone: relayScalarHistoryMetadata(item?.timeZone),
    timezone: relayScalarHistoryMetadata(item?.timezone),
    time_zone: relayScalarHistoryMetadata(item?.time_zone),
    relayPayloadTruncated: true,
  };
  const tailText = maxChars > 0 ? firstRelayTextTail(item, maxChars) : "";
  if (tailText) {
    compactItem.text = tailText;
  }

  return Object.fromEntries(
    Object.entries(compactItem).filter(([, value]) => value !== undefined)
  );
}

function relayScalarHistoryMetadata(value) {
  return typeof value === "string" || typeof value === "number" ? value : undefined;
}

function firstRelayTextTail(value, maxChars) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return "";
  }

  for (const key of ["text", "message", "summary", "output", "outputText", "output_text"]) {
    if (typeof value[key] === "string" && value[key].trim()) {
      return truncateRelayTextTail(value[key], maxChars);
    }
  }

  if (Array.isArray(value.content)) {
    for (const entry of value.content) {
      const tail = firstRelayTextTail(entry, maxChars);
      if (tail) {
        return tail;
      }
    }
  }

  return "";
}

function truncateRelayTextTail(value, maxChars) {
  if (typeof value !== "string" || value.length <= maxChars) {
    return value;
  }

  const tail = value.slice(-maxChars).trimStart();
  return `…\n${tail}`;
}


  return {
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
  };
}

module.exports = {
  createHistoryRelaySanitizerModule,
};
