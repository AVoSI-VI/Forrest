import std/[algorithm, httpclient, os, sets, strutils, tables, uri]

import jsony

import ../lib/[repopath, serializeinteractions, statcache]
import ../TYPEDEFS/[commitObj, indexObj, syncObj, tagObj]
import base, branch, commitbase, data, hooks, merge, reflog, remote, stage, sync_http

type
  SyncFetchResult* = object
    refs*: SyncRefsResp
    fetchedCommits*: int
    fetchedBlobs*: int
    error*: string

proc resolve_local_remote_dir*(target: string): string =
  if dirExists(target / ".Forrest"):
    return absolutePath(target / ".Forrest")
  if dirExists(target) and (dirExists(target / "objects") or fileExists(target / "HEAD")):
    return absolutePath(target)
  ""

proc sync_fetch_local*(repoDir, remoteName, target, branchFilter: string): SyncFetchResult =
  let srcRepo = resolve_local_remote_dir(target)
  if srcRepo.len == 0:
    return SyncFetchResult(error: "local remote not found: " & target)
  let rBranches = return_branches_as_table(srcRepo)
  let rTags = return_tags_as_table(srcRepo)
  result.refs = SyncRefsResp(
    head: read_head(srcRepo),
    head_oid: current_commit_oid(srcRepo),
    branches: rBranches,
    tags: rTags,
    sparse_oids: initTable[string, seq[string]]()
  )
  var pending: seq[string] = @[]
  if branchFilter.len > 0:
    if not rBranches.hasKey(branchFilter):
      return SyncFetchResult(error: "remote branch not found: " & branchFilter)
    if rBranches[branchFilter].len > 0:
      pending.add(rBranches[branchFilter])
  else:
    for _, oid in rBranches.pairs:
      if oid.len > 0:
        pending.add(oid)
    for _, tag in rTags.pairs:
      if tag.oid.len > 0:
        pending.add(tag.oid)

  var seen = initHashSet[string]()
  while pending.len > 0:
    let oid = pending.pop()
    if oid.len == 0 or oid in seen or data.has_commit(oid, repoDir):
      continue
    seen.incl(oid)
    let raw = data.get_commit_objects(oid, srcRepo)
    data.write_commit_raw(oid, raw, repoDir)
    inc result.fetchedCommits
    let cObj = data.load_commit_obj(oid, repoDir)
    for _, history in cObj.commitContent.pairs:
      for bOid in history:
        if not data.has_object(bOid, repoDir):
          data.write_object_raw(bOid, data.get_object(bOid, srcRepo), repoDir)
          inc result.fetchedBlobs
    for p in cObj.parents:
      if p.len > 0 and p notin seen:
        pending.add(p)

  var remoteRefs = return_remote_refs_as_table(repoDir)
  var tracked = remoteRefs.getOrDefault(remoteName, initTable[string, string]())
  for bName, bOid in rBranches.pairs:
    if branchFilter.len == 0 or bName == branchFilter:
      tracked[bName] = bOid
  remoteRefs[remoteName] = tracked
  serialize_and_write_remote_refs(remoteRefs, repoDir)
  if rTags.len > 0:
    var localTags = return_tags_as_table(repoDir)
    for tName, tObj in rTags.pairs:
      if not localTags.hasKey(tName):
        localTags[tName] = tObj
    serialize_and_write_tags(localTags, repoDir)

