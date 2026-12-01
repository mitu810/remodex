// FILE: git-worktree-handler.js
// Purpose: Manages git worktree creation, handoff, .worktreeinclude copying, listing, and removal.
// Layer: Bridge handler helper
// Exports: createGitWorktreeHandlers

const fs = require("fs");
const os = require("os");
const path = require("path");
const { randomBytes } = require("crypto");

function createGitWorktreeHandlers({
  git,
  gitError,
  gitBranches,
  gitStatus,
  resolveRepoRoot,
  resolveLocalCheckoutRoot,
  resolveProjectRelativePath,
  resolveWorktreeChangeTransfer,
  scopedProjectChanges,
  scopedWorktreePath,
  scopedLocalCheckoutPath,
  allocateManagedWorktreePath,
  isManagedWorktreePath,
  localBranchExists,
  assertValidCreatedBranchName,
  normalizeCreatedBranchName,
  normalizeExistingPath,
  sameFilePath,
  gitPathspecArgs,
  diffPatchForUntrackedFiles,
  ensureTrailingNewline,
  normalizeWorktreeBranchRef,
  firstNonEmptyString,
  resolveBaseBranchName,
  managedWorktreesRoot,
  isExistingDirectory,
}) {
async function resolveWorktreeCreationContext(cwd, params, destinationLabel) {
  const branchResult = await gitBranches(cwd);
  const repoRoot = await resolveRepoRoot(cwd);
  const status = await gitStatus(cwd);
  const projectRelativePath = resolveProjectRelativePath(cwd, repoRoot);
  const changeScope = await scopedProjectChanges(repoRoot, projectRelativePath);
  const baseBranch = resolveBaseBranchName(params.baseBranch, branchResult.defaultBranch);
  const changeTransfer = resolveWorktreeChangeTransfer(params.changeTransfer);
  if (!baseBranch) {
    throw gitError("missing_base_branch", "Base branch is required.");
  }
  if (!(await localBranchExists(cwd, baseBranch))) {
    throw gitError(
      "missing_base_branch",
      `Base branch '${baseBranch}' is not available locally. Create or check out that branch first.`
    );
  }

  const currentBranch = typeof status.branch === "string" ? status.branch.trim() : "";
  const canCarryLocalChanges = changeScope.dirty && !!currentBranch && currentBranch === baseBranch;
  if (changeScope.dirty && changeTransfer !== "none" && !canCarryLocalChanges) {
    const currentBranchLabel = currentBranch || "the current branch";
    const transferVerb = changeTransfer === "copy" ? "copy" : "move";
    throw gitError(
      "dirty_worktree_base_mismatch",
      `Uncommitted changes can ${transferVerb} into ${destinationLabel} only from ${currentBranchLabel}. Switch the base branch to match or clean up local changes first.`
    );
  }

  return {
    branchResult,
    repoRoot,
    projectRelativePath,
    changeScope,
    baseBranch,
    changeTransfer,
    canCarryLocalChanges,
  };
}

// Shared creation core: allocates the managed path, carries local changes per
// the transfer mode, runs `git worktree add`, copies manifest files, and rolls
// everything back if any step after allocation fails. `branch` switches the
// checkout mode (`-b branch` vs `--detach`) and scopes cleanup/error mapping.
async function createWorktreeAtManagedPath(context, { branch = null, failureMessage }) {
  const { repoRoot, changeScope, baseBranch, changeTransfer, canCarryLocalChanges } = context;
  const worktreeRootPath = allocateManagedWorktreePath(repoRoot);
  let handoffStashRef = null;
  let copiedLocalChangesPatch = "";
  let didCreateWorktree = false;

  try {
    if (canCarryLocalChanges) {
      if (changeTransfer === "copy") {
        copiedLocalChangesPatch = await captureLocalChangesPatch(repoRoot, changeScope.pathspecArgs);
      } else if (changeTransfer === "move") {
        handoffStashRef = await stashChangesForWorktreeHandoff(repoRoot, changeScope.pathspecArgs);
      }
    }

    const checkoutArgs = branch ? ["-b", branch] : ["--detach"];
    await git(repoRoot, "worktree", "add", ...checkoutArgs, worktreeRootPath, baseBranch);
    didCreateWorktree = true;

    if (handoffStashRef) {
      await applyWorktreeHandoffStash(worktreeRootPath, handoffStashRef);
    }
    if (copiedLocalChangesPatch) {
      await applyCopiedLocalChangesToWorktree(worktreeRootPath, copiedLocalChangesPatch);
    }
    await copyWorktreeIncludeFiles(repoRoot, worktreeRootPath);
  } catch (err) {
    if (didCreateWorktree) {
      await cleanupManagedWorktree(repoRoot, worktreeRootPath, branch);
    } else {
      try {
        fs.rmdirSync(path.dirname(worktreeRootPath));
      } catch {
        // A partial checkout may contain files. Keep it for manual recovery.
      }
    }

    if (handoffStashRef) {
      await restoreWorktreeHandoffStash(repoRoot, handoffStashRef);
    }

    if (err.message?.includes("invalid reference")) {
      throw gitError("missing_base_branch", `Base branch '${baseBranch}' does not exist.`);
    }
    if (branch) {
      if (err.message?.includes("already exists")) {
        throw gitError("branch_exists", `Branch '${branch}' already exists.`);
      }
      if (err.message?.includes("already used by worktree") || err.message?.includes("already checked out at")) {
        throw gitError(
          "branch_in_other_worktree",
          `Branch '${branch}' is already open in another worktree.`
        );
      }
    }
    throw gitError("create_worktree_failed", err.message || failureMessage);
  }

  return {
    worktreeRootPath,
    transferredChanges: Boolean(handoffStashRef || copiedLocalChangesPatch),
  };
}

async function gitCreateWorktree(cwd, params) {
  const branch = normalizeCreatedBranchName(params.name);
  if (!branch) {
    throw gitError("missing_branch_name", "Branch name is required.");
  }
  await assertValidCreatedBranchName(cwd, branch);

  const context = await resolveWorktreeCreationContext(cwd, params, "a new worktree");
  const { branchResult, repoRoot, projectRelativePath } = context;

  const existingWorktreePath = branchResult.worktreePathByBranch[branch];
  if (existingWorktreePath) {
    if (sameFilePath(existingWorktreePath, cwd)) {
      throw gitError(
        "branch_already_open_here",
        `Branch '${branch}' is already open in this project.`
      );
    }

    // Backfill manifest files a worktree created before `.worktreeinclude`
    // existed never received; the copy skips files the worktree already has.
    const existingWorktreeRoot = await resolveRepoRoot(existingWorktreePath).catch(() => null);
    if (existingWorktreeRoot) {
      await copyWorktreeIncludeFiles(repoRoot, existingWorktreeRoot);
    }

    return {
      branch,
      worktreePath: existingWorktreePath,
      alreadyExisted: true,
    };
  }

  if (await localBranchExists(cwd, branch)) {
    throw gitError(
      "branch_exists",
      `Branch '${branch}' already exists locally. Choose another name or open that branch instead.`
    );
  }

  const { worktreeRootPath } = await createWorktreeAtManagedPath(context, {
    branch,
    failureMessage: "Failed to create worktree.",
  });

  return {
    branch,
    worktreePath: scopedWorktreePath(worktreeRootPath, projectRelativePath),
    alreadyExisted: false,
  };
}

async function gitCreateManagedWorktree(cwd, params) {
  const context = await resolveWorktreeCreationContext(cwd, params, "a managed worktree");
  const { worktreeRootPath, transferredChanges } = await createWorktreeAtManagedPath(context, {
    failureMessage: "Failed to create managed worktree.",
  });

  return {
    worktreePath: scopedWorktreePath(worktreeRootPath, context.projectRelativePath),
    alreadyExisted: false,
    baseBranch: context.baseBranch,
    headMode: "detached",
    transferredChanges,
  };
}

async function gitTransferManagedHandoff(cwd, params) {
  const targetPath = firstNonEmptyString([params.targetPath, params.targetProjectPath]);
  if (!targetPath) {
    throw gitError("missing_handoff_target", "A handoff target path is required.");
  }
  if (!isExistingDirectory(cwd)) {
    throw gitError(
      "missing_handoff_source",
      "The current handoff source is not available on this Mac."
    );
  }
  if (!isExistingDirectory(targetPath)) {
    throw gitError(
      "missing_handoff_target",
      "The destination for this handoff is not available on this Mac."
    );
  }

  const [sourceRepoRoot, sourceLocalCheckoutRoot, targetRepoRoot, targetLocalCheckoutRoot] = await Promise.all([
    resolveRepoRoot(cwd),
    resolveLocalCheckoutRoot(cwd),
    resolveRepoRoot(targetPath),
    resolveLocalCheckoutRoot(targetPath),
  ]);

  const sourceCheckoutRoot = sourceLocalCheckoutRoot || sourceRepoRoot;
  const targetCheckoutRoot = targetLocalCheckoutRoot || targetRepoRoot;
  if (!sameFilePath(sourceCheckoutRoot, targetCheckoutRoot)) {
    throw gitError(
      "handoff_target_mismatch",
      "The selected handoff destination belongs to a different checkout."
    );
  }

  if (sameFilePath(cwd, targetPath)) {
    return {
      success: true,
      targetPath: normalizeExistingPath(targetPath) ?? targetPath,
      transferredChanges: false,
    };
  }

  const sourceProjectRelativePath = resolveProjectRelativePath(cwd, sourceRepoRoot);
  const targetProjectRelativePath = resolveProjectRelativePath(targetPath, targetRepoRoot);
  const [sourceChangeScope, targetChangeScope] = await Promise.all([
    scopedProjectChanges(sourceRepoRoot, sourceProjectRelativePath),
    scopedProjectChanges(targetRepoRoot, targetProjectRelativePath),
  ]);

  if (!sourceChangeScope.dirty) {
    return {
      success: true,
      targetPath: normalizeExistingPath(targetPath) ?? targetPath,
      transferredChanges: false,
    };
  }

  if (targetChangeScope.dirty) {
    throw gitError(
      "handoff_target_dirty",
      "The handoff destination already has uncommitted changes. Clean it up before moving this thread there."
    );
  }

  const stashRef = await stashChangesForWorktreeHandoff(sourceRepoRoot, sourceChangeScope.pathspecArgs);
  if (!stashRef) {
    return {
      success: true,
      targetPath: normalizeExistingPath(targetPath) ?? targetPath,
      transferredChanges: false,
    };
  }

  try {
    await applyWorktreeHandoffStash(targetRepoRoot, stashRef, { dropAfterApply: true });
  } catch (err) {
    await rollbackFailedHandoffTransfer(targetRepoRoot, targetChangeScope.pathspecArgs);
    await restoreWorktreeHandoffStash(sourceRepoRoot, stashRef);
    throw gitError(
      "handoff_transfer_failed",
      err.userMessage || err.message || "Could not move local changes into the handoff destination."
    );
  }

  return {
    success: true,
    targetPath: normalizeExistingPath(targetPath) ?? targetPath,
    transferredChanges: true,
  };
}

async function gitRemoveWorktree(cwd, params, options = {}, verifyChatCatalog = false) {
  const worktreeRootPath = await resolveRepoRoot(cwd).catch(() => null);
  const localCheckoutRoot = await resolveLocalCheckoutRoot(cwd).catch(() => null);
  const branch = typeof params.branch === "string" ? params.branch.trim() : "";

  if (!worktreeRootPath || !localCheckoutRoot) {
    throw gitError("missing_working_directory", "Could not resolve the worktree roots for cleanup.");
  }
  if (sameFilePath(worktreeRootPath, localCheckoutRoot)) {
    throw gitError("cannot_remove_local_checkout", "Cannot remove the main local checkout.");
  }
  if (!isManagedWorktreePath(worktreeRootPath)) {
    throw gitError("unmanaged_worktree", "Only managed worktrees can be removed automatically.");
  }
  if (path.dirname(path.dirname(normalizeExistingPath(worktreeRootPath))) !== managedWorktreesRoot()) {
    throw gitError("unmanaged_worktree", "The worktree is outside the managed checkout layout.");
  }
  const registration = (await registeredWorktrees(localCheckoutRoot))
    .find((entry) => sameFilePath(entry.path, worktreeRootPath));
  if (!registration) {
    throw gitError("worktree_not_registered", "This worktree is no longer registered with Git.");
  }
  if (branch && registration.branch !== branch) {
    throw gitError("worktree_branch_mismatch", "The selected branch does not belong to this worktree.");
  }

  if (verifyChatCatalog) {
    await assertWorktreeHasNoBoundChats(worktreeRootPath, options);
  }
  await removeCleanManagedWorktree(localCheckoutRoot, worktreeRootPath);

  let removedBranch = false;
  if (branch && await localBranchExists(localCheckoutRoot, branch)) {
    try {
      // Never discard commits unique to the worktree branch.
      await git(localCheckoutRoot, "branch", "-d", branch);
      removedBranch = true;
    } catch {
      // The checkout is gone; leave an unmerged or otherwise protected branch intact.
    }
  }
  return { success: true, removedBranch };
}

async function gitListManagedWorktrees(cwd) {
  const localCheckoutRoot = await resolveLocalCheckoutRoot(cwd).catch(() => null);
  if (!localCheckoutRoot) {
    throw gitError("missing_working_directory", "Could not resolve the Local checkout for this project.");
  }
  const entries = await registeredWorktrees(localCheckoutRoot);
  const worktrees = [];
  for (const entry of entries) {
    const root = normalizeExistingPath(entry.path);
    if (!root || !isManagedWorktreePath(root)
      || path.dirname(path.dirname(root)) !== managedWorktreesRoot()) {
      continue;
    }
    worktrees.push({
      path: root,
      branch: entry.branch,
      isClean: await isWorktreeClean(root),
    });
  }
  return { worktrees };
}

// ─── Git Stash ────────────────────────────────────────────────


async function gitWorktreePathByBranch(cwd, options = {}) {
  const output = await git(cwd, "worktree", "list", "--porcelain");
  return parseWorktreePathByBranch(output, options);
}

async function stashChangesForWorktreeHandoff(cwd, pathspecArgs = []) {
  const stashLabel = `remodex-worktree-handoff-${randomBytes(6).toString("hex")}`;
  const output = await git(
    cwd,
    "stash",
    "push",
    "--include-untracked",
    "--message",
    stashLabel,
    ...pathspecArgs
  );
  if (output.includes("No local changes")) {
    return null;
  }

  const stashRef = await findStashRefByLabel(cwd, stashLabel);
  if (!stashRef) {
    throw gitError("create_worktree_failed", "Could not prepare local changes for the worktree handoff.");
  }

  return stashRef;
}

async function captureLocalChangesPatch(cwd, pathspecArgs = []) {
  const trackedPatch = await git(cwd, "diff", "--binary", "--find-renames", "HEAD", ...pathspecArgs);
  const porcelain = await git(cwd, "status", "--porcelain=v1", ...pathspecArgs);
  const untrackedPaths = porcelain
    .trim()
    .split("\n")
    .filter((line) => line.startsWith("?? "))
    .map((line) => line.substring(3).trim())
    .filter(Boolean);
  const untrackedPatch = await diffPatchForUntrackedFiles(cwd, untrackedPaths);
  return [trackedPatch, untrackedPatch]
    .filter((patch) => typeof patch === "string" && patch.trim())
    .map(ensureTrailingNewline)
    .join("\n");
}

async function findStashRefByLabel(cwd, stashLabel) {
  const output = await git(cwd, "stash", "list", "--format=%gd%x00%s");
  const records = output
    .trim()
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean);

  for (const record of records) {
    const [ref, summary] = record.split("\0");
    if (ref && summary?.includes(stashLabel)) {
      return ref.trim();
    }
  }

  return null;
}

