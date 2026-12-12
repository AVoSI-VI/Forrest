import std/[base64, locks, options, sets, strutils, tables]

import jsony, mummy

import ../cli/[commitbase, data, hooks, treediff]
import ../lib/[filehasher, historystore, objectcodec, repopath, serializeinteractions, treestore]
import ../TYPEDEFS/[commitObj, indexObj, syncObj, tagObj]
import auth, config, errors, middleware, routes_repos_meta, vcs_service
import store/store_iface

const
  MaxMissingObjects = 20_000
  MaxPushObjects = 20_000

proc checkRepoNotQuarantined(repo: RepoRecord, user: Option[UserRecord]) {.gcsafe.} =
  if repo.isQuarantined and not isSiteAdmin(user):
    raise errLocked("repo.quarantined", "repository is quarantined")

proc loadReadableSyncRepo(state: AppState, req: Request,
    ctx: AuthContext): RepoRecord {.gcsafe.} =
  let repo = loadReadableRepo(state, ctx, req.pathParams["owner"], req.pathParams["repo"])
  checkRepoNotQuarantined(repo, ctx.user)
  if ctx.viaToken and repo.isPrivate:
    requireTokenScope(ctx, "repo:read")
  repo

proc loadWritableSyncRepo(state: AppState, req: Request,
    ctx: AuthContext): RepoRecord {.gcsafe.} =
  requireAuth(ctx)
  requireCsrf(req, ctx)
  requireTokenScope(ctx, "repo:write")
  let repoOpt = state.store.getRepoByOwnerName(req.pathParams["owner"], req.pathParams["repo"])
  if repoOpt.isNone:
    raise errNotFound("repo.not_found", "repository not found")
  let repo = repoOpt.get()
  if not canWriteRepo(state.store, repo, ctx.user):
    if not canReadRepo(state.store, repo, ctx.user):
      raise errNotFound("repo.not_found", "repository not found")
    raise errForbidden("auth.forbidden", "write permission required")
  checkRepoNotQuarantined(repo, ctx.user)
  if repo.isArchived:
    raise errForbidden("repo.archived", "repository is archived")
  repo

proc encodeSyncPayload(raw: string): string {.gcsafe.} =
  base64.encode(encode_object(raw, true))

proc decodeSyncPayload(encoded, expectedOid, kindLabel: string): string {.gcsafe.} =
  if not is_oid_hex(expectedOid):
    raise errBadRequest("input.invalid", "invalid " & kindLabel & " oid")
  var wire = ""
  try:
    wire = base64.decode(encoded)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed base64 for " & kindLabel & " " & expectedOid)
  let raw = decode_object(wire)
  if hash_contents_for_OID(raw) != expectedOid:
    raise errBadRequest("input.invalid", kindLabel & " OID integrity check failed for " & expectedOid)
  raw

proc validateCommitPayload(oid, raw: string): COMMIT {.gcsafe.} =
  try:
    result = raw.fromJson(COMMIT)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed commit JSON for " & oid)
  if result.treeOid.len > 0 and not is_oid_hex(result.treeOid):
    raise errBadRequest("input.invalid", "invalid treeOid in commit " & oid)
  for p in result.parents:
    if p.len > 0 and not is_oid_hex(p):
      raise errBadRequest("input.invalid", "invalid parent oid in commit " & oid)
  for k, history in result.commitContent.pairs:
    let classed = normalize_bare_repo_path(k)
    if classed.kind != pathOk or classed.key == ".":
      raise errBadRequest("path.invalid", "invalid path in commit " & oid & ": " & k)
    for blobOid in history:
      if not is_oid_hex(blobOid):
        raise errBadRequest("input.invalid", "invalid blob oid in commit " & oid)
  for k, history in result.changes.pairs:
    let classed = normalize_bare_repo_path(k)
    if classed.kind != pathOk or classed.key == ".":
      raise errBadRequest("path.invalid", "invalid change path in commit " & oid & ": " & k)
    for blobOid in history:
      if blobOid.len > 0 and not is_oid_hex(blobOid):
        raise errBadRequest("input.invalid", "invalid change oid in commit " & oid)
  for k, modeVal in result.modes.pairs:
    let classed = normalize_bare_repo_path(k)
    if classed.kind != pathOk or classed.key == ".":
      raise errBadRequest("path.invalid", "invalid mode path in commit " & oid & ": " & k)
    if modeVal != modeRegular and modeVal != modeSymlink:
      raise errBadRequest("input.invalid", "invalid file mode in commit " & oid & ": " & modeVal)

