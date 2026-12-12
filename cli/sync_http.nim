import std/[algorithm, base64, httpclient, json, sets, strutils, tables]

import jsony

import ../lib/[filehasher, objectcodec, repopath, serializeinteractions, treestore]
import ../TYPEDEFS/[commitObj, indexObj, syncObj, tagObj]
import commitbase, configcmd, data, treediff

const
  SyncBatchSize* = 500
  SyncTimeoutMs* = 30_000
  PushChunkMaxItems* = 2000
  PushChunkMaxBytes* = 16 * 1024 * 1024

proc resolve_sync_token*(repoDir: string, explicitToken: string = ""): string =
  if explicitToken.strip().len > 0:
    return explicitToken.strip()
  auth_token(repoDir)

proc format_http_error*(status: int, body: string): string =
  var code = ""
  var msg = ""
  if body.len > 0:
    try:
      let j = parseJson(body)
      if j.hasKey("error") and j["error"].kind == JObject:
        code = j["error"].getOrDefault("code").getStr()
        msg = j["error"].getOrDefault("message").getStr()
    except CatchableError:
      discard
  if code.len > 0:
    return "HTTP " & $status & " (" & code & "): " & msg
  "HTTP " & $status & (if body.strip().len > 0: ": " & body.strip() else: "")

proc http_request_json*(meth: HttpMethod, url, body, token: string): tuple[status: int, body, error: string] =
  let client = newHttpClient(timeout = SyncTimeoutMs)
  defer: client.close()
  var hdrs = newHttpHeaders()
  hdrs["Accept"] = "application/json"
  if body.len > 0:
    hdrs["Content-Type"] = "application/json"
  if token.len > 0:
    hdrs["Authorization"] = "Bearer " & token
  try:
    let resp = client.request(url, httpMethod = meth, body = body, headers = hdrs)
    result.status = int(resp.code)
    result.body = resp.body
    if result.status < 200 or result.status >= 300:
      result.error = format_http_error(result.status, resp.body)
  except CatchableError as e:
    result.status = 0
    result.error = "network error: " & e.msg

proc decode_and_verify_item*(item: SyncObjectItem, label: string): tuple[raw, error: string] =
  if not is_oid_hex(item.oid):
    return ("", "invalid " & label & " oid from remote: " & item.oid)
  var wire = ""
  try:
    wire = base64.decode(item.data)
  except CatchableError:
    return ("", "invalid base64 for " & label & " " & item.oid)
  let raw = decode_object(wire)
  if hash_contents_for_OID(raw) != item.oid:
    return ("", label & " integrity mismatch for " & item.oid)
  (raw, "")