async function applyWorktreeHandoffStash(cwd, stashRef, options = {}) {
  const dropAfterApply = options.dropAfterApply === true;
  try {
    if (dropAfterApply) {
      await git(cwd, "stash", "apply", stashRef);
      await git(cwd, "stash", "drop", stashRef);
    } else {
      await git(cwd, "stash", "pop", stashRef);
    }
  } catch (err) {
    throw gitError(
      "create_worktree_failed",
      err.message || "Could not apply local changes in the new worktree."
    );
  }
}

async function applyCopiedLocalChangesToWorktree(cwd, patch) {
  if (!patch.trim()) {
    return;
  }

  const patchFilePath = path.join(os.tmpdir(), `remodex-worktree-copy-${randomBytes(6).toString("hex")}.patch`);
  fs.writeFileSync(patchFilePath, ensureTrailingNewline(patch), "utf8");

  try {
    await git(cwd, "apply", "--binary", "--whitespace=nowarn", patchFilePath);
  } catch (err) {
    throw gitError(
      "create_worktree_failed",
      err.message || "Could not copy local changes into the new worktree."
    );
  } finally {
    fs.rmSync(patchFilePath, { force: true });
  }
}

async function restoreWorktreeHandoffStash(cwd, stashRef) {
  try {
    await git(cwd, "stash", "pop", stashRef);
  } catch {
    // Best effort: if restore fails we prefer surfacing the original worktree error without masking it.
  }
}

