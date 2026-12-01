// FILE: desktop-ipc-action-follower-state.js
// Purpose: Pure state-patching, live index, and notification projection helpers for desktop-ipc-action-follower.
// Layer: CLI helper
// Exports: desktopFollowerPayloadForResponse, projectPendingDesktopActions, applyConversationStateChange, ...

const fs = require("fs");
const { projectSemanticItem } = require("./thread-activity-projector");
const { isDesktopRolloutOrigin } = require("./rollout-live-mirror");
const {
  desktopTurnsShareLogicalIdentity,
  projectDesktopConversationStateToGoal,
  projectDesktopConversationStateToThread,
} = require("./desktop-ipc-conversation-projector");
const {
  cloneJSON,
  normalizeToken,
  readString,
  requestIdKey,
  safeParseJSON,
} = require("./desktop-ipc-shared");

const DESKTOP_ORIGIN_METADATA_HEAD_BYTES = 64 * 1024;
const DESKTOP_IPC_ACTION_SOURCE = "desktop-ipc-action-follower";
const REMODEX_LIVE_OWNER_SOURCE = "desktop-ipc-live-owner";
const STALE_ACTIVE_READ_MAX_AGE_MS = 20_000;
const ACTION_METHODS = new Set([
  "item/commandExecution/requestApproval",
  "item/fileChange/requestApproval",
  "item/fileRead/requestApproval",
  "item/permissions/requestApproval",
  "item/tool/requestUserInput",
]);
const REPLY_METHOD_BY_ACTION_METHOD = new Map([
  ["item/commandExecution/requestApproval", "thread-follower-command-approval-decision"],
  ["item/fileChange/requestApproval", "thread-follower-file-approval-decision"],
  ["item/fileRead/requestApproval", "thread-follower-file-approval-decision"],
  ["item/permissions/requestApproval", "thread-follower-permissions-request-approval-response"],
  ["item/tool/requestUserInput", "thread-follower-submit-user-input"],
]);
const APPROVAL_DECISIONS = new Set(["accept", "acceptForSession", "decline", "cancel"]);

function desktopFollowerPayloadForResponse(route, responseMessage) {
  const method = REPLY_METHOD_BY_ACTION_METHOD.get(route.method);
  if (!method || responseMessage?.error) {
    return null;
  }

  if (route.method === "item/permissions/requestApproval") {
    const result = responseMessage?.result;
    if (!result?.permissions || typeof result.permissions !== "object"
      || Array.isArray(result.permissions) || !["turn", "session"].includes(result.scope)) {
      return null;
    }
    return {
      method,
      params: {
        conversationId: route.threadId,
        requestId: route.desktopRequestId ?? route.requestId,
        response: cloneJSON(result),
      },
    };
  }

  if (route.method === "item/tool/requestUserInput") {
    const answers = responseMessage?.result?.answers;
    if (!answers || typeof answers !== "object" || Array.isArray(answers)) {
      return null;
    }

    return {
      method,
      params: {
        conversationId: route.threadId,
        requestId: route.desktopRequestId ?? route.requestId,
        response: {
          answers,
        },
      },
    };
  }

  const decision = readString(responseMessage?.result?.decision);
  if (!APPROVAL_DECISIONS.has(decision)) {
    return null;
  }

  return {
    method,
    params: {
      conversationId: route.threadId,
      requestId: route.desktopRequestId ?? route.requestId,
      decision,
    },
  };
}

function projectPendingDesktopActions(threadId, conversationState) {
  const requests = Array.isArray(conversationState?.requests) ? conversationState.requests : [];
  return requests
    .filter((request) => request && request.completed !== true)
    .filter((request) => ACTION_METHODS.has(readString(request.method)))
    .map((request) => projectPendingDesktopAction(threadId, request))
    .filter(Boolean);
}

// Desktop IPC exposes full conversation snapshots/patches, not app-server assistant delta events.
// Mirror only suffix growth for assistant rows so phones can render the same live text progression.
function projectDesktopAssistantDeltaNotifications(
  threadId,
  previousState,
  nextState,
  previousTexts = snapshotAssistantMessageTexts(previousState)
) {
  const nextMessages = collectAssistantMessages(nextState);
  const notifications = [];

  for (const message of nextMessages) {
    const previousText = previousTexts.get(message.key) || "";
    if (!message.text || !message.text.startsWith(previousText) || message.text.length <= previousText.length) {
      continue;
    }

    const delta = message.text.slice(previousText.length);
    notifications.push({
      method: "item/agentMessage/delta",
      params: {
        threadId,
        turnId: message.turnId,
        itemId: message.itemId,
        delta,
      },
    });
  }

  return notifications;
}

function snapshotAssistantMessageTexts(conversationState) {
  return new Map(collectAssistantMessages(conversationState).map((message) => [message.key, message.text]));
}

function collectAssistantMessages(conversationState) {
  const turns = Array.isArray(conversationState?.turns) ? conversationState.turns : [];
  const messages = [];
  for (const turn of turns) {
    const turnId = readString(turn?.id) || readString(turn?.turnId) || readString(turn?.turn_id);
    const items = Array.isArray(turn?.items) ? turn.items : [];
    for (const item of items) {
      if (!isAssistantMessageItem(item)) {
        continue;
      }

      const itemId = readString(item?.id) || readString(item?.itemId) || readString(item?.item_id);
      const text = assistantMessageText(item);
      if (!turnId || !itemId) {
        continue;
      }

      messages.push({
        key: `${turnId}:${itemId}`,
        turnId,
        itemId,
        text,
      });
    }
  }
  return messages;
}