proc sync_fetch_http*(repoDir, remoteName, rawUrl, branchFilter, token: string): SyncFetchResult =
  let baseUrl = normalize_http_remote(rawUrl)
  let refsResp = http_request_json(HttpGet, baseUrl & "/sync/refs", "", token)
  if refsResp.error.len > 0:
    return SyncFetchResult(error: refsResp.error)
  try:
    result.refs = refsResp.body.fromJson(SyncRefsResp)
  except CatchableError as e:
    return SyncFetchResult(error: "malformed sync/refs response: " & e.msg)

  var frontier = initHashSet[string]()
  if branchFilter.len > 0:
    if not result.refs.branches.hasKey(branchFilter):
      return SyncFetchResult(error: "remote branch not found: " & branchFilter)
    let bOid = result.refs.branches[branchFilter]
    if bOid.len > 0 and not data.has_commit(bOid, repoDir):
      frontier.incl(bOid)
  else:
    for _, bOid in result.refs.branches.pairs:
      if bOid.len > 0 and not data.has_commit(bOid, repoDir):
        frontier.incl(bOid)
    for _, tag in result.refs.tags.pairs:
      if tag.oid.len > 0 and not data.has_commit(tag.oid, repoDir):
        frontier.incl(tag.oid)

  var neededBlobs = initHashSet[string]()
  var visited = initHashSet[string]()
  while frontier.len > 0:
    var batch: seq[string] = @[]
    for oid in frontier:
      if oid notin visited:
        visited.incl(oid)
        batch.add(oid)
    frontier.clear()
    if batch.len == 0:
      break
    let fetched = fetch_missing_objects(baseUrl, token, repoDir, batch, @[])
    if fetched.error.len > 0:
      result.error = fetched.error
      return
    result.fetchedCommits += fetched.commits.len
    for item in fetched.commits:
      for _, history in item.commit.commitContent.pairs:
        for bOid in history:
          if bOid.len > 0 and not data.has_object(bOid, repoDir):
            neededBlobs.incl(bOid)
      for p in item.commit.parents:
        if p.len > 0 and p notin visited and not data.has_commit(p, repoDir):
          frontier.incl(p)

  if neededBlobs.len > 0:
    var blobList: seq[string] = @[]
    for bOid in neededBlobs:
      blobList.add(bOid)
    blobList.sort()
    let fetchedBlobs = fetch_missing_objects(baseUrl, token, repoDir, @[], blobList)
    if fetchedBlobs.error.len > 0:
      result.error = fetchedBlobs.error
      return
    result.fetchedBlobs = fetchedBlobs.blobs

  var remoteRefs = return_remote_refs_as_table(repoDir)
  var tracked = remoteRefs.getOrDefault(remoteName, initTable[string, string]())
  for bName, bOid in result.refs.branches.pairs:
    if branchFilter.len == 0 or bName == branchFilter:
      tracked[bName] = bOid
  remoteRefs[remoteName] = tracked
  serialize_and_write_remote_refs(remoteRefs, repoDir)
  if result.refs.tags.len > 0:
    var localTags = return_tags_as_table(repoDir)
    for tName, tObj in result.refs.tags.pairs:
      if not localTags.hasKey(tName):
        localTags[tName] = tObj
    serialize_and_write_tags(localTags, repoDir)

proc sync_fetch*(repoDir, remoteName, branchFilter, explicitToken: string): SyncFetchResult =
  let remotes = remote.list_remotes(repoDir)
  if not remotes.hasKey(remoteName):
    return SyncFetchResult(error: "remote does not exist: " & remoteName)
  let target = remotes[remoteName]
  if is_http_remote(target):
    let token = resolve_sync_token(repoDir, explicitToken)
    return sync_fetch_http(repoDir, remoteName, target, branchFilter, token)
  sync_fetch_local(repoDir, remoteName, target, branchFilter)