async function rollbackFailedHandoffTransfer(cwd, pathspecArgs = []) {
  if (pathspecArgs.length > 0) {
    try {
      await git(cwd, "restore", "--source=HEAD", "--staged", "--worktree", ...pathspecArgs);
    } catch {
      // Best effort: leave the original transfer error as the primary failure.
    }

    try {
      await git(cwd, "clean", "-fd", ...pathspecArgs);
    } catch {
      // Best effort: leave the original transfer error as the primary failure.
    }
    return;
  }

  try {
    await git(cwd, "reset", "--hard", "HEAD");
  } catch {
    // Best effort: leave the original transfer error as the primary failure.
  }

  try {
    await git(cwd, "clean", "-fd");
  } catch {
    // Best effort: leave the original transfer error as the primary failure.
  }
}

// Mirrors Codex Desktop's `.worktreeinclude`: files Git leaves behind (like an
// ignored `.env`) listed in a repository-root manifest are copied into worktrees.
// Best effort by design — a stale manifest entry must never fail creation.
const WORKTREE_INCLUDE_FILE = ".worktreeinclude";
const WORKTREE_INCLUDE_MAX_FILES = 512;

async function copyWorktreeIncludeFiles(repoRoot, worktreeRootPath) {
  const manifestPath = path.join(repoRoot, WORKTREE_INCLUDE_FILE);
  if (!fs.existsSync(manifestPath)) {
    return;
  }

  const relativePaths = await listWorktreeIncludePaths(repoRoot, manifestPath);
  if (relativePaths.length === 0) {
    return;
  }

  const canonicalWorktreeRoot = await fs.promises.realpath(worktreeRootPath).catch(() => null);
  if (!canonicalWorktreeRoot) {
    return;
  }

  for (const relativePath of relativePaths) {
    const sourcePath = path.resolve(repoRoot, relativePath);
    const destinationPath = path.resolve(worktreeRootPath, relativePath);
    // `ls-files` output is repo-relative, but keep both sides pinned to their
    // roots so a hostile manifest entry cannot escape either tree.
    if (!isPathContainedIn(sourcePath, repoRoot) || !isPathContainedIn(destinationPath, worktreeRootPath)) {
      continue;
    }
    await copyWorktreeIncludeEntry(sourcePath, destinationPath, canonicalWorktreeRoot);
  }
}