function isAssistantMessageItem(item) {
  const type = normalizeToken(item?.type);
  if (type === "agentmessage" || type === "assistantmessage") {
    return true;
  }
  return type === "message" && normalizeToken(item?.role) === "assistant";
}

function assistantMessageText(item) {
  const directText = readString(item?.text) || readString(item?.message);
  if (directText) {
    return directText;
  }

  const content = Array.isArray(item?.content) ? item.content : [];
  return content
    .map((entry) => entry && typeof entry === "object" ? entry : null)
    .filter(Boolean)
    .map((entry) => readString(entry.text) || readString(entry?.data?.text))
    .filter(Boolean)
    .join("");
}

function projectPendingDesktopAction(threadId, request) {
  const requestId = requestIdKey(request.id);
  const method = readString(request.method);
  const params = request.params && typeof request.params === "object" && !Array.isArray(request.params)
    ? request.params
    : {};
  if (!requestId || !method) {
    return null;
  }

  if (method === "item/tool/requestUserInput") {
    const questions = Array.isArray(params.questions) ? params.questions : [];
    if (questions.length === 0) {
      return null;
    }
  }

  return {
    // Keep the original JSON-RPC scalar for the relay request and the Desktop
    // follower reply. requestIdKey is only an internal map/deduplication key.
    id: request.id,
    method,
    params: {
      ...params,
      remodexActionSource: DESKTOP_IPC_ACTION_SOURCE,
      remodexDesktopMirror: true,
      remodexDesktopIpcMirror: true,
      threadId: readString(params.threadId) || readString(params.thread_id) || threadId,
    },
  };
}

function applyConversationStateChange(previousState, change) {
  if (!change || typeof change !== "object") {
    return null;
  }

  if (change.type === "snapshot" || change.type === "Snapshot") {
    return cloneJSON(change.conversationState || change.conversation_state || {});
  }

  if (change.type !== "patches" && change.type !== "Patches") {
    return previousState || null;
  }

  const patches = Array.isArray(change.patches) ? change.patches : [];
  if (!previousState || patches.length === 0) {
    return previousState || null;
  }

  // Copy-on-write: clone only the nodes along each patch path and share the
  // rest with the previous state. Besides skipping an O(state) deep clone per
  // broadcast, preserving the identity of untouched turns lets the projector
  // reuse their cached projection instead of re-diffing them.
  let nextState = shallowCloneNode(previousState);
  const clonedNodes = new Set([nextState]);
  for (const patch of patches) {
    if (Array.isArray(patch?.path) && patch.path.length === 0) {
      const op = readString(patch?.op).toLowerCase();
      if (op === "add" || op === "replace") {
        nextState = cloneJSON(patch.value);
        clonedNodes.clear();
        clonedNodes.add(nextState);
        continue;
      }
      return null;
    }
    if (!applyImmerPatchCopyOnWrite(nextState, patch, clonedNodes)) {
      return null;
    }
  }
  return nextState;
}

function shallowCloneNode(value) {
  return Array.isArray(value) ? value.slice() : { ...value };
}

function isPatchChange(change) {
  return change?.type === "patches" || change?.type === "Patches";
}

function isSnapshotChange(change) {
  return change?.type === "snapshot" || change?.type === "Snapshot";
}

function normalizedTurnStore(state) {
  const turnHistory = state?.turnHistory ?? state?.turn_history;
  const history = turnHistory?.history;
  const entities = history?.entitiesByKey ?? history?.entities_by_key;
  if (!entities || typeof entities !== "object" || Array.isArray(entities)) {
    return null;
  }
  return { history, entities };
}

function hasNormalizedTurnStore(state) {
  return Boolean(normalizedTurnStore(state));
}

function normalizedTurnIdForEntity(entityKey, entity) {
  const keyedTurnId = entityKey.startsWith("turn:")
    ? readString(entityKey.slice("turn:".length))
    : "";
  const entityTurnId = readString(entity?.turnId) || readString(entity?.turn_id);
  const looksLikeTurn = Boolean(keyedTurnId)
    || (Boolean(entityTurnId) && (entity?.status != null || Array.isArray(entity?.items)));
  return looksLikeTurn ? keyedTurnId || entityTurnId : "";
}

