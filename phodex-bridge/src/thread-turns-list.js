// FILE: thread-turns-list.js
// Purpose: Coordinates thread/turns/list fast-page JSONL handoff, adaptive pagination, and relay payload sizing.
// Layer: Bridge service module
// Exports: createThreadTurnsListModule

const { randomBytes } = require("crypto");
const {
  isThreadTurnStateProbeRequest,
  isUserRoleItem,
  readUserItemText,
  visibleUserPromptText,
} = require("./desktop-ipc-shared");
const {
  readRecentSessionJsonlTurns,
} = require("./session-jsonl-history");

function createThreadTurnsListModule({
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
}) {
function createThreadTurnsListFastPageCoordinator({
  waitMs = RELAY_JSONL_FAST_FIRST_PAGE_WAIT_MS,
  handoffTTLms = RELAY_JSONL_CANONICAL_HANDOFF_TTL_MS,
  maxHandoffs = RELAY_JSONL_CANONICAL_HANDOFF_MAX_ENTRIES,
  payloadSoftLimitBytes = RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES,
  sanitizeForRelay = sanitizeThreadHistoryImagesForRelay,
  now = Date.now,
  setTimeoutImpl = setTimeout,
  clearTimeoutImpl = clearTimeout,
  createToken = () => randomBytes(12).toString("hex"),
} = {}) {
  const handoffsByToken = new Map();
  const latestHandoffTokenByThread = new Map();
  const canonicalFirstPageByKey = new Map();

  function pruneHandoffs() {
    const cutoff = now() - handoffTTLms;
    for (const [token, entry] of handoffsByToken) {
      if (entry.createdAt >= cutoff) {
        continue;
      }
      handoffsByToken.delete(token);
      if (latestHandoffTokenByThread.get(entry.threadId) === token) {
        latestHandoffTokenByThread.delete(entry.threadId);
      }
    }
    for (const [cacheKey, entry] of canonicalFirstPageByKey) {
      if (entry.createdAt < cutoff) {
        canonicalFirstPageByKey.delete(cacheKey);
      }
    }
    while (handoffsByToken.size > maxHandoffs) {
      const oldestToken = handoffsByToken.keys().next().value;
      const oldest = handoffsByToken.get(oldestToken);
      handoffsByToken.delete(oldestToken);
      if (oldest && latestHandoffTokenByThread.get(oldest.threadId) === oldestToken) {
        latestHandoffTokenByThread.delete(oldest.threadId);
      }
    }
  }

  function rememberHandoff(threadId, canonicalOutcomePromise, jsonlFallback) {
    pruneHandoffs();
    const token = createToken();
    const entry = {
      token,
      threadId,
      canonicalOutcomePromise,
      hadNonEmptyJsonl: Boolean(jsonlFallback?.response),
      anchorTurnId: firstTurnsListTurnId(jsonlFallback?.response),
      createdAt: now(),
    };
    handoffsByToken.set(token, entry);
    latestHandoffTokenByThread.set(threadId, token);
    pruneHandoffs();
    return token;
  }

  function consumeHandoff(entry) {
    if (!entry?.token) {
      return;
    }
    handoffsByToken.delete(entry.token);
    if (latestHandoffTokenByThread.get(entry.threadId) === entry.token) {
      latestHandoffTokenByThread.delete(entry.threadId);
    }
  }

  function canonicalFirstPageOutcome(cacheKey, canonicalRequest, fetchCanonical) {
    pruneHandoffs();
    const existing = canonicalFirstPageByKey.get(cacheKey);
    if (existing) {
      return existing.canonicalOutcomePromise;
    }
    const canonicalOutcomePromise = settleThreadTurnsListCanonicalOutcome(
      fetchCanonical(canonicalRequest)
    );
    canonicalFirstPageByKey.set(cacheKey, {
      canonicalOutcomePromise,
      createdAt: now(),
    });
    canonicalOutcomePromise.then(() => {
      forgetCanonicalFirstPage(cacheKey, canonicalOutcomePromise);
    });
    return canonicalOutcomePromise;
  }

  function forgetCanonicalFirstPage(cacheKey, canonicalOutcomePromise) {
    const existing = canonicalFirstPageByKey.get(cacheKey);
    if (existing?.canonicalOutcomePromise === canonicalOutcomePromise) {
      canonicalFirstPageByKey.delete(cacheKey);
    }
  }

  function readHandoffEntry(request) {
    pruneHandoffs();
    const threadId = threadIdFromRequestParams(request?.params);
    const cursor = request?.params?.cursor;
    const token = threadTurnsListHandoffDescriptor(cursor)?.token
      || latestHandoffTokenByThread.get(threadId)
      || "";
    const entry = token ? handoffsByToken.get(token) : null;
    return entry?.threadId === threadId ? entry : null;
  }

  async function awaitCanonicalOutcome(canonicalOutcomePromise) {
    const outcome = await canonicalOutcomePromise;
    if (!outcome.ok) {
      throw outcome.error;
    }
    return outcome.response;
  }

  async function extendCanonicalResponseThroughAnchor(
    response,
    canonicalRequest,
    anchorTurnId,
    fetchCanonical,
    maxPages = 12
  ) {
    if (threadTurnsListResponseContainsAnchor(response, anchorTurnId)) {
      return response;
    }
    const firstResult = response?.result;
    const turnsKey = findTurnsListResultKey(firstResult);
    if (!turnsKey) {
      return null;
    }

    let lastResult = firstResult;
    let combinedTurns = [...firstResult[turnsKey]];
    let cursor = readTurnsListNextCursor(firstResult);
    const seenCursors = new Set();
    for (let pageIndex = 0; pageIndex < maxPages && hasRelayCursor(cursor); pageIndex += 1) {
      const cursorKey = JSON.stringify(cursor);
      if (seenCursors.has(cursorKey)) {
        break;
      }
      seenCursors.add(cursorKey);
      const nextRequest = {
        ...canonicalRequest,
        params: buildAdaptiveTurnsListPageParams(
          canonicalRequest.params,
          RELAY_TURNS_LIST_SAFE_RETRY_LIMIT,
          cursor
        ),
      };
      const nextResponse = await awaitCanonicalOutcome(
        settleThreadTurnsListCanonicalOutcome(fetchCanonical(nextRequest))
      );
      const nextResult = nextResponse?.result;
      const nextTurnsKey = findTurnsListResultKey(nextResult);
      if (!nextTurnsKey) {
        break;
      }
      for (const turn of nextResult[nextTurnsKey]) {
        const turnId = turnListTurnIdentifier(turn);
        if (!turnId || !combinedTurns.some((existing) => turnListTurnIdentifier(existing) === turnId)) {
          combinedTurns.push(turn);
        }
      }
      lastResult = nextResult;
      const combinedResponse = buildSafeTurnsListResponse(
        canonicalRequest.id,
        firstResult,
        lastResult,
        turnsKey,
        combinedTurns
      );
      if (threadTurnsListResponseContainsAnchor(combinedResponse, anchorTurnId)) {
        // The cursor belongs after every turn through the anchor. Keep that
        // complete boundary intact, compacting items if needed; never slice
        // turns and accidentally make the omitted range unreachable.
        return buildCompactedCompleteTurnsListResponse({
          requestId: canonicalRequest.id,
          firstResult,
          lastResult,
          turnsKey,
          turns: combinedTurns,
          sanitizeForRelay,
          sanitizeContext: buildThreadTurnsListRelaySanitizeContext(canonicalRequest),
          payloadSoftLimitBytes,
        });
      }
      const nextCursor = readTurnsListNextCursor(nextResult);
      if (nextResult[nextTurnsKey].length === 0 || !hasRelayCursor(nextCursor)) {
        break;
      }
      cursor = nextCursor;
    }
    return null;
  }

  async function resolveCanonicalRequest(request, fetchCanonical, existingEntry = null, {
    alignToHandoffAnchor = false,
    validateHandoffAnchor = false,
    handoffAnchorTurnId = "",
  } = {}) {
    const canonicalRequest = canonicalThreadTurnsListRequest(request);
    let entry = existingEntry;
    let response = null;
    const anchorTurnId = entry?.anchorTurnId || handoffAnchorTurnId;
    const canMatchCanonicalAnchor = anchorTurnId
      && !isSyntheticJsonlHistoryTurnId(anchorTurnId);
    if (entry) {
      const observedOutcomePromise = entry.canonicalOutcomePromise;
      const firstOutcome = await observedOutcomePromise;
      const firstResponseIsUsable = firstOutcome.ok
        && !isEmptyTurnsListResponse(firstOutcome.response);
      if (firstResponseIsUsable) {
        response = firstOutcome.response;
      } else {
        if (entry.canonicalOutcomePromise === observedOutcomePromise) {
          entry.canonicalOutcomePromise = settleThreadTurnsListCanonicalOutcome(
            fetchCanonical(canonicalRequest)
          );
          entry.createdAt = now();
        }
      }
    }

    response = response || await awaitCanonicalOutcome(
      entry?.canonicalOutcomePromise
        || settleThreadTurnsListCanonicalOutcome(fetchCanonical(canonicalRequest))
    );
    if (entry?.hadNonEmptyJsonl && isEmptyTurnsListResponse(response)) {
      throw new Error("Canonical thread history was empty after a non-empty JSONL first page.");
    }
    if (validateHandoffAnchor
        && canMatchCanonicalAnchor
        && !threadTurnsListResponseContainsAnchor(response, anchorTurnId)) {
      response = await extendCanonicalResponseThroughAnchor(
        response,
        canonicalRequest,
        anchorTurnId,
        fetchCanonical
      );
      if (!response) {
        throw new Error("Canonical history does not contain the JSONL handoff anchor yet.");
      }
    }
    const rebound = rebindThreadTurnsListResponseId(response, request.id);
    if (!alignToHandoffAnchor || !canMatchCanonicalAnchor) {
      return rebound;
    }
    const aligned = alignThreadTurnsListResponseToAnchor(rebound, anchorTurnId);
    if (!aligned) {
      throw new Error("Canonical history no longer contains the JSONL handoff anchor.");
    }
    return aligned;
  }

  async function resolve(request, { fetchCanonical, readJsonl }) {
    const params = request?.params || {};
    const cursor = params.cursor;
    const handoffDescriptor = threadTurnsListHandoffDescriptor(cursor);
    const isHandoffRequest = cursor === JSONL_OLDER_HANDOFF_CURSOR
      || Boolean(handoffDescriptor);
    const requiresCanonical = params.remodexRequireCanonical === true;
    const hasOrdinaryCursor = hasRelayCursor(cursor) && !isHandoffRequest;

    if (hasOrdinaryCursor) {
      return {
        source: "canonical",
        response: await resolveCanonicalRequest(request, fetchCanonical),
        usesJsonl: false,
      };
    }

    if (isHandoffRequest || requiresCanonical) {
      const handoffEntry = readHandoffEntry(request);
      const response = await resolveCanonicalRequest(request, fetchCanonical, handoffEntry, {
        alignToHandoffAnchor: isHandoffRequest,
        validateHandoffAnchor: true,
        handoffAnchorTurnId: handoffDescriptor?.anchorTurnId || "",
      });
      consumeHandoff(handoffEntry);
      return {
        source: "canonical",
        response,
        usesJsonl: false,
      };
    }

    const canonicalRequest = canonicalThreadTurnsListRequest(request);
    const threadId = threadIdFromRequestParams(params);
    const canonicalFirstPageCacheKey = canonicalThreadTurnsListRequestShapeKey(canonicalRequest);
    const canonicalOutcomePromise = canonicalFirstPageOutcome(
      canonicalFirstPageCacheKey,
      canonicalRequest,
      fetchCanonical
    );
    let timeoutId = null;
    const deadline = new Promise((resolveDeadline) => {
      timeoutId = setTimeoutImpl(() => resolveDeadline({ deadline: true }), waitMs);
    });
    const first = await Promise.race([canonicalOutcomePromise, deadline]);
    if (timeoutId != null) {
      clearTimeoutImpl(timeoutId);
    }

    if (first?.ok && !isEmptyTurnsListResponse(first.response)) {
      forgetCanonicalFirstPage(canonicalFirstPageCacheKey, canonicalOutcomePromise);
      return {
        source: "canonical",
        response: rebindThreadTurnsListResponseId(first.response, request.id),
        usesJsonl: false,
      };
    }

    // Deadline hit, canonical error, or an empty canonical page: only now pay
    // for the synchronous rollout read, so a fast canonical response never
    // blocks behind it and never delays itself.
    let jsonlFallback = null;
    try {
      jsonlFallback = await readJsonl(request);
    } catch {
      jsonlFallback = null;
    }
    // A rollout tail is a useful emergency baseline only when it contains a
    // whole turn package. Never let a bare tail (for example a file-change or
    // final assistant fragment) win the race with canonical history: iOS would
    // render it as a complete conversation and then merge the real opener in
    // later, which is exactly how orphan cards and duplicate rows appeared.
    if (jsonlFallback?.response && !isCoherentJsonlFirstPageResponse(jsonlFallback.response)) {
      jsonlFallback = null;
    }
    if (!jsonlFallback?.response) {
      const response = await awaitCanonicalOutcome(canonicalOutcomePromise);
      forgetCanonicalFirstPage(canonicalFirstPageCacheKey, canonicalOutcomePromise);
      return {
        source: "canonical",
        response: rebindThreadTurnsListResponseId(response, request.id),
        usesJsonl: false,
      };
    }

    const token = rememberHandoff(threadId, canonicalOutcomePromise, jsonlFallback);
    return {
      source: "jsonl",
      response: buildJsonlCanonicalHandoffResponse(
        jsonlFallback.response,
        request.id,
        token,
        firstTurnsListTurnId(jsonlFallback.response)
      ),
      usesJsonl: true,
    };
  }

  return { resolve };
}

function settleThreadTurnsListCanonicalOutcome(promise) {
  return Promise.resolve(promise).then(
    (response) => ({ ok: true, response }),
    (error) => ({ ok: false, error })
  );
}

function threadTurnsListHandoffDescriptor(cursor) {
  if (typeof cursor !== "string" || !cursor.startsWith(JSONL_CANONICAL_HANDOFF_CURSOR_PREFIX)) {
    return null;
  }
  const raw = cursor.slice(JSONL_CANONICAL_HANDOFF_CURSOR_PREFIX.length);
  const separatorIndex = raw.lastIndexOf(":");
  if (separatorIndex < 0) {
    return raw ? { anchorTurnId: "", token: raw } : null;
  }
  const token = raw.slice(separatorIndex + 1);
  if (!token) {
    return null;
  }
  let anchorTurnId = "";
  try {
    anchorTurnId = decodeURIComponent(raw.slice(0, separatorIndex));
  } catch {
    return null;
  }
  return { anchorTurnId, token };
}

// The bounded canonical page can read a busy mirrored run as closed for a
// beat, which used to flap the phone's running state. When the rollout mirror
// is actively tailing a real turn, ride its id along on the turn-state probe
// as an advisory field; history pages stay untouched.
function annotateTurnStateProbeWithMirrorActiveTurn(request, response, getMirrorActiveTurnId) {
  if (!isThreadTurnStateProbeRequest(request)) {
    return response;
  }
  const params = request?.params || {};
  const threadId = normalizeNonEmptyString(params.threadId)
    || normalizeNonEmptyString(params.thread_id);
  const mirrorActiveTurnId = threadId ? getMirrorActiveTurnId?.(threadId) : null;
  const result = response?.result;
  if (!mirrorActiveTurnId || !result || typeof result !== "object" || Array.isArray(result)) {
    return response;
  }
  // Page responses can come from the fast-page cache: never mutate a shared
  // object, or the annotation would outlive the mirror on later replays.
  return {
    ...response,
    result: {
      ...result,
      remodexMirrorActiveTurnId: mirrorActiveTurnId,
    },
  };
}

function canonicalThreadTurnsListRequest(request) {
  const params = { ...(request?.params || {}) };
  params.itemsView ??= params.remodexTurnStateOnly === true ? "summary" : "full";
  delete params.remodexRequireCanonical;
  delete params.remodexTurnStateOnly;
  if (params.cursor === JSONL_OLDER_HANDOFF_CURSOR || threadTurnsListHandoffDescriptor(params.cursor)) {
    delete params.cursor;
  }
  return { ...request, params };
}

function canonicalThreadTurnsListRequestShapeKey(canonicalRequest) {
  const params = canonicalRequest?.params || {};
  return JSON.stringify(sortJsonValueForCacheKey({
    threadId: threadIdFromRequestParams(params),
    params,
  }));
}

function sortJsonValueForCacheKey(value) {
  if (Array.isArray(value)) {
    return value.map(sortJsonValueForCacheKey);
  }
  if (!value || typeof value !== "object") {
    return value;
  }
  return Object.fromEntries(
    Object.keys(value)
      .sort()
      .map((key) => [key, sortJsonValueForCacheKey(value[key])])
  );
}

function rebindThreadTurnsListResponseId(response, requestId) {
  return response && typeof response === "object"
    ? { ...response, id: requestId }
    : response;
}

function buildJsonlCanonicalHandoffResponse(response, requestId, token, anchorTurnId = "") {
  const result = response?.result;
  if (!result || typeof result !== "object" || Array.isArray(result)) {
    return response;
  }
  return {
    ...response,
    id: requestId,
    result: {
      ...result,
      nextCursor: `${JSONL_CANONICAL_HANDOFF_CURSOR_PREFIX}${encodeURIComponent(anchorTurnId)}:${token}`,
      remodexJsonlFallback: true,
      remodexCanonicalHandoff: true,
    },
  };
}

function firstTurnsListTurnId(response) {
  const result = response?.result;
  const turnsKey = findTurnsListResultKey(result);
  return turnsKey ? turnListTurnIdentifier(result[turnsKey]?.[0]) : "";
}

function isCoherentJsonlFirstPageResponse(response) {
  const result = response?.result;
  const turnsKey = findTurnsListResultKey(result);
  const turns = turnsKey ? result[turnsKey] : null;
  if (!Array.isArray(turns) || turns.length === 0) {
    return false;
  }
  // A running turn must contain its materialized user opener. Otherwise an
  // orphan file card or assistant tail can win the fast-page race and later
  // be mistaken for a complete conversation. Explicit terminal turns are
  // allowed without a user item because older compacted/system turns can be
  // legitimately item-only.
  const newestTurn = turns[0];
  const items = Array.isArray(newestTurn?.items) ? newestTurn.items : null;
  if (!items) {
    return false;
  }
  if (items.length === 0) {
    return false;
  }
  const status = String(newestTurn?.status || "").replace(/[_-]/g, "").toLowerCase();
  const isExplicitTerminal = new Set(["completed", "failed", "aborted", "cancelled", "canceled", "interrupted"])
    .has(status);
  if (isExplicitTerminal) {
    return true;
  }
  return items.some((item) => {
    const role = String(item?.role || "").toLowerCase();
    const type = String(item?.type || "").replace(/[_-]/g, "").toLowerCase();
    return role === "user" || type === "usermessage";
  });
}

function threadTurnsListResponseContainsAnchor(response, anchorTurnId) {
  const result = response?.result;
  const turnsKey = findTurnsListResultKey(result);
  return Boolean(turnsKey) && result[turnsKey].some((turn) => (
    turnListTurnIdentifier(turn) === anchorTurnId
  ));
}

function alignThreadTurnsListResponseToAnchor(response, anchorTurnId) {
  const result = response?.result;
  const turnsKey = findTurnsListResultKey(result);
  if (!turnsKey) {
    return null;
  }
  const anchorIndex = result[turnsKey].findIndex((turn) => (
    turnListTurnIdentifier(turn) === anchorTurnId
  ));
  if (anchorIndex < 0) {
    return null;
  }
  if (anchorIndex === 0) {
    return response;
  }
  return {
    ...response,
    result: {
      ...result,
      [turnsKey]: result[turnsKey].slice(anchorIndex),
    },
  };
}

function parseAdaptiveThreadTurnsListRequest(rawMessage) {
  const parsed = parseBridgeJSON(rawMessage);
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return null;
  }

  if (parsed.method !== "thread/turns/list") {
    return null;
  }

  if (parsed.id == null) {
    return null;
  }

  const params = parsed.params;
  if (!params || typeof params !== "object" || Array.isArray(params)) {
    return null;
  }

  if (!Number.isInteger(params.limit) || params.limit <= 0) {
    return null;
  }

  return parsed;
}

