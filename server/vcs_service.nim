import std/[algorithm, hashes, locks, os, sets, strutils, tables]

import ../cli/[commitbase, data, diffcmd, inspect, logcmd, tagcmd]
import ../lib/[diffengine, repopath, serializeinteractions]
import ../TYPEDEFS/[commitObj, indexObj]
import errors, vcs_pr, vcs_types

export vcs_pr, vcs_types

const
  MaxReadmeBytes = 256 * 1024
  MaxBlobTextBytes = 2 * 1024 * 1024
  MaxGrepMatches = 500
  MaxCommitsLimit = 100

type
  ResolvedRef = object
    refName: string
    commitOid: string
    commit: COMMIT
    empty: bool

proc newRepoLockPool*(): RepoLockPool =
  result = RepoLockPool()
  for i in 0 ..< RepoLockStripes:
    initLock(result.locks[i])

proc repoLockStripe*(repoKey: string): int {.gcsafe.} =
  int(uint(hash(repoKey)) and uint(RepoLockStripes - 1))

template withRepoWriteLock*(pool: RepoLockPool, repoKey: string, body: untyped) =
  let stripeIdx = repoLockStripe(repoKey)
  withLock pool.locks[stripeIdx]:
    body

proc shortOid*(oid: string): string {.gcsafe.} =
  if oid.len >= 8: oid[0 .. 7] else: oid

proc displayPath*(key: string): string {.gcsafe.} =
  if key.len == 0 or key == "." or key == "./":
    return ""
  if key.startsWith("./"):
    return key[2 .. ^1]
  key

proc parseRepoPath*(raw: string, allowEmpty: bool = true): string {.gcsafe.} =
  ## Validates a repository-relative path and returns a Forrest key (`"."` or `"./a/b"`).
  if raw.len == 0:
    if allowEmpty:
      return "."
    raise errBadRequest("path.invalid", "path parameter is required")
  let classed = normalize_bare_repo_path(raw)
  if classed.kind != pathOk:
    raise errBadRequest("path.invalid", "invalid repository path")
  if not allowEmpty and classed.key == ".":
    raise errBadRequest("path.invalid", "file path is required")
  classed.key

proc toCommitSummary*(oid: string, c: COMMIT): CommitSummaryDto {.gcsafe.} =
  CommitSummaryDto(
    oid: oid,
    short_oid: shortOid(oid),
    subject: commit_subject(c.commitMessage),
    message: c.commitMessage,
    author_name: c.authorName,
    author_email: c.authorEmail,
    timestamp: c.timestamp,
    parents: c.parents,
    changed_files: c.changes.len
  )

proc listRepoRefs*(repoDir: string): RepoRefs {.gcsafe.} =
  result.head_branch = "main"
  if not dirExists(repoDir):
    return
  result.head_branch = read_head(repoDir)
  result.head_oid = current_commit_oid(repoDir)
  let bTbl = return_branches_as_table(repoDir)
  var bNames: seq[string] = @[]
  for k in bTbl.keys:
    bNames.add(k)
  bNames.sort()
  for name in bNames:
    result.branches.add(BranchInfo(name: name, oid: bTbl[name]))

  let tTbl = return_tags_as_table(repoDir)
  for name in list_tags(repoDir):
    if tTbl.hasKey(name):
      let t = tTbl[name]
      result.tags.add(TagInfo(
        name: name, oid: t.oid, annotated: t.annotated,
        message: t.message, tagger: t.tagger, timestamp: t.timestamp
      ))

proc resolveRepoRef(repoDir, rawRef, defaultBranch: string): ResolvedRef {.gcsafe.} =
  let requested = rawRef.strip()
  if requested.len > 256:
    raise errNotFound("ref.not_found", "ref not found")
  for ch in requested:
    if ord(ch) < 32 or ord(ch) == 127:
      raise errNotFound("ref.not_found", "ref not found")
  let effectiveDefault = if defaultBranch.len > 0: defaultBranch else: read_head(repoDir)
  let target = if requested.len > 0: requested else: effectiveDefault

  if not dirExists(repoDir):
    if requested.len == 0 or requested == effectiveDefault:
      return ResolvedRef(refName: effectiveDefault, empty: true)
    raise errNotFound("ref.not_found", "ref not found: " & requested)

  let branches = return_branches_as_table(repoDir)
  if branches.hasKey(target) and branches[target].len == 0:
    return ResolvedRef(refName: target, empty: true)
  if requested.len == 0 and current_commit_oid(repoDir).len == 0:
    return ResolvedRef(refName: effectiveDefault, empty: true)

  let loaded = load_ref(target, repoDir)
  if loaded.error.len > 0:
    if loaded.error == "no commits" and (requested.len == 0 or requested == effectiveDefault):
      return ResolvedRef(refName: target, empty: true)
    raise errNotFound("ref.not_found", loaded.error)

  ResolvedRef(
    refName: target,
    commitOid: loaded.oid,
    commit: loaded.commit,
    empty: false
  )