proc clone_http_sparse*(repoDir, remoteAlias, rawUrl: string, rawPaths: seq[string],
    explicitToken: string = ""): string =
  var cleanPaths: seq[string] = @[]
  for raw in rawPaths:
    let trimmed = raw.strip()
    if trimmed.len == 0:
      continue
    let classed = normalize_bare_repo_path(trimmed)
    if classed.kind != pathOk or classed.key == ".":
      return "path is invalid: " & trimmed
    var rel = classed.key
    if rel.startsWith("./"):
      rel = rel[2 .. ^1]
    cleanPaths.add(rel)
  if cleanPaths.len == 0:
    return "clone_file_sparse requires at least one file path"

  let baseUrl = normalize_http_remote(rawUrl)
  let token = resolve_sync_token(repoDir, explicitToken)
  let q = encodeUrl(cleanPaths.join(","), usePlus = false)
  let refsResp = http_request_json(HttpGet, baseUrl & "/sync/refs?paths=" & q, "", token)
  if refsResp.error.len > 0:
    return refsResp.error

  var refs: SyncRefsResp
  try:
    refs = refsResp.body.fromJson(SyncRefsResp)
  except CatchableError as e:
    return "malformed sync/refs response: " & e.msg

  if refs.sparse_oids.len == 0:
    return "remote returned no matching files"

  var wantBlobs: seq[string] = @[]
  var seen = initHashSet[string]()
  for pathKey, oids in refs.sparse_oids.pairs:
    let classed = normalize_bare_repo_path(pathKey)
    if classed.kind != pathOk or classed.key == ".":
      return "unsafe path in sparse refs: " & pathKey
    for oid in oids:
      if oid.len > 0 and oid notin seen and not data.has_object(oid, repoDir):
        seen.incl(oid)
        wantBlobs.add(oid)
  wantBlobs.sort()

  if wantBlobs.len > 0:
    let fetched = fetch_missing_objects(baseUrl, token, repoDir, @[], wantBlobs)
    if fetched.error.len > 0:
      return fetched.error

  let headName = if refs.head.len > 0: refs.head else: "main"
  write_head(headName, repoDir)
  serialize_and_write_forrest(refs.sparse_oids, repoDir)
  serialize_and_write_deleted(@[], repoDir)
  serialize_and_write_index(initTable[string, IndexEntry](), repoDir)

  var remoteRefs = return_remote_refs_as_table(repoDir)
  remoteRefs[remoteAlias] = refs.branches
  serialize_and_write_remote_refs(remoteRefs, repoDir)
  remote.set_remote(remoteAlias, rawUrl, repoDir)
  remote.set_remote("parent", rawUrl, repoDir)

  var sparseKeys: seq[string] = @[]
  for pathKey, oids in refs.sparse_oids.pairs:
    if oids.len > 0:
      sparseKeys.add(pathKey)
  sparseKeys.sort()
  let root = worktree_root(repoDir)
  let checkErr = base.validate_tree_materialization(root, sparseKeys, refs.sparse_modes)
  if checkErr.len > 0:
    return checkErr
  var cache = init_statcache()
  for pathKey in sparseKeys:
    let oid = refs.sparse_oids[pathKey][^1]
    let mode = mode_of(refs.sparse_modes, pathKey)
    let err = base.write_worktree_entry(repoDir, pathKey, data.get_object(oid, repoDir), mode)
    if err.len > 0:
      return err
    record_stat(cache, pathKey, worktree_file(root, pathKey), oid, mode)
  save_statcache(repoDir, cache)
  ""