proc fetch_missing_objects*(baseUrl, token, repoDir: string,
    wantCommits, wantBlobs: seq[string],
    wantTrees: seq[string] = @[]): tuple[
      commits: seq[tuple[oid: string, commit: COMMIT]],
      trees: seq[tuple[oid: string, entries: seq[TreeEntry]]],
      blobs: int, error: string] =
  var cIdx = 0
  while cIdx < wantCommits.len:
    let cEnd = min(cIdx + SyncBatchSize, wantCommits.len)
    let reqBody = SyncMissingReq(
      want_commits: wantCommits[cIdx ..< cEnd], want_trees: @[], want_blobs: @[]).toJson()
    let resp = http_request_json(HttpPost, baseUrl & "/sync/missing", reqBody, token)
    if resp.error.len > 0:
      return (@[], @[], result.blobs, resp.error)
    var parsed: SyncMissingResp
    try:
      parsed = resp.body.fromJson(SyncMissingResp)
    except CatchableError as e:
      return (@[], @[], result.blobs, "malformed sync/missing response: " & e.msg)
    for item in parsed.commits:
      let dec = decode_and_verify_item(item, "commit")
      if dec.error.len > 0:
        return (@[], @[], result.blobs, dec.error)
      var cObj: COMMIT
      try:
        cObj = dec.raw.fromJson(COMMIT)
      except CatchableError as e:
        return (@[], @[], result.blobs, "malformed commit " & item.oid & ": " & e.msg)
      if cObj.treeOid.len > 0 and not is_oid_hex(cObj.treeOid):
        return (@[], @[], result.blobs, "invalid treeOid in remote commit: " & cObj.treeOid)
      for pathKey, _ in cObj.commitContent.pairs:
        let classed = normalize_bare_repo_path(pathKey)
        if classed.kind != pathOk or classed.key == ".":
          return (@[], @[], result.blobs, "unsafe path in remote commit: " & pathKey)
      for pathKey, modeVal in cObj.modes.pairs:
        let classed = normalize_bare_repo_path(pathKey)
        if classed.kind != pathOk or classed.key == ".":
          return (@[], @[], result.blobs, "unsafe mode path in remote commit: " & pathKey)
        if modeVal != modeRegular and modeVal != modeSymlink:
          return (@[], @[], result.blobs, "invalid mode in remote commit: " & modeVal)
      data.write_commit_raw(item.oid, dec.raw, repoDir)
      result.commits.add((item.oid, cObj))
    cIdx = cEnd

  var tIdx = 0
  while tIdx < wantTrees.len:
    let tEnd = min(tIdx + SyncBatchSize, wantTrees.len)
    let reqBody = SyncMissingReq(
      want_commits: @[], want_trees: wantTrees[tIdx ..< tEnd], want_blobs: @[]).toJson()
    let resp = http_request_json(HttpPost, baseUrl & "/sync/missing", reqBody, token)
    if resp.error.len > 0:
      return (result.commits, result.trees, result.blobs, resp.error)
    var parsed: SyncMissingResp
    try:
      parsed = resp.body.fromJson(SyncMissingResp)
    except CatchableError as e:
      return (result.commits, result.trees, result.blobs, "malformed sync/missing response: " & e.msg)
    for item in parsed.trees:
      let dec = decode_and_verify_item(item, "tree")
      if dec.error.len > 0:
        return (result.commits, result.trees, result.blobs, dec.error)
      var entries: seq[TreeEntry]
      try:
        entries = decode_tree_node(dec.raw)
      except CatchableError as e:
        return (result.commits, result.trees, result.blobs, "malformed tree " & item.oid & ": " & e.msg)
      data.write_tree_raw(item.oid, dec.raw, repoDir)
      result.trees.add((item.oid, entries))
    tIdx = tEnd

  var bIdx = 0
  while bIdx < wantBlobs.len:
    let bEnd = min(bIdx + SyncBatchSize, wantBlobs.len)
    let reqBody = SyncMissingReq(
      want_commits: @[], want_trees: @[], want_blobs: wantBlobs[bIdx ..< bEnd]).toJson()
    let resp = http_request_json(HttpPost, baseUrl & "/sync/missing", reqBody, token)
    if resp.error.len > 0:
      return (result.commits, result.trees, result.blobs, resp.error)
    var parsed: SyncMissingResp
    try:
      parsed = resp.body.fromJson(SyncMissingResp)
    except CatchableError as e:
      return (result.commits, result.trees, result.blobs, "malformed sync/missing response: " & e.msg)
    for item in parsed.blobs:
      let dec = decode_and_verify_item(item, "blob")
      if dec.error.len > 0:
        return (result.commits, result.trees, result.blobs, dec.error)
      data.write_object_raw(item.oid, dec.raw, repoDir)
      inc result.blobs
    bIdx = bEnd