proc validateTreePayload(oid, raw: string): seq[TreeEntry] {.gcsafe.} =
  try:
    decode_tree_node(raw)
  except CatchableError as e:
    if "name" in e.msg:
      raise errBadRequest("path.invalid", "invalid tree entry in " & oid & ": " & e.msg)
    raise errBadRequest("input.invalid", "malformed tree object " & oid & ": " & e.msg)

proc loadCommitFromPendingOrDisk(repoDir: string,
    pending: Table[string, COMMIT], oid: string): tuple[ok: bool, commit: COMMIT] {.gcsafe.} =
  if pending.hasKey(oid):
    return (true, pending[oid])
  if data.has_commit(oid, repoDir):
    try:
      return (true, data.load_commit_obj(oid, repoDir))
    except CatchableError:
      return (false, COMMIT())
  (false, COMMIT())

proc isAncestorWithPending(repoDir: string, pending: Table[string, COMMIT],
    olderOid, newerOid: string): bool {.gcsafe.} =
  if olderOid.len == 0 or olderOid == newerOid:
    return true
  var seen = initHashSet[string]()
  var stack = @[newerOid]
  while stack.len > 0:
    let cur = stack.pop()
    if cur.len == 0 or cur in seen:
      continue
    seen.incl(cur)
    if cur == olderOid:
      return true
    let loaded = loadCommitFromPendingOrDisk(repoDir, pending, cur)
    if not loaded.ok:
      continue
    for p in loaded.commit.parents:
      if p.len > 0 and p notin seen:
        stack.add(p)
  false

proc verifyTreeReachable(repoDir, rootTreeOid: string,
    parsedTrees: Table[string, seq[TreeEntry]],
    blobRaw: Table[string, string],
    verifiedTrees: var HashSet[string]) {.gcsafe.} =
  var stack = @[rootTreeOid]
  while stack.len > 0:
    let tOid = stack.pop()
    if tOid.len == 0 or tOid in verifiedTrees:
      continue
    verifiedTrees.incl(tOid)
    if data.has_tree(tOid, repoDir):
      continue
    if not parsedTrees.hasKey(tOid):
      raise errBadRequest("input.invalid", "missing tree object: " & tOid)
    for e in parsedTrees[tOid]:
      if e.kind == TreeKindDir:
        if e.oid notin verifiedTrees:
          stack.add(e.oid)
      else:
        if not (blobRaw.hasKey(e.oid) or data.has_object(e.oid, repoDir)):
          raise errBadRequest("input.invalid", "missing blob object: " & e.oid)

proc handleApiSyncRefs*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  let repo = loadReadableSyncRepo(state, req, ctx)
  let branches = return_branches_as_table(repo.diskPath)
  let tags = return_tags_as_table(repo.diskPath)
  let headBranch = if repo.defaultBranch.len > 0: repo.defaultBranch else: read_head(repo.diskPath)
  let headOid = branches.getOrDefault(headBranch, current_commit_oid(repo.diskPath))

  var sparseOids = initTable[string, seq[string]]()
  var sparseModes = initTable[string, string]()
  let rawPaths = req.queryParams["paths"].strip()
  if rawPaths.len > 0:
    var requestedKeys: seq[string] = @[]
    for part in rawPaths.split(','):
      let trimmed = part.strip()
      if trimmed.len == 0:
        continue
      requestedKeys.add(parseRepoPath(trimmed, allowEmpty = false))
    if requestedKeys.len == 0:
      raise errBadRequest("path.invalid", "paths parameter is empty")

    let refParam = req.queryParams["ref"].strip()
    let targetRef = if refParam.len > 0: refParam else: headBranch
    let loaded = load_ref(targetRef, repo.diskPath)
    if loaded.error.len > 0:
      if loaded.error == "no commits":
        raise errNotFound("blob.not_found", "repository has no commits")
      raise errNotFound("ref.not_found", loaded.error)
    for key in requestedKeys:
      let found = lookup_commit_entry(repo.diskPath, loaded.commit, key)
      var oids: seq[string] = @[]
      var mode = modeRegular
      if found.found:
        oids = get_path_history_at_commit(repo.diskPath, loaded.commit, key, found.oid)
        mode = found.mode
      else:
        oids = get_path_history(repo.diskPath, key)
      if oids.len == 0:
        raise errNotFound("blob.not_found", "file not found: " & displayPath(key))
      sparseOids[key] = oids
      if is_symlink_mode(mode):
        sparseModes[key] = modeSymlink

  let dto = SyncRefsResp(
    head: headBranch,
    head_oid: headOid,
    branches: branches,
    tags: tags,
    sparse_oids: sparseOids,
    sparse_modes: sparseModes
  )
  respondJson(req, 200, dto.toJson())