function createNormalizedLiveIndex(state) {
  const store = normalizedTurnStore(state);
  if (!store) {
    return null;
  }
  const rawTurns = Array.isArray(state?.turns) ? state.turns : [];
  const rawTurnIds = new Set();
  const rawIndexByTurnId = new Map();
  for (let rawIndex = 0; rawIndex < rawTurns.length; rawIndex += 1) {
    const rawTurnId = turnIdOf(rawTurns[rawIndex]);
    if (rawTurnId) {
      rawTurnIds.add(rawTurnId);
      rawIndexByTurnId.set(rawTurnId, rawIndex);
    }
  }
  const turnIdByEntityKey = new Map();
  const normalizedTurnIds = new Set();
  for (const [entityKey, entity] of Object.entries(store.entities)) {
    if (!entity || typeof entity !== "object") {
      continue;
    }
    const turnId = normalizedTurnIdForEntity(entityKey, entity);
    if (!turnId) {
      continue;
    }
    turnIdByEntityKey.set(entityKey, turnId);
    normalizedTurnIds.add(turnId);
  }

  const entries = [];
  const entryIndexByTurnId = new Map();
  const appendEntityKey = (key) => {
    const entityKey = readString(key);
    const turnId = entityKey ? turnIdByEntityKey.get(entityKey) : "";
    if (!turnId || entryIndexByTurnId.has(turnId)) {
      return;
    }
    entryIndexByTurnId.set(turnId, entries.length);
    entries.push({ id: turnId, entityKey, rawIndex: rawIndexByTurnId.get(turnId) ?? null });
  };
  for (const island of Array.isArray(store.history?.islands) ? store.history.islands : []) {
    for (const entry of Array.isArray(island?.entries) ? island.entries : []) {
      appendEntityKey(readString(entry?.value) || readString(entry?.key));
    }
  }
  if (entries.length === 0) {
    for (const entityKey of turnIdByEntityKey.keys()) {
      appendEntityKey(entityKey);
    }
  }
  for (let rawIndex = 0; rawIndex < rawTurns.length; rawIndex += 1) {
    const rawTurn = rawTurns[rawIndex];
    if (!rawTurn || typeof rawTurn !== "object") {
      continue;
    }
    const rawTurnId = turnIdOf(rawTurn) || `ipc-turn-${entries.length}`;
    if (entryIndexByTurnId.has(rawTurnId)) {
      continue;
    }
    entryIndexByTurnId.set(rawTurnId, entries.length);
    entries.push({
      id: rawTurnId,
      entityKey: null,
      rawIndex: rawIndexByTurnId.get(rawTurnId) ?? rawIndex,
    });
  }

  const index = {
    entries,
    entryIndexByTurnId,
    turnIdByEntityKey,
    activeTurnIds: new Set(),
    pendingReviewOverlays: [],
    hasHistoryOutsideRawTurns: Array.from(normalizedTurnIds).some(
      (turnId) => !rawTurnIds.has(turnId)
    ),
  };
  for (const entry of entries) {
    const turn = resolveIndexedTurn(state, entry);
    if (turn && isActiveRawTurn(turn)) {
      index.activeTurnIds.add(entry.id);
    }
    if (turn && entry.rawIndex == null) {
      for (const item of Array.isArray(turn.items) ? turn.items : []) {
        if (normalizeToken(item?.type) === "automaticapprovalreview") {
          const overlay = { turnId: entry.id, item };
          index.pendingReviewOverlays.push(overlay);
        }
      }
    }
  }
  return index;
}

function normalizedLiveIndexNeedsRebuild(change) {
  for (const patch of Array.isArray(change?.patches) ? change.patches : []) {
    const path = Array.isArray(patch?.path) ? patch.path : [];
    if (path.length === 0) {
      return true;
    }
    if (path[0] === "turns") {
      if (path.length <= 2 || path[2] === "id" || path[2] === "turnId" || path[2] === "turn_id") {
        return true;
      }
      continue;
    }
    if (path[0] !== "turnHistory" && path[0] !== "turn_history") {
      continue;
    }
    if (path.length <= 3 || path[1] !== "history") {
      return true;
    }
    if (path[2] === "islands") {
      return true;
    }
    if (path[2] !== "entitiesByKey" && path[2] !== "entities_by_key") {
      continue;
    }
    if (path.length <= 4 || path[4] === "turnId" || path[4] === "turn_id" || path[4] === "id") {
      return true;
    }
  }
  return false;
}

function refreshTouchedNormalizedActiveTurns(index, state, change) {
  const touchedTurnIds = new Set();
  const touchedReviewTurnIds = new Set();
  for (const patch of Array.isArray(change?.patches) ? change.patches : []) {
    const path = Array.isArray(patch?.path) ? patch.path : [];
    if (path[0] === "turns" && Number.isInteger(path[1]) && path[2] === "status") {
      const rawTurn = Array.isArray(state?.turns) ? state.turns[path[1]] : null;
      const turnId = turnIdOf(rawTurn);
      if (turnId) {
        touchedTurnIds.add(turnId);
      }
      continue;
    }
    if ((path[0] === "turnHistory" || path[0] === "turn_history")
      && path[1] === "history"
      && (path[2] === "entitiesByKey" || path[2] === "entities_by_key")
      && path[4] === "status") {
      const turnId = index.turnIdByEntityKey.get(readString(path[3]));
      if (turnId) {
        touchedTurnIds.add(turnId);
      }
    }
    if ((path[0] === "turnHistory" || path[0] === "turn_history")
      && path[1] === "history"
      && (path[2] === "entitiesByKey" || path[2] === "entities_by_key")
      && path[4] === "items") {
      const turnId = index.turnIdByEntityKey.get(readString(path[3]));
      const entryIndex = turnId ? index.entryIndexByTurnId.get(turnId) : null;
      const entry = entryIndex == null ? null : index.entries[entryIndex];
      const turn = entry ? resolveIndexedTurn(state, entry) : null;
      const item = Number.isInteger(path[5]) && Array.isArray(turn?.items)
        ? turn.items[path[5]]
        : null;
      const isStructuralItemPatch = path.length <= 6 || path[6] === "type";
      if (turnId && (isStructuralItemPatch
        || normalizeToken(item?.type) === "automaticapprovalreview")) {
        touchedReviewTurnIds.add(turnId);
      }
    }
  }
  for (const turnId of touchedTurnIds) {
    const entryIndex = index.entryIndexByTurnId.get(turnId);
    const entry = entryIndex == null ? null : index.entries[entryIndex];
    const turn = entry ? resolveIndexedTurn(state, entry) : null;
    if (turn && isActiveRawTurn(turn)) {
      index.activeTurnIds.add(turnId);
    } else {
      index.activeTurnIds.delete(turnId);
    }
  }
  for (const turnId of touchedReviewTurnIds) {
    const entryIndex = index.entryIndexByTurnId.get(turnId);
    const entry = entryIndex == null ? null : index.entries[entryIndex];
    const turn = entry ? resolveIndexedTurn(state, entry) : null;
    if (!turn || entry?.rawIndex != null) {
      continue;
    }
    for (const item of Array.isArray(turn.items) ? turn.items : []) {
      if (normalizeToken(item?.type) !== "automaticapprovalreview") {
        continue;
      }
      const overlay = { turnId, item };
      index.pendingReviewOverlays.push(overlay);
    }
  }
}