proc fetch_missing_trees_and_blobs*(baseUrl, token, repoDir: string,
    rootTrees: seq[string], initialBlobs: HashSet[string]): tuple[trees, blobs: int, error: string] =
  var treeFrontier = initHashSet[string]()
  for tOid in rootTrees:
    if tOid.len > 0 and not data.has_tree(tOid, repoDir):
      treeFrontier.incl(tOid)
  var visitedTrees = initHashSet[string]()
  var neededBlobs = initialBlobs

  while treeFrontier.len > 0:
    var batch: seq[string] = @[]
    for tOid in treeFrontier:
      if tOid notin visitedTrees:
        visitedTrees.incl(tOid)
        batch.add(tOid)
    treeFrontier.clear()
    if batch.len == 0:
      break
    batch.sort()
    let fetched = fetch_missing_objects(baseUrl, token, repoDir, @[], @[], batch)
    if fetched.error.len > 0:
      return (result.trees, result.blobs, fetched.error)
    result.trees += fetched.trees.len
    for item in fetched.trees:
      for e in item.entries:
        if e.kind == TreeKindDir:
          if e.oid notin visitedTrees and not data.has_tree(e.oid, repoDir):
            treeFrontier.incl(e.oid)
        else:
          if not data.has_object(e.oid, repoDir):
            neededBlobs.incl(e.oid)

  if neededBlobs.len > 0:
    var blobList = newSeqOfCap[string](neededBlobs.len)
    for bOid in neededBlobs:
      if bOid.len > 0 and not data.has_object(bOid, repoDir):
        blobList.add(bOid)
    blobList.sort()
    if blobList.len > 0:
      let fetchedBlobs = fetch_missing_objects(baseUrl, token, repoDir, @[], blobList)
      if fetchedBlobs.error.len > 0:
        return (result.trees, result.blobs, fetchedBlobs.error)
      result.blobs = fetchedBlobs.blobs

proc collect_push_objects*(repoDir, localOid, remoteOid: string,
    remoteBranches: Table[string, string],
    extraTips: seq[string]): tuple[commits, trees, blobs: seq[SyncObjectItem]] =
  var remoteKnownCommits = initHashSet[string]()
  var seedKnown: seq[string] = @[]
  if remoteOid.len > 0 and data.has_commit(remoteOid, repoDir):
    seedKnown.add(remoteOid)
  for _, bOid in remoteBranches.pairs:
    if bOid.len > 0 and data.has_commit(bOid, repoDir):
      seedKnown.add(bOid)
  for tip in seedKnown:
    for anc in commitbase.ancestors(repoDir, tip):
      remoteKnownCommits.incl(anc)

  var remoteKnownBlobs = initHashSet[string]()
  var remoteKnownTrees = initHashSet[string]()
  if remoteOid.len > 0 and data.has_commit(remoteOid, repoDir):
    let rc = get_commit(remoteOid, repoDir)
    if rc.treeOid.len > 0:
      remoteKnownTrees.incl(rc.treeOid)
    else:
      for _, hist in rc.commitContent.pairs:
        for bOid in hist:
          remoteKnownBlobs.incl(bOid)
  for _, bOid in remoteBranches.pairs:
    if bOid.len > 0 and data.has_commit(bOid, repoDir):
      let bc = get_commit(bOid, repoDir)
      if bc.treeOid.len > 0:
        remoteKnownTrees.incl(bc.treeOid)

  var commitOids: seq[string] = @[]
  var seenCommits = initHashSet[string]()
  var stack = @[localOid]
  for tip in extraTips:
    if tip.len > 0:
      stack.add(tip)
  while stack.len > 0:
    let oid = stack.pop()
    if oid.len == 0 or oid in seenCommits or oid in remoteKnownCommits:
      continue
    seenCommits.incl(oid)
    commitOids.add(oid)
    let cObj = get_commit(oid, repoDir)
    for p in cObj.parents:
      if p.len > 0 and p notin seenCommits and p notin remoteKnownCommits:
        stack.add(p)

  var treeOids: seq[string] = @[]
  var blobSet = initHashSet[string]()
  for oid in commitOids:
    let raw = data.get_commit_objects(oid, repoDir)
    result.commits.add(SyncObjectItem(oid: oid, data: base64.encode(encode_object(raw, true))))
    let cObj = get_commit(oid, repoDir)
    if cObj.treeOid.len > 0:
      var parentTree = ""
      if cObj.parents.len > 0 and cObj.parents[0].len > 0 and data.has_commit(cObj.parents[0], repoDir):
        parentTree = get_commit(cObj.parents[0], repoDir).treeOid
      collect_tree_diff_oids(repoDir, parentTree, cObj.treeOid, remoteKnownTrees, treeOids, blobSet)
    else:
      for _, hist in cObj.commitContent.pairs:
        for bOid in hist:
          if bOid.len > 0 and bOid notin remoteKnownBlobs:
            blobSet.incl(bOid)

  for tOid in treeOids:
    let raw = data.get_tree_raw(tOid, repoDir)
    result.trees.add(SyncObjectItem(oid: tOid, data: base64.encode(encode_object(raw, true))))

  var blobOids = newSeqOfCap[string](blobSet.len)
  for bOid in blobSet:
    if bOid notin remoteKnownBlobs:
      blobOids.add(bOid)
  blobOids.sort()
  for bOid in blobOids:
    let raw = data.get_object(bOid, repoDir)
    result.blobs.add(SyncObjectItem(oid: bOid, data: base64.encode(encode_object(raw, true))))