function threadIdFromRequestParams(params) {
  return normalizeNonEmptyString(params?.threadId)
    || normalizeNonEmptyString(params?.thread_id)
    || normalizeNonEmptyString(params?.id)
    || "";
}

function buildThreadTurnsListRelaySanitizeContext(request, {
  skipJsonlArtifactAugmentation = false,
} = {}) {
  return {
    threadId: threadIdFromRequestParams(request?.params || {}),
    skipJsonlArtifactAugmentation,
  };
}

async function fetchAdaptiveThreadTurnsListForRelay(request, {
  fetchPage,
  now = Date.now,
  targetBudgetMs = RELAY_TURNS_LIST_TARGET_BUDGET_MS,
  budgetReserveMs = RELAY_TURNS_LIST_BUDGET_RESERVE_MS,
  rawPageSoftLimitBytes = RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES,
  payloadSoftLimitBytes = RELAY_THREAD_PAYLOAD_SOFT_LIMIT_BYTES,
  sanitizeForRelay = sanitizeThreadHistoryImagesForRelay,
} = {}) {
  if (typeof fetchPage !== "function") {
    throw new Error("fetchPage is required for adaptive turns-list pagination.");
  }

  const params = request?.params;
  const maximumLimit = hasRelayCursor(params?.cursor)
    ? RELAY_TURNS_LIST_MAX_OLDER_LIMIT
    : RELAY_TURNS_LIST_MAX_INITIAL_LIMIT;
  const requestedLimit = Number.isInteger(params?.limit) && params.limit > 0
    ? Math.min(params.limit, maximumLimit)
    : 1;
  const sanitizeContext = buildThreadTurnsListRelaySanitizeContext(request, {
    skipJsonlArtifactAugmentation: true,
  });
  const startedAt = now();
  let nextCursor = params?.cursor;
  let turnsKey = null;
  let firstResult = null;
  let lastResult = null;
  let combinedTurns = [];
  let response = null;

  while (combinedTurns.length < requestedLimit) {
    const remaining = requestedLimit - combinedTurns.length;
    const pageLimit = selectAdaptiveTurnsListBatchLimit(combinedTurns.length, remaining);
    const pageParams = buildAdaptiveTurnsListPageParams(params, pageLimit, nextCursor);
    const responseBeforePage = response;
    let page;

    try {
      page = await fetchMeasuredAdaptiveTurnsListPage(fetchPage, pageParams, now);
    } catch (error) {
      if (response) {
        return response;
      }
      return await fetchSafeThreadTurnsListFallback(request, {
        fetchPage,
        now,
        sanitizeForRelay,
        sanitizeContext,
        payloadSoftLimitBytes,
      });
    }

    const pageResult = unwrapAppServerPayloadResult(page.result);
    const pageTurnsKey = findTurnsListResultKey(pageResult);
    if (!pageTurnsKey) {
      if (!response) {
        return await fetchSafeThreadTurnsListFallback(request, {
          fetchPage,
          now,
          sanitizeForRelay,
          sanitizeContext,
          payloadSoftLimitBytes,
        });
      }
      return response;
    }

    if (!turnsKey) {
      turnsKey = pageTurnsKey;
    }
    if (!firstResult) {
      firstResult = pageResult;
    }
    lastResult = pageResult;

    const pageTurns = pageResult[pageTurnsKey];
    combinedTurns = combinedTurns.concat(pageTurns);
    response = buildSafeTurnsListResponse(request.id, firstResult, lastResult, turnsKey, combinedTurns);

    if (measureSanitizedTurnsListResponseBytes(response, sanitizeForRelay, sanitizeContext) >= payloadSoftLimitBytes) {
      if (responseBeforePage) {
        // The server cursor belongs after the entire oversized batch. Return
        // the previous complete cursor boundary instead of slicing turns out
        // of this batch and making them unreachable.
        response = responseBeforePage;
        break;
      }
      if (pageTurns.length > pageLimit) {
        const completeResponse = buildCompactedCompleteTurnsListResponse({
          requestId: request.id,
          firstResult,
          lastResult,
          turnsKey,
          turns: pageTurns,
          sanitizeForRelay,
          sanitizeContext,
          payloadSoftLimitBytes,
        });
        if (!completeResponse) {
          throw new Error("thread/turns/list returned an oversized batch without a safe cursor boundary.");
        }
        response = completeResponse;
        break;
      }
      const boundedResponse = buildLargestSafeTurnsListResponse({
        requestId: request.id,
        firstResult,
        lastResult,
        turnsKey,
        turns: combinedTurns,
        maxTurns: RELAY_TURNS_LIST_SAFE_RETRY_LIMIT,
        sanitizeForRelay,
        sanitizeContext,
        payloadSoftLimitBytes,
      });
      if (!boundedResponse) {
        throw new Error("The newest chat turn is too large to relay safely.");
      }
      response = boundedResponse;
      break;
    }

    nextCursor = readTurnsListNextCursor(pageResult);
    if (combinedTurns.length >= requestedLimit || !hasRelayCursor(nextCursor) || pageTurns.length === 0) {
      break;
    }

    const rawPageBytes = jsonByteLength(pageResult);
    const sanitizedResponseBytes = measureSanitizedTurnsListResponseBytes(response, sanitizeForRelay, sanitizeContext);
    const elapsedMs = Math.max(0, now() - startedAt);
    const remainingBudgetMs = Math.max(0, targetBudgetMs - elapsedMs);
    if (
      rawPageBytes >= rawPageSoftLimitBytes
      || sanitizedResponseBytes >= payloadSoftLimitBytes
      || page.elapsedMs >= Math.max(0, targetBudgetMs - budgetReserveMs)
      || remainingBudgetMs <= budgetReserveMs
    ) {
      break;
    }
  }

  if (!response) {
    throw new Error("thread/turns/list completed without a relayable page.");
  }
  return response;
}