proc handleApiSyncMissing*(state: AppState, req: Request) {.gcsafe.} =
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadReadableSyncRepo(state, req, ctx)

  var body: SyncMissingReq
  try:
    body = req.body.fromJson(SyncMissingReq)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  if body.want_commits.len + body.want_trees.len + body.want_blobs.len > MaxMissingObjects:
    raise errBadRequest("input.invalid", "too many requested objects")

  var seenCommits = initHashSet[string]()
  var outCommits: seq[SyncObjectItem] = @[]
  for oid in body.want_commits:
    if not is_oid_hex(oid):
      raise errBadRequest("input.invalid", "invalid commit oid: " & oid)
    if oid in seenCommits:
      continue
    seenCommits.incl(oid)
    if not data.has_commit(oid, repo.diskPath):
      raise errNotFound("ref.not_found", "commit not found: " & oid)
    let raw = data.get_commit_objects(oid, repo.diskPath)
    outCommits.add(SyncObjectItem(oid: oid, data: encodeSyncPayload(raw)))

  var seenTrees = initHashSet[string]()
  var outTrees: seq[SyncObjectItem] = @[]
  for oid in body.want_trees:
    if not is_oid_hex(oid):
      raise errBadRequest("input.invalid", "invalid tree oid: " & oid)
    if oid in seenTrees:
      continue
    seenTrees.incl(oid)
    if not data.has_tree(oid, repo.diskPath):
      raise errNotFound("blob.not_found", "tree not found: " & oid)
    let raw = data.get_tree_raw(oid, repo.diskPath)
    outTrees.add(SyncObjectItem(oid: oid, data: encodeSyncPayload(raw)))

  var seenBlobs = initHashSet[string]()
  var outBlobs: seq[SyncObjectItem] = @[]
  for oid in body.want_blobs:
    if not is_oid_hex(oid):
      raise errBadRequest("input.invalid", "invalid blob oid: " & oid)
    if oid in seenBlobs:
      continue
    seenBlobs.incl(oid)
    if not data.has_object(oid, repo.diskPath):
      raise errNotFound("blob.not_found", "blob not found: " & oid)
    let raw = data.get_object(oid, repo.diskPath)
    outBlobs.add(SyncObjectItem(oid: oid, data: encodeSyncPayload(raw)))

  respondJson(req, 200, SyncMissingResp(
    commits: outCommits, trees: outTrees, blobs: outBlobs).toJson())