proc items_wire_bytes(items: seq[SyncObjectItem]): int =
  for it in items:
    result += it.oid.len + it.data.len + 32

proc push_stage_chunks(baseUrl, token: string, kind: string,
    items: seq[SyncObjectItem]): string =
  var idx = 0
  while idx < items.len:
    var chunk: seq[SyncObjectItem] = @[]
    var bytes = 0
    while idx < items.len and chunk.len < PushChunkMaxItems:
      let itemBytes = items[idx].oid.len + items[idx].data.len + 32
      if chunk.len > 0 and bytes + itemBytes > PushChunkMaxBytes:
        break
      chunk.add(items[idx])
      bytes += itemBytes
      inc idx
    var req = SyncPushReq(stage_only: true)
    if kind == "blobs": req.blobs = chunk
    elif kind == "trees": req.trees = chunk
    else: req.commits = chunk
    let resp = http_request_json(HttpPost, baseUrl & "/sync/push", req.toJson(), token)
    if resp.error.len > 0:
      return resp.error
  ""

proc send_push_chunked*(baseUrl, token, branch, oldOid, newOid: string, force: bool,
    commits, trees, blobs: seq[SyncObjectItem], tags: Table[string, TagObj]): string =
  let totalItems = commits.len + trees.len + blobs.len
  let totalBytes = items_wire_bytes(commits) + items_wire_bytes(trees) + items_wire_bytes(blobs)
  if totalItems <= PushChunkMaxItems and totalBytes <= PushChunkMaxBytes:
    let payload = SyncPushReq(
      branch: branch, old_oid: oldOid, new_oid: newOid, force: force,
      stage_only: false, commits: commits, trees: trees, blobs: blobs, tags: tags
    ).toJson()
    return http_request_json(HttpPost, baseUrl & "/sync/push", payload, token).error

  let blobErr = push_stage_chunks(baseUrl, token, "blobs", blobs)
  if blobErr.len > 0:
    return blobErr
  let treeErr = push_stage_chunks(baseUrl, token, "trees", trees)
  if treeErr.len > 0:
    return treeErr
  var finalCommits = commits
  if commits.len > PushChunkMaxItems or items_wire_bytes(commits) > PushChunkMaxBytes:
    let cErr = push_stage_chunks(baseUrl, token, "commits", commits)
    if cErr.len > 0:
      return cErr
    finalCommits = @[]
  let finalPayload = SyncPushReq(
    branch: branch, old_oid: oldOid, new_oid: newOid, force: force,
    stage_only: false, commits: finalCommits, trees: @[], blobs: @[], tags: tags
  ).toJson()
  http_request_json(HttpPost, baseUrl & "/sync/push", finalPayload, token).error