proc sync_pull*(repoDir, remoteName, branchArg, explicitToken: string): tuple[output, error: string] =
  let targetBranch = if branchArg.len > 0: branchArg
    elif not is_detached_head(repoDir): read_head(repoDir)
    else: ""
  if targetBranch.len == 0:
    return ("", "HEAD is detached; specify a branch to pull")
  let fetched = sync_fetch(repoDir, remoteName, targetBranch, explicitToken)
  if fetched.error.len > 0:
    return ("", fetched.error)
  let theirOid = fetched.refs.branches.getOrDefault(targetBranch, "")
  if theirOid.len == 0:
    return ("", "remote branch has no commits: " & targetBranch)
  let blocked = branch.worktree_block(repoDir)
  if blocked.len > 0:
    return ("", blocked)

  let ourOid = current_commit_oid(repoDir)
  if ourOid.len == 0:
    let theirCommit = get_commit(theirOid, repoDir)
    var theirKeys: seq[string] = @[]
    for pathKey, history in theirCommit.commitContent.pairs:
      if history.len > 0:
        theirKeys.add(pathKey)
    theirKeys.sort()
    let root = worktree_root(repoDir)
    let checkErr = base.validate_tree_materialization(root, theirKeys, theirCommit.modes)
    if checkErr.len > 0:
      return ("", checkErr)
    var cache = init_statcache()
    for pathKey in theirKeys:
      let oid = theirCommit.commitContent[pathKey][^1]
      let mode = commit_mode_of(theirCommit, pathKey)
      let err = base.write_worktree_entry(repoDir, pathKey, data.get_object(oid, repoDir), mode)
      if err.len > 0:
        return ("", err)
      record_stat(cache, pathKey, worktree_file(root, pathKey), oid, mode)
    save_statcache(repoDir, cache)
    merge_forrest_histories(repoDir, theirCommit.commitContent)
    serialize_and_write_deleted(@[], repoDir)
    update_head_oid(theirOid, repoDir)
    record_reflog("", theirOid, current_ref_label(repoDir),
      "pull " & remoteName & "/" & targetBranch & ": Fast-forward", repoDir)
    return ("fast-forward " & theirOid[0 .. 7], "")

  if commitbase.is_ancestor(repoDir, theirOid, ourOid):
    return ("already up to date", "")

  if commitbase.is_ancestor(repoDir, ourOid, theirOid):
    branch.switch_to_commit(theirOid, ourOid, repoDir)
    merge_forrest_histories(repoDir, get_commit(theirOid, repoDir).commitContent)
    update_head_oid(theirOid, repoDir)
    record_reflog(ourOid, theirOid, current_ref_label(repoDir),
      "pull " & remoteName & "/" & targetBranch & ": Fast-forward", repoDir)
    return ("fast-forward " & theirOid[0 .. 7], "")

  let baseOid = merge.merge_base(repoDir, ourOid, theirOid)
  if baseOid.len == 0:
    return ("", "no common ancestor")
  let merged = compute_three_way_merge(repoDir, baseOid, ourOid, theirOid)
  if merged.error.len > 0:
    return ("", merged.error)
  var index = return_index_as_table(repoDir)
  let conflicts = apply_three_way(repoDir, merged.updates, remoteName & "/" & targetBranch, index)
  serialize_and_write_index(index, repoDir)
  if conflicts.len > 0:
    write_merge_head(theirOid, repoDir)
    write_merge_conflicts(conflicts, repoDir)
    var msg = "conflicts:"
    for p in conflicts:
      msg.add("\n  " & p)
    return ("", msg)

  merge_forrest_histories(repoDir, get_commit(theirOid, repoDir).commitContent)
  let ourCommit = get_commit(ourOid, repoDir)
  let mergeMsg = "Merge branch '" & targetBranch & "' of " & remoteName
  let mergeOid = stage.commit_staged(mergeMsg, @[ourOid, theirOid],
    ourCommit.commitContent, repoDir, baseModes = ourCommit.modes)
  if not is_oid_hex(mergeOid):
    return ("", mergeOid)
  clear_merge_state(repoDir)
  record_reflog(ourOid, mergeOid, current_ref_label(repoDir),
    "pull " & remoteName & "/" & targetBranch & ": Merge", repoDir)
  ("merged " & remoteName & "/" & targetBranch & " (" & mergeOid[0 .. 7] & ")", "")