proc readmePriority(name: string): int {.gcsafe.} =
  case name.toLowerAscii
  of "readme.md": 1
  of "readme.markdown": 2
  of "readme.txt": 3
  of "readme": 4
  else: 0

proc getRepoTree*(repoDir, rawRef, rawPath, defaultBranch: string): TreeView {.gcsafe.} =
  let pathKey = parseRepoPath(rawPath, allowEmpty = true)
  let cleanPath = displayPath(pathKey)
  let resolved = resolveRepoRef(repoDir, rawRef, defaultBranch)
  result.ref_name = resolved.refName
  result.commit_oid = resolved.commitOid
  result.path = cleanPath
  if resolved.empty:
    if cleanPath.len > 0:
      raise errNotFound("blob.not_found", "directory not found: " & cleanPath)
    result.empty = true
    return

  result.latest_commit = toCommitSummary(resolved.commitOid, resolved.commit)
  result.has_latest_commit = true

  let dirPrefix = if cleanPath.len > 0: cleanPath & "/" else: ""
  var seenDirs = initHashSet[string]()
  var dirs: seq[TreeEntryDto] = @[]
  var files: seq[TreeEntryDto] = @[]

  for k, history in resolved.commit.commitContent.pairs:
    if history.len == 0:
      continue
    let rel = displayPath(k)
    var sub: string
    if dirPrefix.len > 0:
      if not rel.startsWith(dirPrefix):
        continue
      sub = rel[dirPrefix.len .. ^1]
    else:
      sub = rel
    if sub.len == 0:
      continue
    let slash = sub.find('/')
    if slash >= 0:
      let dName = sub[0 ..< slash]
      if dName notin seenDirs:
        seenDirs.incl(dName)
        dirs.add(TreeEntryDto(
          name: dName,
          path: dirPrefix & dName,
          kind: "dir"
        ))
    else:
      let tipOid = history[^1]
      let isLink = is_symlink_mode(commit_mode_of(resolved.commit, k))
      var rawBytes = ""
      try:
        rawBytes = get_object(tipOid, repoDir)
      except CatchableError:
        rawBytes = ""
      files.add(TreeEntryDto(
        name: sub,
        path: rel,
        kind: if isLink: "symlink" else: "file",
        oid: tipOid,
        size: rawBytes.len,
        oid_count: history.len,
        symlink_target: if isLink: rawBytes else: ""
      ))

  if cleanPath.len > 0 and dirs.len == 0 and files.len == 0:
    raise errNotFound("blob.not_found", "directory not found: " & cleanPath)

  dirs.sort(proc(a, b: TreeEntryDto): int = cmp(a.name, b.name))
  files.sort(proc(a, b: TreeEntryDto): int = cmp(a.name, b.name))
  result.entries = dirs & files

  # Pick best README file in this directory
  var bestPrio = 99
  var bestEntry = TreeEntryDto()
  for f in files:
    if f.kind == "symlink":
      continue
    let p = readmePriority(f.name)
    if p > 0 and p < bestPrio:
      bestPrio = p
      bestEntry = f
  if bestEntry.name.len > 0 and bestEntry.oid.len > 0:
    try:
      let raw = get_object(bestEntry.oid, repoDir)
      if not is_binary(raw) and raw.len <= MaxReadmeBytes:
        result.readme_name = bestEntry.name
        result.readme_content = raw
        result.readme_is_markdown = bestEntry.name.toLowerAscii.endsWith(".md") or
          bestEntry.name.toLowerAscii.endsWith(".markdown")
    except CatchableError:
      discard

proc buildFileHistory(repoDir, startOid, pathKey: string,
    oidSeq: seq[string]): seq[OidRevisionDto] {.gcsafe.} =
  # Map blob OID -> commit that introduced/wrote it in this ref's commit graph
  var oidCommit = initTable[string, tuple[oid, subject, author, ts: string]]()
  let walked = walk_commits(startOid, repoDir, pathKey, 250)
  if walked.error.len == 0:
    for item in walked.items:
      let subj = commit_subject(item.commit.commitMessage)
      if item.commit.changes.hasKey(pathKey) and item.commit.changes[pathKey].len > 0:
        for chOid in item.commit.changes[pathKey]:
          if chOid.len > 0 and not oidCommit.hasKey(chOid):
            oidCommit[chOid] = (item.oid, subj, item.commit.authorName, item.commit.timestamp)
      elif item.commit.commitContent.hasKey(pathKey) and item.commit.commitContent[pathKey].len > 0:
        let tip = item.commit.commitContent[pathKey][^1]
        if tip.len > 0 and not oidCommit.hasKey(tip):
          oidCommit[tip] = (item.oid, subj, item.commit.authorName, item.commit.timestamp)

  # Emit newest-first with 1-based revision index
  for idx in countdown(oidSeq.high, 0):
    let oid = oidSeq[idx]
    var sz = 0
    var bin = false
    try:
      let raw = get_object(oid, repoDir)
      sz = raw.len
      bin = is_binary(raw)
    except CatchableError:
      discard
    let meta = oidCommit.getOrDefault(oid)
    result.add(OidRevisionDto(
      revision: idx + 1,
      oid: oid,
      size: sz,
      is_binary: bin,
      commit_oid: meta.oid,
      commit_subject: meta.subject,
      author_name: meta.author,
      timestamp: meta.ts
    ))

