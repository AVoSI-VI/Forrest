import std/[algorithm, base64, httpclient, json, sets, strutils, tables]

import jsony

import ../lib/[filehasher, objectcodec, repopath, serializeinteractions]
import ../TYPEDEFS/[commitObj, indexObj, syncObj]
import commitbase, configcmd, data

const
  SyncBatchSize* = 500
  SyncTimeoutMs* = 30_000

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
    wantCommits, wantBlobs: seq[string]): tuple[commits: seq[tuple[oid: string, commit: COMMIT]], blobs: int, error: string] =
  var cIdx = 0
  while cIdx < wantCommits.len:
    let cEnd = min(cIdx + SyncBatchSize, wantCommits.len)
    let reqBody = SyncMissingReq(want_commits: wantCommits[cIdx ..< cEnd], want_blobs: @[]).toJson()
    let resp = http_request_json(HttpPost, baseUrl & "/sync/missing", reqBody, token)
    if resp.error.len > 0:
      return (@[], result.blobs, resp.error)
    var parsed: SyncMissingResp
    try:
      parsed = resp.body.fromJson(SyncMissingResp)
    except CatchableError as e:
      return (@[], result.blobs, "malformed sync/missing response: " & e.msg)
    for item in parsed.commits:
      let dec = decode_and_verify_item(item, "commit")
      if dec.error.len > 0:
        return (@[], result.blobs, dec.error)
      var cObj: COMMIT
      try:
        cObj = dec.raw.fromJson(COMMIT)
      except CatchableError as e:
        return (@[], result.blobs, "malformed commit " & item.oid & ": " & e.msg)
      for pathKey, _ in cObj.commitContent.pairs:
        let classed = normalize_bare_repo_path(pathKey)
        if classed.kind != pathOk or classed.key == ".":
          return (@[], result.blobs, "unsafe path in remote commit: " & pathKey)
      for pathKey, modeVal in cObj.modes.pairs:
        let classed = normalize_bare_repo_path(pathKey)
        if classed.kind != pathOk or classed.key == ".":
          return (@[], result.blobs, "unsafe mode path in remote commit: " & pathKey)
        if modeVal != modeRegular and modeVal != modeSymlink:
          return (@[], result.blobs, "invalid mode in remote commit: " & modeVal)
      data.write_commit_raw(item.oid, dec.raw, repoDir)
      result.commits.add((item.oid, cObj))
    cIdx = cEnd

  var bIdx = 0
  while bIdx < wantBlobs.len:
    let bEnd = min(bIdx + SyncBatchSize, wantBlobs.len)
    let reqBody = SyncMissingReq(want_commits: @[], want_blobs: wantBlobs[bIdx ..< bEnd]).toJson()
    let resp = http_request_json(HttpPost, baseUrl & "/sync/missing", reqBody, token)
    if resp.error.len > 0:
      return (result.commits, result.blobs, resp.error)
    var parsed: SyncMissingResp
    try:
      parsed = resp.body.fromJson(SyncMissingResp)
    except CatchableError as e:
      return (result.commits, result.blobs, "malformed sync/missing response: " & e.msg)
    for item in parsed.blobs:
      let dec = decode_and_verify_item(item, "blob")
      if dec.error.len > 0:
        return (result.commits, result.blobs, dec.error)
      data.write_object_raw(item.oid, dec.raw, repoDir)
      inc result.blobs
    bIdx = bEnd

proc collect_push_objects*(repoDir, localOid, remoteOid: string,
    remoteBranches: Table[string, string],
    extraTips: seq[string]): tuple[commits, blobs: seq[SyncObjectItem]] =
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
  if remoteOid.len > 0 and data.has_commit(remoteOid, repoDir):
    let rc = get_commit(remoteOid, repoDir)
    for _, hist in rc.commitContent.pairs:
      for bOid in hist:
        remoteKnownBlobs.incl(bOid)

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

  var blobSet = initHashSet[string]()
  for oid in commitOids:
    let raw = data.get_commit_objects(oid, repoDir)
    result.commits.add(SyncObjectItem(oid: oid, data: base64.encode(encode_object(raw, true))))
    let cObj = get_commit(oid, repoDir)
    for _, hist in cObj.commitContent.pairs:
      for bOid in hist:
        if bOid.len > 0 and bOid notin remoteKnownBlobs:
          blobSet.incl(bOid)

  var blobOids: seq[string] = @[]
  for bOid in blobSet:
    blobOids.add(bOid)
  blobOids.sort()
  for bOid in blobOids:
    let raw = data.get_object(bOid, repoDir)
    result.blobs.add(SyncObjectItem(oid: bOid, data: base64.encode(encode_object(raw, true))))