// Resolves the manifest to repo-relative untracked paths. The manifest uses
// gitignore syntax, so let git itself do the matching: `--others -i
// --exclude-from` lists every untracked file (ignored or not) that the
// manifest patterns select, with full gitignore semantics — nested `.env`
// matches, anchored `/foo` and `!negations` behave as documented, and a
// malformed line cannot abort the listing the way a bad pathspec would.
async function listWorktreeIncludePaths(repoRoot, manifestPath) {
  let listing = "";
  try {
    listing = await git(
      repoRoot,
      "ls-files",
      "--others",
      "-i",
      "-z",
      `--exclude-from=${manifestPath}`
    );
  } catch (err) {
    console.error(`[remodex] .worktreeinclude listing failed: ${err.message}`);
    return [];
  }

  const relativePaths = listing.split("\0").filter(Boolean);
  if (relativePaths.length > WORKTREE_INCLUDE_MAX_FILES) {
    console.error(
      `[remodex] .worktreeinclude matched ${relativePaths.length} files; copying only the first ${WORKTREE_INCLUDE_MAX_FILES}. Narrow the manifest patterns.`
    );
    relativePaths.length = WORKTREE_INCLUDE_MAX_FILES;
  }
  return relativePaths;
}

// Copies one manifest match into the worktree, skipping anything unsafe or
// already present rather than failing the surrounding creation flow.
async function copyWorktreeIncludeEntry(sourcePath, destinationPath, canonicalWorktreeRoot) {
  try {
    // Regular files only: copying through a symlinked source would smuggle
    // out-of-repo content (e.g. `.env -> ~/.ssh/key`) into every worktree.
    const sourceStats = await fs.promises.lstat(sourcePath);
    if (!sourceStats.isFile()) {
      return;
    }
    const destinationDirectory = path.dirname(destinationPath);
    await fs.promises.mkdir(destinationDirectory, { recursive: true });
    // Re-check containment on the real path: a checked-out symlinked parent
    // directory would otherwise let the copy write outside the worktree.
    const canonicalDestinationDirectory = await fs.promises.realpath(destinationDirectory);
    if (!isPathContainedIn(canonicalDestinationDirectory, canonicalWorktreeRoot)) {
      return;
    }
    // COPYFILE_EXCL keeps existing files intact: change transfer may already
    // have carried a dirty copy, and reused worktrees keep their own state.
    await fs.promises.copyFile(
      sourcePath,
      path.join(canonicalDestinationDirectory, path.basename(destinationPath)),
      fs.constants.COPYFILE_EXCL
    );
  } catch {
    // Skip unreadable or already-present entries; the worktree stays usable.
  }
}