proc handleApiSyncPush*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  let repo = loadWritableSyncRepo(state, req, ctx)

  var body: SyncPushReq
  try:
    body = req.body.fromJson(SyncPushReq)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  if body.commits.len + body.trees.len + body.blobs.len > MaxPushObjects:
    raise errBadRequest("input.invalid", "too many objects in push")

  var blobRaw = initTable[string, string]()
  for item in body.blobs:
    blobRaw[item.oid] = decodeSyncPayload(item.data, item.oid, "blob")

  var treeRaw = initTable[string, string]()
  var parsedTrees = initTable[string, seq[TreeEntry]]()
  for item in body.trees:
    let raw = decodeSyncPayload(item.data, item.oid, "tree")
    parsedTrees[item.oid] = validateTreePayload(item.oid, raw)
    treeRaw[item.oid] = raw

  var commitRaw = initTable[string, string]()
  var parsedCommits = initTable[string, COMMIT]()
  for item in body.commits:
    let raw = decodeSyncPayload(item.data, item.oid, "commit")
    parsedCommits[item.oid] = validateCommitPayload(item.oid, raw)
    commitRaw[item.oid] = raw

  if body.stage_only:
    withRepoWriteLock(state.repoLocks, repo.diskPath):
      for oid, raw in blobRaw.pairs:
        data.write_object_raw(oid, raw, repo.diskPath)
      for oid, raw in treeRaw.pairs:
        data.write_tree_raw(oid, raw, repo.diskPath)
      for oid, raw in commitRaw.pairs:
        data.write_commit_raw(oid, raw, repo.diskPath)
    respondJson(req, 200, SyncPushResp(updated_ref: "", new_oid: "").toJson())
    return

  let branchName = body.branch.strip()
  if not is_valid_ref_name(branchName):
    raise errBadRequest("input.invalid", "invalid branch name")
  if not is_oid_hex(body.new_oid):
    raise errBadRequest("input.invalid", "invalid new_oid")
  if body.old_oid.len > 0 and not is_oid_hex(body.old_oid):
    raise errBadRequest("input.invalid", "invalid old_oid")
  if body.force and branchName == repo.defaultBranch and
      not canAdminRepo(state.store, repo, ctx.user):
    raise errForbidden("auth.forbidden",
      "force push to default branch requires owner or admin permission")

  for tName, tObj in body.tags.pairs:
    if not is_valid_ref_name(tName):
      raise errBadRequest("input.invalid", "invalid tag name: " & tName)
    if not is_oid_hex(tObj.oid):
      raise errBadRequest("input.invalid", "invalid tag target oid for: " & tName)

  var oldServerOid = ""
  withRepoWriteLock(state.repoLocks, repo.diskPath):
    var branches = return_branches_as_table(repo.diskPath)
    oldServerOid = branches.getOrDefault(branchName, "")

    if not body.force:
      if oldServerOid.len > 0 and body.old_oid != oldServerOid:
        raise errConflict("push.non_fast_forward",
          "remote branch has moved; fetch and pull before pushing")
      if oldServerOid.len == 0 and body.old_oid.len > 0:
        raise errConflict("push.non_fast_forward",
          "remote branch does not match expected old_oid")

    if not (parsedCommits.hasKey(body.new_oid) or data.has_commit(body.new_oid, repo.diskPath)):
      raise errBadRequest("input.invalid", "missing target commit: " & body.new_oid)

    var checked = initHashSet[string]()
    var verifiedTrees = initHashSet[string]()
    var replayOids: seq[string] = @[]
    var stack = @[body.new_oid]
    while stack.len > 0:
      let curOid = stack.pop()
      if curOid.len == 0 or curOid in checked:
        continue
      checked.incl(curOid)
      let loaded = loadCommitFromPendingOrDisk(repo.diskPath, parsedCommits, curOid)
      if not loaded.ok:
        raise errBadRequest("input.invalid", "missing parent commit: " & curOid)
      if curOid == oldServerOid:
        continue
      replayOids.add(curOid)
      let c = loaded.commit
      if c.treeOid.len > 0:
        verifyTreeReachable(repo.diskPath, c.treeOid, parsedTrees, blobRaw, verifiedTrees)
      else:
        for _, history in c.commitContent.pairs:
          for bOid in history:
            if not (blobRaw.hasKey(bOid) or data.has_object(bOid, repo.diskPath)):
              raise errBadRequest("input.invalid", "missing blob object: " & bOid)
      for p in c.parents:
        if p.len > 0 and p notin checked:
          stack.add(p)

    if oldServerOid.len > 0 and not body.force:
      if not isAncestorWithPending(repo.diskPath, parsedCommits, oldServerOid, body.new_oid):
        raise errConflict("push.non_fast_forward",
          "push is not a fast-forward; pull first or use --force")

    for oid, raw in blobRaw.pairs:
      data.write_object_raw(oid, raw, repo.diskPath)
    for oid, raw in treeRaw.pairs:
      data.write_tree_raw(oid, raw, repo.diskPath)
    for oid, raw in commitRaw.pairs:
      data.write_commit_raw(oid, raw, repo.diskPath)

    replay_commit_histories(repo.diskPath, replayOids)
    branches[branchName] = body.new_oid
    serialize_and_write_branch(branches, repo.diskPath)

    if body.tags.len > 0:
      var tags = return_tags_as_table(repo.diskPath)
      for tName, tObj in body.tags.pairs:
        if not data.has_commit(tObj.oid, repo.diskPath):
          raise errBadRequest("input.invalid", "tag target commit missing: " & tObj.oid)
        tags[tName] = tObj
      serialize_and_write_tags(tags, repo.diskPath)

    discard state.store.updateRepo(repo.id, repo.description, repo.isPrivate,
      repo.defaultBranch, state.config.nowIso())
    discard run_post_receive_hook(repo.diskPath, branchName, oldServerOid, body.new_oid)

  respondJson(req, 200, SyncPushResp(updated_ref: branchName, new_oid: body.new_oid).toJson())