function latestActiveRawTurn(state) {
  const turns = Array.isArray(state?.turns) ? state.turns : [];
  for (let index = turns.length - 1; index >= 0; index -= 1) {
    const status = normalizeToken(turns[index]?.status);
    if (status === "inprogress"
      || status === "running"
      || status === "active"
      || status === "processing") {
      return backgroundRawTurn(turns[index], index);
    }
  }
  return null;
}

function boundedDesktopLiveState(
  state,
  nowValue = Date.now(),
  retainedTurnIds = new Set(),
  normalizedIndex = null
) {
  return {
    ...(state && typeof state === "object" ? state : {}),
    turns: boundedDesktopLiveTurns(state, nowValue, retainedTurnIds, normalizedIndex),
  };
}

function boundedDesktopActivityState(state) {
  const rawState = state && typeof state === "object" ? state : {};
  return {
    title: readString(rawState.title) || readString(rawState.name),
    cwd: readString(rawState.cwd) || readString(rawState.current_working_directory),
    threadRuntimeStatus: compactDesktopRuntimeStatus(rawState.threadRuntimeStatus),
    status: compactDesktopRuntimeStatus(rawState.status),
    hasUnreadTurn: rawState.hasUnreadTurn ?? rawState.has_unread_turn,
    unreadMessageCount: rawState.unreadMessageCount ?? rawState.unread_message_count,
    requests: (Array.isArray(rawState.requests) ? rawState.requests : []).map((request) => ({
      id: request?.id,
      method: readString(request?.method),
      completed: request?.completed === true,
    })),
    turns: (Array.isArray(rawState.turns) ? rawState.turns : []).map(compactDesktopActivityTurn),
  };
}

function compactDesktopRuntimeStatus(status) {
  if (status && typeof status === "object" && !Array.isArray(status)) {
    return {
      type: readString(status.type),
      activeFlags: Array.isArray(status.activeFlags) ? status.activeFlags.filter((flag) => (
        flag === "waitingOnApproval" || flag === "waitingOnUserInput"
      )) : [],
    };
  }
  return readString(status);
}

function compactDesktopActivityTurn(turn) {
  return {
    id: readString(turn?.id),
    turnId: readString(turn?.turnId),
    turn_id: readString(turn?.turn_id),
    status: readString(turn?.status),
    error: turn?.error ? true : null,
    startedAt: finiteTimestamp(turn?.startedAt),
    started_at: finiteTimestamp(turn?.started_at),
    completedAt: finiteTimestamp(turn?.completedAt),
    completed_at: finiteTimestamp(turn?.completed_at),
    turnStartedAtMs: finiteTimestamp(turn?.turnStartedAtMs),
    turn_started_at_ms: finiteTimestamp(turn?.turn_started_at_ms),
    turnCompletedAtMs: finiteTimestamp(turn?.turnCompletedAtMs),
    turn_completed_at_ms: finiteTimestamp(turn?.turn_completed_at_ms),
    startedAtMs: finiteTimestamp(turn?.startedAtMs ?? turn?.started_at_ms),
    completedAtMs: finiteTimestamp(turn?.completedAtMs ?? turn?.completed_at_ms),
    items: compactLatestActivityItems(turn),
  };
}

function compactLatestActivityItems(turn) {
  const items = Array.isArray(turn?.items) ? turn.items : [];
  // Token patches must not copy the growing item history. A small tail is
  // enough for a current semantic label; absence remains unknown.
  for (let index = items.length - 1; index >= Math.max(0, items.length - 32); index -= 1) {
    const item = items[index];
    if (!projectSemanticItem(item)) {
      continue;
    }
    return [{
      id: readString(item?.id),
      itemId: readString(item?.itemId),
      item_id: readString(item?.item_id),
      type: readString(item?.type),
    }];
  }
  return [];
}

function finiteTimestamp(value) {
  if (value == null || value === "") {
    return null;
  }
  const number = Number(value);
  return Number.isFinite(number) ? number : null;
}