function isPathContainedIn(candidatePath, rootPath) {
  return candidatePath === rootPath || candidatePath.startsWith(rootPath + path.sep);
}

async function cleanupManagedWorktree(repoRoot, worktreeRootPath, branchName = null) {
  try {
    await removeCleanManagedWorktree(repoRoot, worktreeRootPath);
  } catch {
    // A failed creation can leave copied or generated files behind. Preserve
    // them and the Git registration for manual recovery instead of forcing a
    // recursive delete.
    return;
  }

  if (branchName) {
    try {
      await git(repoRoot, "branch", "-d", branchName);
    } catch {
      // Keep branches with commits not merged into Local.
    }
  }
}

function parseRegisteredWorktrees(output) {
  return String(output || "").split("\0\0").flatMap((record) => {
    const fields = record.split("\0");
    const location = fields.find((field) => field.startsWith("worktree "))?.slice(9);
    if (!location) return [];
    const branch = fields.find((field) => field.startsWith("branch refs/heads/"))?.slice(18) || null;
    return [{ path: location, branch }];
  });
}

async function registeredWorktrees(localCheckoutRoot) {
  return parseRegisteredWorktrees(await git(localCheckoutRoot, "worktree", "list", "--porcelain", "-z"));
}

async function isWorktreeClean(worktreeRootPath) {
  // `--ignored=matching` includes copied .worktreeinclude files and generated
  // data that Git's ordinary porcelain status hides.
  const status = await git(
    worktreeRootPath,
    "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching"
  );
  return status.length === 0;
}