function isEmptyTurnsListResponse(response) {
  const turnsKey = findTurnsListResultKey(response?.result);
  return Boolean(turnsKey) && response.result[turnsKey].length === 0;
}

// An empty page can justify discovery; the canonical fast path only uses known rollout paths.
function resolveJsonlTurnsListRolloutPathForFallback({
  threadId,
  responseIsEmpty,
  readCachedPath,
  findAndCachePath,
}) {
  if (!threadId) return "";
  return responseIsEmpty ? findAndCachePath?.(threadId) || "" : readCachedPath?.(threadId) || "";
}

function maybeMergeLatestJsonlTurnIntoTurnsListResponse(request, response, jsonlResult) {
  const responseResult = response?.result;
  const responseTurnsKey = findTurnsListResultKey(responseResult);
  const jsonlTurnsKey = findTurnsListResultKey(jsonlResult);
  if (!responseTurnsKey || !jsonlTurnsKey) {
    return null;
  }

  const responseTurns = responseResult[responseTurnsKey];
  const jsonlTurn = jsonlResult[jsonlTurnsKey]?.[0];
  const jsonlTurnId = turnListTurnIdentifier(jsonlTurn);
  if (!jsonlTurnId || responseTurns.some((turn) => turnListTurnIdentifier(turn) === jsonlTurnId)) {
    return null;
  }

  if (!shouldMergeLatestJsonlTurn(jsonlTurn)) {
    return null;
  }

  const threadId = normalizeNonEmptyString(request.params?.threadId || request.params?.thread_id);
  const jsonlThreadId = normalizeNonEmptyString(jsonlTurn.threadId || jsonlTurn.thread_id);
  if (threadId && jsonlThreadId && threadId !== jsonlThreadId) {
    return null;
  }
  const jsonlCreatedAt = threadListTimestamp(jsonlTurn.startedAt ?? jsonlTurn.started_at ?? jsonlTurn.createdAt ?? jsonlTurn.created_at);
  if (jsonlCreatedAt && responseTurns.some((turn) => (
    threadListTimestamp(turn.startedAt ?? turn.started_at ?? turn.createdAt ?? turn.created_at) >= jsonlCreatedAt
  ))) {
    return null;
  }

  // Keep the canonical page intact. Slicing this back to the requested limit
  // can retain the newer JSONL turn while dropping the canonical cursor anchor,
  // making that canonical turn permanently unreachable.
  const mergedTurns = [jsonlTurn, ...responseTurns];
  return {
    id: request.id,
    result: {
      ...responseResult,
      [responseTurnsKey]: mergedTurns,
      // The cursor still belongs to the complete canonical page. Marking it
      // provisional would cause iOS to ignore that cursor and force a rebase.
      remodexJsonlMergedLatest: true,
    },
  };
}