function boundedDesktopLiveTurns(
  state,
  nowValue = Date.now(),
  retainedTurnIds = new Set(),
  normalizedIndex = null
) {
  if (normalizedIndex) {
    return boundedIndexedDesktopLiveTurns(
      state,
      normalizedIndex,
      nowValue,
      retainedTurnIds
    );
  }
  const orderedTurns = backgroundHistoryTurns(state);
  if (orderedTurns.length <= 1) {
    return normalizeBoundedTurnsForRuntime(
      orderedTurns.map((turn, index) => withStableProjectedTurnId(turn, index)),
      state,
      retainedTurnIds
    );
  }

  // History is canonical elsewhere. Live projection needs only the newest turn,
  // fresh parallel work, and turns retained for one terminal diff.
  const selectedIndexes = new Set([orderedTurns.length - 1]);
  const freshActiveIndexes = [];
  for (let index = 0; index < orderedTurns.length; index += 1) {
    const turn = orderedTurns[index];
    if (isActiveRawTurn(turn) && isRawTurnActivityFresh(turn, nowValue)) {
      freshActiveIndexes.push(index);
    }
    const turnId = turnIdOf(turn);
    if (turnId && retainedTurnIds.has(turnId)) {
      selectedIndexes.add(index);
    }
  }
  // Preserve parallel live work without letting an ancient stale inProgress
  // entity resurrect itself. Two active turns plus the canonical tail keeps
  // projection bounded even for multi-gigabyte histories.
  for (const index of freshActiveIndexes.slice(-2)) {
    selectedIndexes.add(index);
  }
  const selectedTurns = Array.from(selectedIndexes)
    .sort((left, right) => left - right)
    .map((index) => withStableProjectedTurnId(orderedTurns[index], index));
  return normalizeBoundedTurnsForRuntime(selectedTurns, state, retainedTurnIds);
}

function boundedIndexedDesktopLiveTurns(state, index, nowValue, retainedTurnIds, canonicalActivity = false) {
  if (index.entries.length === 0) {
    return [];
  }
  const selectedTurnIds = new Set();
  const tailEntry = index.entries[index.entries.length - 1];
  if (tailEntry?.id) {
    selectedTurnIds.add(tailEntry.id);
  }
  for (const turnId of retainedTurnIds) {
    if (index.entryIndexByTurnId.has(turnId)) {
      selectedTurnIds.add(turnId);
    }
  }
  const freshActiveTurnIds = [];
  for (const turnId of index.activeTurnIds) {
    const entryIndex = index.entryIndexByTurnId.get(turnId);
    if (entryIndex == null) {
      continue;
    }
    const turn = resolveIndexedTurn(state, index.entries[entryIndex]);
    if (turn && isRawTurnActivityFresh(turn, nowValue)) {
      freshActiveTurnIds.push(turnId);
    }
  }
  freshActiveTurnIds.sort((left, right) => (
    index.entryIndexByTurnId.get(left) - index.entryIndexByTurnId.get(right)
  ));
  for (const turnId of freshActiveTurnIds.slice(-2)) {
    selectedTurnIds.add(turnId);
  }
  const selectedTurns = Array.from(selectedTurnIds)
    .map((turnId) => index.entryIndexByTurnId.get(turnId))
    .filter((entryIndex) => entryIndex != null)
    .sort((left, right) => left - right)
    .map((entryIndex) => {
      const entry = index.entries[entryIndex];
      const turn = resolveIndexedTurn(state, entry);
      if (!turn) {
        return null;
      }
      return turnIdOf(turn) || (canonicalActivity && entry.rawIndex != null)
        ? turn : { ...turn, id: entry.id };
    })
    .filter(Boolean);
  return canonicalActivity ? selectedTurns : normalizeBoundedTurnsForRuntime(selectedTurns, state, retainedTurnIds);
}

function resolveIndexedTurn(state, entry) {
  if (entry.rawIndex != null) {
    return Array.isArray(state?.turns) ? state.turns[entry.rawIndex] : null;
  }
  const store = normalizedTurnStore(state);
  return entry.entityKey && store ? store.entities[entry.entityKey] || null : null;
}

function turnIdOf(turn) {
  return readString(turn?.id)
    || readString(turn?.turnId)
    || readString(turn?.turn_id);
}

function withStableProjectedTurnId(turn, fullHistoryIndex) {
  return turnIdOf(turn)
    ? turn
    : { ...turn, id: `ipc-turn-${fullHistoryIndex}` };
}

function activeDesktopTurnDescriptors(state) {
  const turns = Array.isArray(state?.turns) ? state.turns : [];
  const descriptors = [];
  for (const turn of turns) {
    if (!isActiveRawTurn(turn)) {
      continue;
    }
    const id = turnIdOf(turn);
    if (id) {
      descriptors.push({
        id,
        status: readString(turn?.status) || "inProgress",
        turn,
      });
    }
  }
  return descriptors;
}

function desktopLiveTurnLifecycleNotification(method, threadId, turn) {
  const status = readString(turn?.status) || (method === "turn/started" ? "inProgress" : "completed");
  return {
    method,
    params: {
      threadId,
      turnId: turn.id,
      id: turn.id,
      status,
      turn: { id: turn.id, status },
      remodexDesktopMirror: true,
      remodexDesktopIpcMirror: true,
      // Lets a live authoritative start clear a guessed `.stopped` marker that
      // survived a prior disconnect, even when the chat is already selected.
      remodexBackgroundDiscovery: method === "turn/started",
      remodexActionSource: DESKTOP_IPC_ACTION_SOURCE,
    },
  };
}