async function removeCleanManagedWorktree(localCheckoutRoot, worktreeRootPath) {
  const registered = await registeredWorktrees(localCheckoutRoot);
  if (!registered.some((entry) => sameFilePath(entry.path, worktreeRootPath))) {
    throw gitError("worktree_not_registered", "This worktree is no longer registered with Git.");
  }
  if (!(await isWorktreeClean(worktreeRootPath))) {
    throw gitError(
      "worktree_not_clean",
      "This worktree still contains changes, untracked files, or ignored files. Move or remove those files manually before cleanup."
    );
  }
  try {
    await git(localCheckoutRoot, "worktree", "remove", worktreeRootPath);
  } catch (error) {
    throw gitError("worktree_cleanup_failed", error.message || "Git could not remove this worktree.");
  }
  // Only remove the empty allocation directory; never recursively delete a
  // directory that acquired files after the Git operation.
  try {
    fs.rmdirSync(path.dirname(worktreeRootPath));
  } catch (error) {
    if (error.code !== "ENOTEMPTY" && error.code !== "EEXIST" && error.code !== "ENOENT") {
      throw gitError("worktree_cleanup_failed", "Git removed the worktree but could not remove its empty wrapper directory.");
    }
  }
}

function catalogRows(result) {
  const rows = result?.data ?? result?.items ?? result?.threads;
  if (!Array.isArray(rows)) {
    throw gitError("worktree_usage_unknown", "Could not verify which chats use this worktree.");
  }
  return rows;
}