function shouldMergeLatestJsonlTurn(turn) {
  if (!turn || typeof turn !== "object") {
    return false;
  }

  const status = normalizeHistoryItemToken(turn.status);
  if (status === "running" || status === "inprogress" || status === "active") {
    return true;
  }

  const items = Array.isArray(turn.items) ? turn.items : [];
  if (items.some((item) => {
    const type = normalizeHistoryItemToken(item?.type);
    return type === "plan" || type === "filechange";
  })) {
    return true;
  }

  // A terminal rollout tail needs both sides of a real conversation turn.
  // Metadata, truncated tails, and commentary alone cannot prove a lost answer.
  return status === "completed"
    && !isSyntheticJsonlHistoryTurnId(turnListTurnIdentifier(turn))
    && items.some((item) => isUserRoleItem(item) && visibleUserPromptText(readUserItemText(item)))
    && items.some((item) => {
      const type = normalizeHistoryItemToken(item?.type);
      const role = normalizeNonEmptyString(item?.role).toLowerCase();
      const phase = normalizeHistoryItemToken(item?.phase);
      return (type === "agentmessage" || type === "assistantmessage" || (type === "message" && role === "assistant"))
        && (!phase || phase === "finalanswer")
        && Boolean(relayHistoryItemText(item));
    });
}