function notificationWithTurnIdentityContinuity(notification) {
  if (notification?.method !== "turn/started") {
    return notification;
  }
  return {
    ...notification,
    params: {
      ...(notification.params || {}),
      // This is the same logical run re-announced under canonical Desktop IDs,
      // not a new turn. The phone keeps its recovered-turn viewport ownership.
      remodexTurnIdentityContinuity: true,
    },
  };
}

function normalizeBoundedTurnsForRuntime(turns, state, retainedTurnIds = new Set()) {
  if (!isExplicitlyIdleDesktopRuntime(state)) {
    return turns;
  }
  return turns.map((turn) => (
    isActiveRawTurn(turn) && !retainedTurnIds.has(turnIdOf(turn))
      ? { ...turn, status: "completed" }
      : turn
  ));
}

function desktopRuntimeStatusToken(state) {
  return normalizeToken(
    readString(state?.threadRuntimeStatus?.type)
      || readString(state?.thread_runtime_status?.type)
      || readString(state?.runtimeStatus?.type)
      || readString(state?.runtime_status?.type)
  );
}

function isExplicitlyIdleDesktopRuntime(state) {
  const status = desktopRuntimeStatusToken(state);
  return status === "idle"
    || status === "inactive"
    || status === "completed"
    || status === "stopped"
    || status === "notrunning";
}

function isActiveRawTurn(turn) {
  const status = normalizeToken(turn?.status);
  return status === "inprogress"
    || status === "running"
    || status === "active"
    || status === "processing";
}

function isRawTurnActivityFresh(turn, nowValue) {
  const startedAt = Number(turn?.turnStartedAtMs ?? turn?.turn_started_at_ms);
  const durationMs = Number(turn?.durationMs ?? turn?.duration_ms);
  if (!Number.isFinite(startedAt) || startedAt <= 0) {
    return false;
  }
  const activityAt = Number.isFinite(durationMs) && durationMs >= 0
    ? startedAt + durationMs
    : startedAt;
  return nowValue - activityAt <= STALE_ACTIVE_READ_MAX_AGE_MS;
}

function backgroundRawTurnById(state, turnId) {
  const turns = Array.isArray(state?.turns) ? state.turns : [];
  for (let index = turns.length - 1; index >= 0; index -= 1) {
    const turn = backgroundRawTurn(turns[index], index);
    if (turn.id === turnId) {
      return turn;
    }
  }
  return null;
}

function backgroundHistoryTurns(state) {
  const turns = Array.isArray(state?.turns) ? state.turns.filter(Boolean) : [];
  const turnHistory = state?.turnHistory ?? state?.turn_history;
  const history = turnHistory?.history;
  const entities = history?.entitiesByKey ?? history?.entities_by_key;
  if (!entities || typeof entities !== "object" || Array.isArray(entities)) {
    return turns;
  }

  const rawTurnsById = new Map();
  for (const turn of turns) {
    const turnId = readString(turn?.id)
      || readString(turn?.turnId)
      || readString(turn?.turn_id);
    if (turnId) {
      rawTurnsById.set(turnId, turn);
    }
  }
  const orderedTurns = [];
  const addedTurnIds = new Set();
  const addedEntityKeys = new Set();
  const appendEntity = (key) => {
    const entityKey = readString(key);
    const entity = entities[entityKey];
    if (!entityKey || addedEntityKeys.has(entityKey) || !entity || typeof entity !== "object") {
      return;
    }
    const keyedTurnId = entityKey.startsWith("turn:")
      ? readString(entityKey.slice("turn:".length))
      : "";
    const entityTurnId = readString(entity?.turnId) || readString(entity?.turn_id);
    const turnId = keyedTurnId || entityTurnId;
    const looksLikeTurn = Boolean(keyedTurnId)
      || (Boolean(entityTurnId) && (entity?.status != null || Array.isArray(entity?.items)));
    if (!looksLikeTurn || !turnId || addedTurnIds.has(turnId)) {
      return;
    }
    addedEntityKeys.add(entityKey);
    addedTurnIds.add(turnId);
    // Prefer the fresher legacy/live object when Litter materialized this same
    // turn in both stores, but keep the canonical island position.
    orderedTurns.push(rawTurnsById.get(turnId) || entity);
  };

  // Litter's islands preserve timeline order even though entitiesByKey is a
  // normalized object store. Prefer that order, then tolerate snapshots that
  // provide only the entity map.
  for (const island of Array.isArray(history?.islands) ? history.islands : []) {
    for (const entry of Array.isArray(island?.entries) ? island.entries : []) {
      appendEntity(readString(entry?.value) || readString(entry?.key));
    }
  }
  // When islands exist they are the canonical order. Do not append orphaned
  // normalized entities after the tail: a stale unreferenced inProgress turn
  // would otherwise look newer than the real current turn. Entity-map order is
  // only a compatibility fallback for snapshots that omit islands entirely.
  if (orderedTurns.length === 0) {
    for (const key of Object.keys(entities)) {
      appendEntity(key);
    }
  }
  for (const turn of turns) {
    const turnId = readString(turn?.id)
      || readString(turn?.turnId)
      || readString(turn?.turn_id);
    if (!turnId || !addedTurnIds.has(turnId)) {
      orderedTurns.push(turn);
    }
  }
  return orderedTurns.length > 0 ? orderedTurns : turns;
}