function catalogCursor(result) {
  const cursor = result?.nextCursor ?? result?.next_cursor ?? null;
  if (cursor === null || cursor === "") return null;
  if (typeof cursor === "string" || (typeof cursor === "object" && !Array.isArray(cursor))) {
    return cursor;
  }
  throw gitError("worktree_usage_unknown", "The chat catalog returned an unreadable continuation cursor.");
}

async function codexThreadCatalog(sendCodexRequest, archived, useStateDbOnly) {
  const rows = [];
  const cursors = new Set();
  let cursor = null;
  let pageCount = 0;
  do {
    const result = await sendCodexRequest("thread/list", {
      archived,
      sourceKinds: ["cli", "vscode", "appServer", "exec", "unknown"],
      useStateDbOnly,
      modelProviders: [],
      sortKey: "updated_at",
      limit: 1000,
      cursor,
    });
    rows.push(...catalogRows(result));
    cursor = catalogCursor(result);
    const cursorKey = cursor === null ? null : JSON.stringify(cursor);
    if (cursorKey && cursors.has(cursorKey)) {
      throw gitError("worktree_usage_unknown", "The chat catalog repeated a page while checking worktree use.");
    }
    if (cursorKey) cursors.add(cursorKey);
    pageCount += 1;
    if (cursor && pageCount >= 1000) {
      throw gitError("worktree_usage_unknown", "The chat catalog is too large to verify safely.");
    }
  } while (cursor);
  return rows;
}

function catalogRowDirectory(row) {
  if (!row || typeof row !== "object") return null;
  return firstNonEmptyString([
    row.directory,
    row.cwd,
    row.current_working_directory,
    row.working_directory,
    row.projectPath,
    row.project_path,
    row.metadata?.directory,
    row.metadata?.cwd,
    row.metadata?.projectPath,
    row.metadata?.project_path,
  ]);
}