function turnListTurnIdentifier(turn) {
  return normalizeNonEmptyString(turn?.id)
    || normalizeNonEmptyString(turn?.turnId)
    || normalizeNonEmptyString(turn?.turn_id);
}

function isSyntheticJsonlHistoryTurnId(turnId) {
  return normalizeNonEmptyString(turnId).startsWith("turn-line-");
}

async function fetchSafeThreadTurnsListFallback(request, {
  fetchPage,
  now,
  sanitizeForRelay,
  sanitizeContext = {},
  payloadSoftLimitBytes,
}) {
  const params = request?.params;
  const requestedLimit = Number.isInteger(params?.limit) && params.limit > 0
    ? params.limit
    : RELAY_TURNS_LIST_SAFE_RETRY_LIMIT;
  const safeLimit = Math.min(requestedLimit, RELAY_TURNS_LIST_SAFE_RETRY_LIMIT);
  const safeParams = buildAdaptiveTurnsListPageParams(params, safeLimit, params?.cursor);

  const page = await fetchMeasuredAdaptiveTurnsListPage(fetchPage, safeParams, now);
  const pageResult = unwrapAppServerPayloadResult(page.result);
  const turnsKey = findTurnsListResultKey(pageResult);
  if (!turnsKey) {
    throw new Error("thread/turns/list returned no turns array.");
  }

  // If the normal pagination path returns a bad first page, retry once with a small page.
  // The retry response is intentionally minimal so Swift does not decode stale server metadata.
  const response = buildCompactedCompleteTurnsListResponse({
    requestId: request.id,
    firstResult: pageResult,
    lastResult: pageResult,
    turnsKey,
    turns: pageResult[turnsKey],
    sanitizeForRelay,
    sanitizeContext,
    payloadSoftLimitBytes,
  });
  if (response) {
    return response;
  }
  throw new Error("thread/turns/list returned a page that is too large to relay safely.");
}