function backgroundRawTurn(turn, index) {
  const id = readString(turn?.turnId)
    || readString(turn?.turn_id)
    || readString(turn?.id)
    // Must match desktop-ipc-conversation-projector so opening the thread
    // mid-run does not replace the active id and strand iOS running state.
    || `ipc-turn-${index}`;
  const status = normalizeToken(turn?.status);
  let normalizedStatus = "completed";
  if (status === "inprogress" || status === "running" || status === "active" || status === "processing") {
    normalizedStatus = "inProgress";
  } else if (status === "failed" || status === "error" || status === "systemerror") {
    normalizedStatus = "failed";
  } else if (status === "interrupted" || status === "cancelled" || status === "canceled" || status === "stopped") {
    normalizedStatus = "interrupted";
  }
  const identityItems = (Array.isArray(turn?.items) ? turn.items : []).flatMap((item) => {
    const itemId = readString(item?.id) || readString(item?.itemId) || readString(item?.item_id);
    const itemType = readString(item?.type);
    if (!itemType || (!itemId && normalizeToken(itemType) !== "usermessage")) {
      return [];
    }
    return [{
      ...(itemId ? { id: itemId } : {}),
      type: itemType,
      ...(normalizeToken(itemType) === "usermessage"
        ? { content: compactBackgroundPromptEntries(item?.content) }
        : {}),
    }];
  });
  const paramsInput = Array.isArray(turn?.params?.input)
    ? compactBackgroundPromptEntries(turn.params.input)
    : null;
  const startedAt = turn?.startedAt
    ?? turn?.started_at
    ?? turn?.turnStartedAtMs
    ?? turn?.turn_started_at_ms
    ?? null;
  return {
    id,
    status: normalizedStatus,
    error: turn?.error ?? null,
    ...(paramsInput ? { params: { input: paramsInput } } : {}),
    ...(identityItems.length > 0 ? { items: identityItems } : {}),
    ...(startedAt != null ? { startedAt } : {}),
  };
}

// Background discovery retains only the text needed to recognize the same run
// after id promotion; image payloads and expanded runtime context stay in the
// canonical raw state instead of being duplicated in lifecycle bookkeeping.
function compactBackgroundPromptEntries(entries) {
  if (!Array.isArray(entries)) {
    return [];
  }
  return entries.flatMap((entry) => {
    if (typeof entry === "string") {
      return entry ? [entry] : [];
    }
    if (!entry || typeof entry !== "object") {
      return [];
    }
    const text = readString(entry.text)
      || readString(entry.message)
      || readString(entry.content);
    return text ? [{ text }] : [];
  });
}

function backgroundTurnLifecycleNotification(method, threadId, turn) {
  const turnId = readString(turn?.id);
  const params = {
    threadId,
    remodexDesktopMirror: true,
    remodexDesktopIpcMirror: true,
    remodexBackgroundDiscovery: true,
    remodexActionSource: DESKTOP_IPC_ACTION_SOURCE,
  };
  if (turnId) {
    params.turnId = turnId;
    params.id = turnId;
  }
  if (method === "turn/completed") {
    params.status = readString(turn?.status) || "completed";
    if (turn?.error != null) {
      params.error = cloneJSON(turn.error);
    }
  }
  return { method, params };
}

function isRemodexLiveOwnerBroadcast(params) {
  return readString(params?.remodexOwnerSource) === REMODEX_LIVE_OWNER_SOURCE;
}

// Resolutions of Desktop-owned prompts are mirror events too; the tags let iOS
// reconcile them without treating them as local runtime work.
function projectedResolvedNotification(threadId, requestId) {
  return {
    method: "serverRequest/resolved",
    params: {
      threadId,
      requestId,
      remodexDesktopMirror: true,
      remodexDesktopIpcMirror: true,
      remodexActionSource: DESKTOP_IPC_ACTION_SOURCE,
    },
  };
}

function isPeerOwnershipSnapshot(params) {
  return !isRemodexLiveOwnerBroadcast(params) && normalizeToken(params?.change?.type) === "snapshot";
}

function markDeliveryFailureError(error) {
  error.remodexDeliveryFailed = true;
  return error;
}

function isDeliveryFailureError(error) {
  return error?.remodexDeliveryFailed === true;
}