async function assertWorktreeHasNoBoundChats(worktreeRootPath, { sendCodexRequest, listOpenCodeSessions } = {}) {
  if (typeof sendCodexRequest !== "function" || typeof listOpenCodeSessions !== "function") {
    throw gitError("worktree_usage_unknown", "Could not verify which chats use this worktree.");
  }
  let rows;
  try {
    const [activeDb, archivedDb, activeRollouts, archivedRollouts, openCode] = await Promise.all([
      codexThreadCatalog(sendCodexRequest, false, true),
      codexThreadCatalog(sendCodexRequest, true, true),
      codexThreadCatalog(sendCodexRequest, false, false),
      codexThreadCatalog(sendCodexRequest, true, false),
      listOpenCodeSessions(),
    ]);
    if (!Array.isArray(openCode)) {
      throw new Error("OpenCode session catalog is incomplete");
    }
    rows = { codex: [...activeDb, ...archivedDb, ...activeRollouts, ...archivedRollouts], openCode };
  } catch (error) {
    if (error.errorCode === "worktree_usage_unknown") throw error;
    throw gitError("worktree_usage_unknown", "Could not verify which chats use this worktree. Try again when both runtimes are available.");
  }
  for (const row of rows.openCode) {
    const directory = catalogRowDirectory(row);
    if (!directory) {
      throw gitError("worktree_usage_unknown", "A chat has no known folder, so this worktree cannot be removed safely.");
    }
    const normalizedDirectory = normalizeExistingPath(directory);
    if (normalizedDirectory && isPathContainedIn(normalizedDirectory, worktreeRootPath)) {
      throw gitError("worktree_in_use", "Another chat still uses this worktree. Move or archive its contents before removing the checkout.");
    }
  }
  const verifiedCodexThreads = new Set();
  for (const row of rows.codex) {
    let directory = catalogRowDirectory(row);
    if (!directory) {
      const threadId = firstNonEmptyString([row?.id, row?.threadId]);
      if (!threadId) {
        throw gitError("worktree_usage_unknown", "A chat has no identifiable folder, so this worktree cannot be removed safely.");
      }
      if (verifiedCodexThreads.has(threadId)) continue;
      let detail;
      try {
        detail = (await sendCodexRequest("thread/read", { threadId, includeTurns: false }))?.thread;
      } catch {
        throw gitError("worktree_usage_unknown", "Could not verify a chat's folder before removing this worktree.");
      }
      directory = catalogRowDirectory(detail);
      if (!directory && !(detail && Object.hasOwn(detail, "cwd") && detail.cwd === null)) {
        throw gitError("worktree_usage_unknown", "A chat has no known folder, so this worktree cannot be removed safely.");
      }
      verifiedCodexThreads.add(threadId);
    }
    const normalizedDirectory = directory ? normalizeExistingPath(directory) : null;
    if (normalizedDirectory && isPathContainedIn(normalizedDirectory, worktreeRootPath)) {
      throw gitError("worktree_in_use", "Another chat still uses this worktree. Move its chat to Local before removing the checkout.");
    }
  }
}

function parseWorktreePathByBranch(output, options = {}) {
  const worktreePathByBranch = {};
  const records = typeof output === "string" ? output.split("\n\n") : [];
  const projectRelativePath = typeof options.projectRelativePath === "string"
    ? options.projectRelativePath
    : "";

  for (const record of records) {
    const lines = record
      .split("\n")
      .map((line) => line.trim())
      .filter(Boolean);

    if (!lines.length) {
      continue;
    }

    const worktreeLine = lines.find((line) => line.startsWith("worktree "));
    const branchLine = lines.find((line) => line.startsWith("branch "));
    const worktreePath = worktreeLine?.slice("worktree ".length).trim();
    const branchName = normalizeWorktreeBranchRef(branchLine?.slice("branch ".length).trim());

    if (!worktreePath || !branchName) {
      continue;
    }

    worktreePathByBranch[branchName] = scopedWorktreePath(worktreePath, projectRelativePath);
  }

  return worktreePathByBranch;
}

  return {
    gitCreateWorktree,
    gitCreateManagedWorktree,
    gitTransferManagedHandoff,
    gitRemoveWorktree,
    gitListManagedWorktrees,
    gitWorktreePathByBranch,
    parseWorktreePathByBranch,
    stashChangesForWorktreeHandoff,
    applyWorktreeHandoffStash,
    applyCopiedLocalChangesToWorktree,
    restoreWorktreeHandoffStash,
    rollbackFailedHandoffTransfer,
    copyWorktreeIncludeFiles,
    cleanupManagedWorktree,
    registeredWorktrees,
  };
}

module.exports = {
  createGitWorktreeHandlers,
};