async function fetchMeasuredAdaptiveTurnsListPage(fetchPage, params, now) {
  const startedAt = now();
  const result = await fetchPage(params);
  const elapsedMs = Math.max(0, now() - startedAt);
  return {
    result,
    elapsedMs,
  };
}

function selectAdaptiveTurnsListBatchLimit(fetchedTurnCount, remainingTurnCount) {
  if (fetchedTurnCount <= 0) {
    return Math.min(1, remainingTurnCount);
  }
  if (fetchedTurnCount <= 1) {
    return Math.min(4, remainingTurnCount);
  }
  return Math.min(RELAY_TURNS_LIST_SAFE_RETRY_LIMIT, remainingTurnCount);
}

function buildAdaptiveTurnsListPageParams(baseParams, limit, cursor) {
  const params = {
    ...baseParams,
    limit,
  };
  if (hasRelayCursor(cursor)) {
    params.cursor = cursor;
  } else {
    delete params.cursor;
  }
  return params;
}

function findTurnsListResultKey(result) {
  if (!result || typeof result !== "object" || Array.isArray(result)) {
    return null;
  }
  return RELAY_TURNS_LIST_RESULT_KEYS.find((key) => Array.isArray(result[key])) || null;
}

function buildSafeTurnsListResponse(requestId, firstResult, lastResult, turnsKey, turns) {
  return {
    id: requestId,
    result: buildAdaptiveTurnsListResult(firstResult, lastResult, turnsKey, turns),
  };
}