proc resolveBlobOids(repoDir, rawRef, rawPath, requestedOid,
    defaultBranch: string): tuple[resolved: ResolvedRef, pathKey, targetOid: string, oidSeq: seq[string]] {.gcsafe.} =
  let pathKey = parseRepoPath(rawPath, allowEmpty = false)
  let resolved = resolveRepoRef(repoDir, rawRef, defaultBranch)
  if resolved.empty or not resolved.commit.commitContent.hasKey(pathKey):
    raise errNotFound("blob.not_found", "file not found: " & displayPath(pathKey))
  var oidSeq = resolved.commit.commitContent[pathKey]
  if oidSeq.len == 0:
    let forrestMap = return_forrest_as_table(repoDir)
    oidSeq = forrestMap.getOrDefault(pathKey)
  if oidSeq.len == 0:
    raise errNotFound("blob.not_found", "file not found: " & displayPath(pathKey))
  var targetOid = oidSeq[^1]
  let want = requestedOid.strip()
  if want.len > 0:
    if want notin oidSeq:
      raise errNotFound("blob.not_found", "oid not in file history: " & want)
    targetOid = want
  (resolved, pathKey, targetOid, oidSeq)

proc getRepoBlob*(repoDir, rawRef, rawPath, requestedOid,
    defaultBranch: string): BlobView {.gcsafe.} =
  let found = resolveBlobOids(repoDir, rawRef, rawPath, requestedOid, defaultBranch)
  var raw = ""
  try:
    raw = get_object(found.targetOid, repoDir)
  except CatchableError:
    raise errNotFound("blob.not_found", "blob object missing: " & found.targetOid)
  let entryMode = commit_mode_of(found.resolved.commit, found.pathKey)
  let isLink = is_symlink_mode(entryMode)
  let bin = (not isLink) and is_binary(raw)
  var content = ""
  var truncated = false
  if not bin:
    if raw.len > MaxBlobTextBytes:
      content = raw[0 ..< MaxBlobTextBytes]
      truncated = true
    else:
      content = raw
  BlobView(
    ref_name: found.resolved.refName,
    commit_oid: found.resolved.commitOid,
    oid: found.targetOid,
    path: displayPath(found.pathKey),
    kind: if isLink: "symlink" else: "file",
    mode: entryMode,
    symlink_target: if isLink: raw else: "",
    size: raw.len,
    is_binary: bin,
    truncated: truncated,
    content: content,
    history: buildFileHistory(repoDir, found.resolved.commitOid, found.pathKey, found.oidSeq)
  )

proc getRepoRawBlob*(repoDir, rawRef, rawPath, requestedOid,
    defaultBranch: string): RawBlobResult {.gcsafe.} =
  let found = resolveBlobOids(repoDir, rawRef, rawPath, requestedOid, defaultBranch)
  var raw = ""
  try:
    raw = get_object(found.targetOid, repoDir)
  except CatchableError:
    raise errNotFound("blob.not_found", "blob object missing: " & found.targetOid)
  let cleanPath = displayPath(found.pathKey)
  RawBlobResult(
    oid: found.targetOid,
    path: cleanPath,
    filename: extractFilename(cleanPath),
    is_binary: is_binary(raw),
    bytes: raw
  )

proc getRepoCommits*(repoDir, rawRef, rawPath, defaultBranch: string,
    limit: int = 30, offset: int = 0): CommitListView {.gcsafe.} =
  let pathKey = if rawPath.len > 0: parseRepoPath(rawPath, allowEmpty = true) else: ""
  let filterKey = if pathKey == ".": "" else: pathKey
  let resolved = resolveRepoRef(repoDir, rawRef, defaultBranch)
  let clampedLimit = max(1, min(limit, MaxCommitsLimit))
  let clampedOffset = max(0, offset)
  result.ref_name = resolved.refName
  result.commit_oid = resolved.commitOid
  result.path = displayPath(filterKey)
  if resolved.empty:
    result.empty = true
    return
  let walked = walk_commits(resolved.commitOid, repoDir, filterKey, clampedOffset + clampedLimit + 1)
  if walked.error.len > 0:
    raise errNotFound("ref.not_found", walked.error)
  if clampedOffset < walked.items.len:
    let stopIdx = min(walked.items.len, clampedOffset + clampedLimit)
    for i in clampedOffset ..< stopIdx:
      result.items.add(toCommitSummary(walked.items[i].oid, walked.items[i].commit))
    result.has_more = walked.items.len > stopIdx