proc sync_push*(repoDir, remoteName, branchArg, explicitToken: string,
    force: bool = false, pushTags: bool = false): tuple[output, error: string] =
  let remotes = remote.list_remotes(repoDir)
  if not remotes.hasKey(remoteName):
    return ("", "remote does not exist: " & remoteName)
  let target = remotes[remoteName]
  let targetBranch = if branchArg.len > 0: branchArg
    elif not is_detached_head(repoDir): read_head(repoDir)
    else: ""
  if targetBranch.len == 0:
    return ("", "HEAD is detached; specify a branch to push")
  let localBranches = return_branches_as_table(repoDir)
  let localOid = localBranches.getOrDefault(targetBranch, "")
  if localOid.len == 0:
    return ("", "branch has no commits: " & targetBranch)

  if not is_http_remote(target):
    let dstRepo = resolve_local_remote_dir(target)
    if dstRepo.len == 0:
      return ("", "local remote not found: " & target)
    var dstBranches = return_branches_as_table(dstRepo)
    let remoteOid = dstBranches.getOrDefault(targetBranch, "")
    let pre = run_pre_push_hook(repoDir, remoteName, target, targetBranch, localOid, remoteOid)
    if pre.ran and pre.code != 0:
      if pre.output.strip().len > 0:
        echo pre.output.strip()
      return ("", "pre-push hook failed")
    if remoteOid.len > 0 and not force and not commitbase.is_ancestor(repoDir, remoteOid, localOid):
      return ("", "non-fast-forward push rejected (use --force to override)")
    for oid in commitbase.ancestors(repoDir, localOid):
      if not data.has_commit(oid, dstRepo):
        data.write_commit_raw(oid, data.get_commit_objects(oid, repoDir), dstRepo)
        let cObj = get_commit(oid, repoDir)
        for _, hist in cObj.commitContent.pairs:
          for bOid in hist:
            if not data.has_object(bOid, dstRepo):
              data.write_object_raw(bOid, data.get_object(bOid, repoDir), dstRepo)
    merge_forrest_histories(dstRepo, get_commit(localOid, repoDir).commitContent)
    dstBranches[targetBranch] = localOid
    serialize_and_write_branch(dstBranches, dstRepo)
    discard run_post_receive_hook(dstRepo, targetBranch, remoteOid, localOid)
    return ("pushed " & targetBranch & " -> " & localOid[0 .. 7], "")

  let baseUrl = normalize_http_remote(target)
  let token = resolve_sync_token(repoDir, explicitToken)
  let refsResp = http_request_json(HttpGet, baseUrl & "/sync/refs", "", token)
  if refsResp.error.len > 0:
    return ("", refsResp.error)
  var refs: SyncRefsResp
  try:
    refs = refsResp.body.fromJson(SyncRefsResp)
  except CatchableError as e:
    return ("", "malformed sync/refs response: " & e.msg)

  let remoteOid = refs.branches.getOrDefault(targetBranch, "")
  let pre = run_pre_push_hook(repoDir, remoteName, target, targetBranch, localOid, remoteOid)
  if pre.ran and pre.code != 0:
    if pre.output.strip().len > 0:
      echo pre.output.strip()
    return ("", "pre-push hook failed")

  var tagsToSend = initTable[string, TagObj]()
  var extraTips: seq[string] = @[]
  if pushTags:
    for tName, tObj in return_tags_as_table(repoDir).pairs:
      tagsToSend[tName] = tObj
      if tObj.oid.len > 0:
        extraTips.add(tObj.oid)

  if localOid == remoteOid and tagsToSend.len == 0:
    return ("everything up-to-date", "")

  let objs = collect_push_objects(repoDir, localOid, remoteOid, refs.branches, extraTips)
  let payload = SyncPushReq(
    branch: targetBranch,
    old_oid: remoteOid,
    new_oid: localOid,
    force: force,
    commits: objs.commits,
    blobs: objs.blobs,
    tags: tagsToSend
  ).toJson()

  let pushResp = http_request_json(HttpPost, baseUrl & "/sync/push", payload, token)
  if pushResp.error.len > 0:
    return ("", pushResp.error)

  var remoteRefs = return_remote_refs_as_table(repoDir)
  var tracked = remoteRefs.getOrDefault(remoteName, initTable[string, string]())
  tracked[targetBranch] = localOid
  remoteRefs[remoteName] = tracked
  serialize_and_write_remote_refs(remoteRefs, repoDir)
  ("pushed " & targetBranch & " -> " & localOid[0 .. 7], "")

proc parse_remote_and_branch(args: seq[string], remoteFlag, branchFlag: string): tuple[rem, br: string] =
  result.rem = if remoteFlag.len > 0: remoteFlag
    elif args.len >= 1: args[0]
    else: "origin"
  result.br = if branchFlag.len > 0: branchFlag
    elif args.len >= 2: args[1]
    else: ""

proc run_fetch*(args: seq[string], remoteFlag: string = "", branchFlag: string = "", token: string = "") =
  let repo = open_repo()
  let (rem, br) = parse_remote_and_branch(args, remoteFlag, branchFlag)
  let res = sync_fetch(repo, rem, br, token)
  if res.error.len > 0:
    echo res.error
    quit(QuitFailure)
  echo "fetched from " & rem & " (" & $res.fetchedCommits & " commits, " & $res.fetchedBlobs & " blobs)"

proc run_pull*(args: seq[string], remoteFlag: string = "", branchFlag: string = "", token: string = "") =
  let repo = open_repo()
  let (rem, br) = parse_remote_and_branch(args, remoteFlag, branchFlag)
  let res = sync_pull(repo, rem, br, token)
  if res.error.len > 0:
    echo res.error
    quit(QuitFailure)
  echo res.output

proc run_push*(args: seq[string], remoteFlag: string = "", branchFlag: string = "",
    force: bool = false, tags: bool = false, token: string = "") =
  let repo = open_repo()
  let (rem, br) = parse_remote_and_branch(args, remoteFlag, branchFlag)
  let res = sync_push(repo, rem, br, token, force = force, pushTags = tags)
  if res.error.len > 0:
    echo res.error
    quit(QuitFailure)
  echo res.output