function buildCompactedCompleteTurnsListResponse({
  requestId,
  firstResult,
  lastResult,
  turnsKey,
  turns,
  sanitizeForRelay,
  sanitizeContext = {},
  payloadSoftLimitBytes,
}) {
  const response = buildSafeTurnsListResponse(
    requestId,
    firstResult,
    lastResult,
    turnsKey,
    turns
  );
  if (measureSanitizedTurnsListResponseBytes(response, sanitizeForRelay, sanitizeContext) < payloadSoftLimitBytes) {
    return response;
  }

  for (const maxChars of [
    RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS,
    Math.floor(RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS / 4),
    1_000,
    0,
  ]) {
    const compacted = buildSafeTurnsListResponse(
      requestId,
      firstResult,
      lastResult,
      turnsKey,
      turns.map((turn) => compactTurnsListTurnForRelay(turn, maxChars))
    );
    compacted.result.remodexPageCompactedForRelay = true;
    if (measureSanitizedTurnsListResponseBytes(compacted, sanitizeForRelay, sanitizeContext) < payloadSoftLimitBytes) {
      return compacted;
    }
  }
  return null;
}

// Trims oversized history pages progressively: normal page -> 5 turns -> ... -> 1 turn.
function buildLargestSafeTurnsListResponse({
  requestId,
  firstResult,
  lastResult,
  turnsKey,
  turns,
  maxTurns,
  sanitizeForRelay,
  sanitizeContext = {},
  payloadSoftLimitBytes,
}) {
  const sliceLimit = Math.min(turns.length, maxTurns);
  for (let count = sliceLimit; count > 0; count -= 1) {
    const response = buildSafeTurnsListResponse(
      requestId,
      firstResult,
      lastResult,
      turnsKey,
      turns.slice(0, count)
    );
    if (measureSanitizedTurnsListResponseBytes(response, sanitizeForRelay, sanitizeContext) < payloadSoftLimitBytes) {
      return response;
    }
  }
  return buildEmergencySingleTurnResponse({
    requestId,
    lastResult,
    turnsKey,
    turn: turns[0],
    sanitizeForRelay,
    sanitizeContext,
    payloadSoftLimitBytes,
  });
}