proc getRepoCommitDetail*(repoDir, oidRef: string): CommitDetailView {.gcsafe.} =
  let trimmed = oidRef.strip()
  if trimmed.len == 0 or not dirExists(repoDir):
    raise errNotFound("ref.not_found", "commit not found")
  let loaded = load_ref(trimmed, repoDir)
  if loaded.error.len > 0:
    raise errNotFound("ref.not_found", loaded.error)
  let diffed = diff_commit_files(repoDir, loaded.commit)
  if diffed.error.len > 0:
    raise errNotFound("ref.not_found", diffed.error)
  var files: seq[CommitFileDiffDto] = @[]
  var totalAdd = 0
  var totalDel = 0
  for f in diffed.files:
    totalAdd += f.additions
    totalDel += f.deletions
    files.add(CommitFileDiffDto(
      path: displayPath(f.path),
      status: f.status,
      old_oid: f.oldOid,
      new_oid: f.newOid,
      old_mode: f.oldMode,
      new_mode: f.newMode,
      additions: f.additions,
      deletions: f.deletions,
      binary: f.binary,
      patch: f.patch
    ))
  CommitDetailView(
    oid: loaded.oid,
    short_oid: shortOid(loaded.oid),
    subject: commit_subject(loaded.commit.commitMessage),
    message: loaded.commit.commitMessage,
    author_name: loaded.commit.authorName,
    author_email: loaded.commit.authorEmail,
    timestamp: loaded.commit.timestamp,
    parents: loaded.commit.parents,
    files_changed: files.len,
    additions: totalAdd,
    deletions: totalDel,
    files: files
  )

proc getRepoBlame*(repoDir, rawRef, rawPath, defaultBranch: string): BlameView {.gcsafe.} =
  let pathKey = parseRepoPath(rawPath, allowEmpty = false)
  let resolved = resolveRepoRef(repoDir, rawRef, defaultBranch)
  if resolved.empty:
    raise errNotFound("blob.not_found", "file not found: " & displayPath(pathKey))
  let blamed = get_blame(repoDir, pathKey, resolved.commitOid)
  if blamed.error.len > 0:
    if "path not found" in blamed.error or "blob not found" in blamed.error:
      raise errNotFound("blob.not_found", blamed.error)
    if "ref not found" in blamed.error or "commit not found" in blamed.error:
      raise errNotFound("ref.not_found", blamed.error)
    raise errBadRequest("path.invalid", blamed.error)
  result.ref_name = resolved.refName
  result.commit_oid = resolved.commitOid
  result.path = displayPath(pathKey)
  result.is_binary = blamed.binary
  for ln in blamed.lines:
    result.lines.add(BlameLineDto(
      commit_oid: ln.commitOid,
      short_oid: shortOid(ln.commitOid),
      author_name: ln.authorName,
      author_email: ln.authorEmail,
      timestamp: ln.timestamp,
      line_no: ln.lineNo,
      text: ln.text
    ))

proc getRepoGrep*(repoDir, rawRef, query, rawPath, defaultBranch: string,
    ignoreCase: bool = false, literal: bool = false): GrepView {.gcsafe.} =
  let q = query
  if q.len == 0 or q.len > 256:
    raise errBadRequest("input.invalid", "search query must be 1..256 bytes")
  var paths: seq[string] = @[]
  if rawPath.len > 0:
    let k = parseRepoPath(rawPath, allowEmpty = true)
    if k != ".":
      paths.add(k)
  let resolved = resolveRepoRef(repoDir, rawRef, defaultBranch)
  result.ref_name = resolved.refName
  result.commit_oid = resolved.commitOid
  result.query = q
  if resolved.empty:
    return
  let found = run_grep(repoDir, q, resolved.commitOid, paths, ignoreCase, literal)
  if found.error.len > 0:
    if "invalid pattern" in found.error or "pattern too complex" in found.error:
      raise errBadRequest("input.invalid", found.error)
    if "ref not found" in found.error:
      raise errNotFound("ref.not_found", found.error)
    raise errBadRequest("input.invalid", found.error)
  for m in found.matches:
    if result.matches.len >= MaxGrepMatches:
      result.truncated = true
      break
    result.matches.add(GrepMatchDto(
      path: displayPath(m.path),
      line_no: m.lineNo,
      text: m.text
    ))
  for bp in found.binaryPaths:
    result.binary_paths.add(displayPath(bp))