// Thread/list is available before the first Desktop IPC snapshot. Its rollout
// path gives an immutable session origin without guessing from a missing
// discovery answer. Unknown or unreadable provenance stays unknown.
function desktopOriginFromThreadRow(thread) {
  const threadId = readString(thread?.id);
  if (!threadId) {
    return null;
  }
  if (isDesktopRolloutOrigin({
    originator: thread?.originator || thread?.metadata?.originator,
    source: thread?.source || thread?.metadata?.source,
  })) {
    return true;
  }

  const filePath = readString(thread?.path) || readString(thread?.rolloutPath);
  if (!filePath) {
    return null;
  }
  let fileHandle;
  try {
    const size = fs.statSync(filePath).size;
    if (!size) {
      return null;
    }
    fileHandle = fs.openSync(filePath, "r");
    const buffer = Buffer.alloc(Math.min(size, DESKTOP_ORIGIN_METADATA_HEAD_BYTES));
    const bytesRead = fs.readSync(fileHandle, buffer, 0, buffer.length, 0);
    const head = buffer.toString("utf8", 0, bytesRead);
    const lineEnd = head.indexOf("\n");
    const firstLine = lineEnd < 0 ? head : head.slice(0, lineEnd);
    const entry = safeParseJSON(firstLine);
    const payload = entry?.type === "session_meta" ? entry.payload : null;
    if (readString(payload?.id) !== threadId) {
      return null;
    }
    return isDesktopRolloutOrigin(payload);
  } catch {
    return null;
  } finally {
    if (fileHandle !== undefined) {
      try {
        fs.closeSync(fileHandle);
      } catch {
        // A failed metadata read must not interrupt thread/list delivery.
      }
    }
  }
}

function seedConversationStateFromThreadRead(response) {
  const conversationState = response?.conversationState || response?.conversation_state;
  if (conversationState && typeof conversationState === "object" && !Array.isArray(conversationState)) {
    return cloneJSON(conversationState);
  }

  const thread = response?.thread && typeof response.thread === "object" && !Array.isArray(response.thread)
    ? response.thread
    : {};
  return {
    turns: Array.isArray(thread.turns) ? cloneJSON(thread.turns) : [],
    requests: Array.isArray(thread.requests) ? cloneJSON(thread.requests) : [],
  };
}

function createEmptyConversationState() {
  return {
    turns: [],
    requests: [],
  };
}

function applyImmerPatchCopyOnWrite(target, patch, clonedNodes) {
  const patchPath = Array.isArray(patch?.path) ? patch.path : [];
  const op = readString(patch?.op).toLowerCase();
  if (!op || patchPath.length === 0) {
    return false;
  }

  let parent = target;
  for (let index = 0; index < patchPath.length - 1; index += 1) {
    const key = patchPath[index];
    const child = parent?.[key];
    if (child == null || typeof child !== "object") {
      return false;
    }
    if (clonedNodes.has(child)) {
      parent = child;
      continue;
    }
    const clonedChild = shallowCloneNode(child);
    clonedNodes.add(clonedChild);
    parent[key] = clonedChild;
    parent = clonedChild;
  }

  const key = patchPath[patchPath.length - 1];
  if (op === "remove") {
    if (Array.isArray(parent) && Number.isInteger(key)) {
      if (key < 0 || key >= parent.length) {
        return false;
      }
      parent.splice(key, 1);
      return true;
    } else if (parent && typeof parent === "object") {
      if (!Object.prototype.hasOwnProperty.call(parent, key)) {
        return false;
      }
      delete parent[key];
      return true;
    }
    return false;
  }

  if (op === "add" || op === "replace") {
    if (Array.isArray(parent) && Number.isInteger(key)) {
      if (op === "add") {
        if (key < 0 || key > parent.length) {
          return false;
        }
        parent.splice(key, 0, patch.value);
      } else {
        if (key < 0 || key >= parent.length) {
          return false;
        }
        parent[key] = patch.value;
      }
      return true;
    } else if (parent && typeof parent === "object") {
      parent[key] = patch.value;
      return true;
    }
  }
  return false;
}

function readThreadId(params) {
  return readString(params?.threadId)
    || readString(params?.thread_id)
    || readString(params?.conversationId)
    || readString(params?.conversation_id);
}


module.exports = {
  ACTION_METHODS,
  APPROVAL_DECISIONS,
  REMODEX_LIVE_OWNER_SOURCE,
  REPLY_METHOD_BY_ACTION_METHOD,
  STALE_ACTIVE_READ_MAX_AGE_MS,
  activeDesktopTurnDescriptors,
  applyConversationStateChange,
  backgroundHistoryTurns,
  backgroundRawTurnById,
  backgroundTurnLifecycleNotification,
  boundedDesktopActivityState,
  boundedDesktopLiveState,
  boundedDesktopLiveTurns,
  boundedIndexedDesktopLiveTurns,
  createEmptyConversationState,
  createNormalizedLiveIndex,
  desktopFollowerPayloadForResponse,
  desktopLiveTurnLifecycleNotification,
  desktopOriginFromThreadRow,
  desktopRuntimeStatusToken,
  hasNormalizedTurnStore,
  isDeliveryFailureError,
  isExplicitlyIdleDesktopRuntime,
  isPatchChange,
  isPeerOwnershipSnapshot,
  isRemodexLiveOwnerBroadcast,
  isSnapshotChange,
  latestActiveRawTurn,
  markDeliveryFailureError,
  normalizeBoundedTurnsForRuntime,
  normalizedLiveIndexNeedsRebuild,
  notificationWithTurnIdentityContinuity,
  projectDesktopAssistantDeltaNotifications,
  projectPendingDesktopAction,
  projectPendingDesktopActions,
  projectedResolvedNotification,
  readThreadId,
  refreshTouchedNormalizedActiveTurns,
  seedConversationStateFromThreadRead,
  snapshotAssistantMessageTexts,
  turnIdOf,
};