function buildEmergencySingleTurnResponse({
  requestId,
  lastResult,
  turnsKey,
  turn,
  sanitizeForRelay,
  sanitizeContext = {},
  payloadSoftLimitBytes,
}) {
  if (!turn || typeof turn !== "object" || Array.isArray(turn)) {
    return null;
  }

  for (const maxItems of [16, 4, 1]) {
    for (const maxChars of [
      RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS,
      Math.floor(RELAY_HISTORY_TEXT_TAIL_LIMIT_CHARS / 4),
      1_000,
      0,
    ]) {
      const response = {
        id: requestId,
        result: {
          ...buildAdaptiveTurnsListResult({}, lastResult, turnsKey, [
            compactEmergencySingleTurnForRelay(turn, maxChars, maxItems),
          ]),
          remodexEmergencySingleTurnForRelay: true,
        },
      };
      if (measureSanitizedTurnsListResponseBytes(response, sanitizeForRelay, sanitizeContext) < payloadSoftLimitBytes) {
        return response;
      }
    }
  }

  return null;
}

function compactEmergencySingleTurnForRelay(turn, maxChars, maxItems) {
  const safeTurn = {};
  for (const key of [
    "id",
    "turnId",
    "turn_id",
    "threadId",
    "thread_id",
    "createdAt",
    "created_at",
    "completedAt",
    "completed_at",
    "timeZoneIdentifier",
    "timeZone",
    "timezone",
    "time_zone",
    "status",
    "role",
    "kind",
  ]) {
    const value = turn[key];
    if (typeof value === "string" || typeof value === "number" || typeof value === "boolean") {
      safeTurn[key] = value;
    }
  }

  const items = Array.isArray(turn.items) ? turn.items : [];
  safeTurn.items = selectEmergencyHistoryItemsForRelay(items, maxItems)
    .map((item) => compactHistoryItemForRelay(item, maxChars));
  safeTurn.remodexEmergencySingleTurnForRelay = true;
  safeTurn.remodexPageCompactedForRelay = true;
  return safeTurn;
}

function selectEmergencyHistoryItemsForRelay(items, maxItems) {
  if (!Array.isArray(items) || items.length <= maxItems) {
    return Array.isArray(items) ? items : [];
  }

  const selectedIndices = new Set();
  const firstUserIndex = items.findIndex((item) => isUserRoleItem(item));
  if (firstUserIndex >= 0) {
    selectedIndices.add(firstUserIndex);
  }
  for (let index = items.length - 1; index >= 0 && selectedIndices.size < maxItems; index -= 1) {
    const type = normalizeHistoryItemToken(items[index]?.type);
    if (type === "plan" || type === "filechange") {
      selectedIndices.add(index);
    }
  }
  for (let index = items.length - 1; index >= 0 && selectedIndices.size < maxItems; index -= 1) {
    selectedIndices.add(index);
  }
  return [...selectedIndices]
    .sort((left, right) => left - right)
    .map((index) => items[index]);
}

function buildAdaptiveTurnsListResult(firstResult, lastResult, turnsKey, turns) {
  const result = {};
  result[turnsKey] = turns;

  for (const key of RELAY_TURNS_LIST_PAGINATION_RESULT_KEYS) {
    const sourceResult = RELAY_TURNS_LIST_PREVIOUS_PAGINATION_RESULT_KEYS.has(key)
      ? firstResult
      : lastResult;
    if (Object.prototype.hasOwnProperty.call(sourceResult, key)) {
      result[key] = sourceResult[key];
    } else {
      delete result[key];
    }
  }

  return result;
}

function readTurnsListNextCursor(result) {
  if (!result || typeof result !== "object") {
    return undefined;
  }
  if (hasRelayCursor(result.nextCursor)) {
    return result.nextCursor;
  }
  if (hasRelayCursor(result.next_cursor)) {
    return result.next_cursor;
  }
  return undefined;
}

function hasRelayCursor(cursor) {
  return cursor !== undefined && cursor !== null && cursor !== "";
}

function jsonByteLength(value) {
  try {
    return Buffer.byteLength(JSON.stringify(value), "utf8");
  } catch {
    return Number.POSITIVE_INFINITY;
  }
}

function measureSanitizedTurnsListResponseBytes(response, sanitizeForRelay, requestContext = {}) {
  try {
    const rawResponse = JSON.stringify(response);
    const sanitizedResponse = sanitizeForRelay(rawResponse, "thread/turns/list", requestContext);
    return Buffer.byteLength(sanitizedResponse, "utf8");
  } catch {
    return Number.POSITIVE_INFINITY;
  }
}

  return {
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
  };
}

module.exports = {
  createThreadTurnsListModule,
};
