import std/[httpclient, json, net, os, osproc, strtabs, strutils, tables, times, unittest]

import helpers
import ../cli/data
import ../lib/[filehasher, indexcodec, repopath, serializeinteractions, statcache, treestore]
import ../TYPEDEFS/[commitObj, indexObj]

buildBinaries()

let globalDir = makeSandbox()
putEnv("FORREST_GLOBAL_CONFIG", globalDir / "global.json")
writeFile(globalDir / "global.json", "{}\n")

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc runCliEnv(dir: string, envExtra: openArray[(string, string)],
    cmd: varargs[string]): RunResult =
  var argv: seq[string] = @[]
  for part in cmd:
    argv.add(part)
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env.del("FORREST_TOKEN")
  for (k, v) in envExtra:
    env[k] = v
  var p = startProcess(cliBin(), workingDir = dir, args = argv, env = env,
    options = {poStdErrToStdOut})
  result.output = readToEof(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc countFilesUnder(dir: string): int =
  if not dirExists(dir):
    return 0
  for kind, path in walkDir(dir):
    if kind == pcDir:
      result += countFilesUnder(path)
    elif kind == pcFile:
      inc result

proc countTmpFiles(dir: string): int =
  if not dirExists(dir):
    return 0
  for kind, path in walkDir(dir):
    if kind == pcDir:
      result += countTmpFiles(path)
    elif kind == pcFile and ".tmp." in extractFilename(path):
      inc result

proc canCreateSymlinks(): bool =
  when defined(posix):
    true
  else:
    let probe = makeSandbox()
    defer: remove_dir_safe(probe)
    try:
      create_symlink_entry("target", probe / "lnk")
      symlinkExists(probe / "lnk") and read_symlink_target(probe / "lnk") == "target"
    except CatchableError:
      false

proc backdateAndRefresh(dir, repoDir: string, relPaths: seq[string]) =
  let oldTime = getTime() - initDuration(seconds = 10)
  for rel in relPaths:
    let p = dir / rel
    if fileExists(p) and not symlinkExists(p):
      setLastModificationTime(p, oldTime)
  var cache = load_statcache(repoDir)
  for rel in relPaths:
    let key = "./" & rel.replace('\\', '/')
    let p = dir / rel
    let h = hash_worktree_entry(p)
    record_stat(cache, key, p, h.oid, h.mode)
  save_statcache(repoDir, cache)

proc pickFreePort(): int =
  let sock = newSocket()
  sock.bindAddr(Port(0), "127.0.0.1")
  let (_, p) = sock.getLocalAddr()
  sock.close()
  int(p)

proc httpReq(baseUrl, meth, path: string, body: string = "",
    cookie: string = "", csrf: string = "", bearer: string = ""): Response =
  let client = newHttpClient(timeout = 30_000)
  defer: client.close()
  var hdrs = newHttpHeaders()
  if body.len > 0:
    hdrs["Content-Type"] = "application/json"
  if cookie.len > 0:
    hdrs["Cookie"] = cookie
  if csrf.len > 0:
    hdrs["X-CSRF-Token"] = csrf
  if bearer.len > 0:
    hdrs["Authorization"] = "Bearer " & bearer
  let hm = case meth
    of "POST": HttpPost
    of "PATCH": HttpPatch
    of "DELETE": HttpDelete
    else: HttpGet
  client.request(baseUrl & path, httpMethod = hm, body = body, headers = hdrs)

proc extractCookie(resp: Response): string =
  if not resp.headers.hasKey("set-cookie"):
    return ""
  for raw in seq[string](resp.headers["set-cookie"]):
    for part in raw.split(';'):
      let t = part.strip()
      if t.startsWith("forrest_session="):
        return t
  ""

proc startWebServer(dataDir: string): tuple[procHandle: Process, baseUrl: string] =
  let port = pickFreePort()
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["FORREST_LISTEN_ADDR"] = "127.0.0.1"
  env["FORREST_LISTEN_PORT"] = $port
  env["FORREST_DATA_DIR"] = dataDir
  env["FORREST_STORE"] = "sqlite"
  env["FORREST_SECRET_KEY"] = "0123456789abcdef0123456789abcdef0123456789"
  env["FORREST_RATE_LIMIT_RPM"] = "0"
  env["FORREST_WEB_DIR"] = repoRoot() / "web"
  let p = startProcess(webBin(), workingDir = repoRoot(), args = @["serve"],
    env = env, options = {poStdErrToStdOut})
  let baseUrl = "http://127.0.0.1:" & $port
  var ready = false
  for _ in 0 ..< 60:
    try:
      let r = httpReq(baseUrl, "GET", "/healthz")
      if r.code == Http200:
        ready = true
        break
    except CatchableError:
      discard
    sleep(100)
  doAssert ready, "Forrest-web failed to start"
  (p, baseUrl)

proc populateScaleTree(dir: string, withSymlinks: bool): int =
  ## Populates 2,500 nested regular files (25 x 10 x 10) with duplicate blobs
  ## plus file, directory, and dangling symlinks when supported on the host OS.
  const DupPayload = "shared-license-header-for-dedup\n"
  for p in 0 ..< 25:
    let pkg = "pkg_" & align($p, 2, '0')
    for s in 0 ..< 10:
      let subDir = dir / pkg / ("sub_" & $s)
      createDir(subDir)
      for f in 0 ..< 10:
        let body = if (f mod 5) == 0: DupPayload
                   else: "pkg=" & $p & " sub=" & $s & " file=" & $f & "\n"
        writeFile(subDir / ("file_" & $f & ".txt"), body)
        inc result
  if withSymlinks:
    createDir(dir / "links")
    createDir(dir / "scripts" / "dtc" / "include-prefixes")
    create_symlink_entry("../pkg_00/sub_0/file_1.txt", dir / "links" / "file_link")
    create_symlink_entry("../../../pkg_01/sub_1", dir / "scripts" / "dtc" / "include-prefixes" / "arm")
    create_symlink_entry("../../../pkg_02/sub_2", dir / "scripts" / "dtc" / "include-prefixes" / "riscv")
    create_symlink_entry("does/not/exist/target", dir / "links" / "dangling_link")
    result += 4

suite "Phase 17 large-worktree scale & symlink regression suite":
  test "2500-file nested tree with symlinks, statcache, O(depth) commit, checkout, stash, clean, sparse & HTTP sync":
    let symlinksOk = canCreateSymlinks()
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    let totalEntries = populateScaleTree(dir, symlinksOk)
    check totalEntries == (if symlinksOk: 2504 else: 2500)

    # 1. Cold parallel add + binary index + symlink mode verification
    let addRes = go(dir, "add", ".")
    check addRes.exitCode == 0
    check fileExists(repo / "serialized" / "index.bin")
    check not fileExists(repo / "serialized" / "index.json")
    check countTmpFiles(repo / "objects") == 0
    let idx = return_index_as_table(repo)
    check idx.len == totalEntries
    # Duplicate blobs (20% of 2500 = 500 files sharing 1 blob) deduplicate in objects/
    let objCount = countFilesUnder(repo / "objects")
    check objCount < totalEntries - 400
    if symlinksOk:
      check idx["./links/file_link"].mode == modeSymlink
      check idx["./links/file_link"].oid == hash_contents_for_OID("../pkg_00/sub_0/file_1.txt")
      check idx["./scripts/dtc/include-prefixes/arm"].mode == modeSymlink
      check idx["./scripts/dtc/include-prefixes/arm"].oid == hash_contents_for_OID("../../../pkg_01/sub_1")
      check idx["./links/dangling_link"].mode == modeSymlink
      check idx["./links/dangling_link"].oid == hash_contents_for_OID("does/not/exist/target")

    # 2. Status while everything is staged
    let stStaged = go(dir, "status")
    check stStaged.exitCode == 0
    check stStaged.output.count("  new: ./") == totalEntries

    # 3. Initial Merkle commit: compact <1KB header, 0 lazy history shards, no Forrest.json
    let c1Res = go(dir, "commit", "-m", "initial 2500+ scale tree")
    check c1Res.exitCode == 0
    let c1Oid = c1Res.output.strip()
    check isOid(c1Oid)
    check get_commit_objects(c1Oid, repo).len < 1024
    let c1Obj = load_commit_obj(c1Oid, repo)
    check c1Obj.treeOid.len == 64
    check c1Obj.commitContent.len == 0
    check c1Obj.changes.len == 0
    check c1Obj.changedCount == totalEntries
    check not fileExists(repo / "serialized" / "Forrest.json")
    check countFilesUnder(repo / "histories") == 0
    let treesAfterC1 = countFilesUnder(repo / "trees")
    check treesAfterC1 >= 276 # root + 25 pkg + 250 sub (+ symlink dirs)
    let treeLeaf = lookup_tree_entry(repo, c1Obj.treeOid, "./pkg_07/sub_4/file_2.txt")
    check treeLeaf.found and treeLeaf.mode == modeRegular
    if symlinksOk:
      let symLeaf = lookup_tree_entry(repo, c1Obj.treeOid, "./scripts/dtc/include-prefixes/arm")
      check symLeaf.found and symLeaf.mode == modeSymlink

    # 4. Clean status + stat-cache zero-rehash invariant
    let stClean = go(dir, "status")
    check stClean.exitCode == 0
    check "  new:" notin stClean.output
    check "  modified:" notin stClean.output
    check "  deleted:" notin stClean.output

    let probeRel = "pkg_12/sub_5/file_5.txt"
    let racyRel = "pkg_03/sub_2/file_1.txt"
    backdateAndRefresh(dir, repo, @[probeRel, racyRel])
    var sc = load_statcache(repo)
    let hitCheck = resolve_worktree_oid(sc, "./" & probeRel, dir / probeRel)
    check hitCheck.error.len == 0
    check not hitCheck.hashed

    when defined(posix):
      if getEnv("USER") != "root":
        let locked = dir / probeRel
        setFilePermissions(locked, {})
        defer:
          if fileExists(locked):
            setFilePermissions(locked, {fpUserRead, fpUserWrite})
        var readable = true
        try:
          discard readFile(locked)
        except CatchableError:
          readable = false
        if not readable:
          let stNoRead = go(dir, "status")
          check stNoRead.exitCode == 0
          check "modified: ./" & probeRel notin stNoRead.output
          check "cannot read" notin stNoRead.output
          let dfNoRead = go(dir, "diff")
          check dfNoRead.exitCode == 0
          check dfNoRead.output.strip().len == 0
        setFilePermissions(locked, {fpUserRead, fpUserWrite})

    # 5. Same-tick racy-mtime edit with identical byte length is detected
    let racyPath = dir / racyRel
    let origRacy = readFile(racyPath)
    let modRacy = "X" & origRacy[1 .. ^1]
    check modRacy.len == origRacy.len
    let cacheBefore = load_statcache(repo)
    writeFile(racyPath, modRacy)
    let stNow = lstat_entry(racyPath)
    var forced = cacheBefore
    forced.writtenSec = stNow.mtimeSec
    forced.writtenNsec = stNow.mtimeNsec
    forced.entries["./" & racyRel] = StatCacheEntry(
      oid: hash_contents_for_OID(origRacy),
      mode: modeRegular,
      size: stNow.size,
      mtimeSec: stNow.mtimeSec,
      mtimeNsec: stNow.mtimeNsec,
      ino: stNow.ino,
      dev: stNow.dev)
    write_file_atomic(statcache_path(repo), encode_statcache_bin(forced))
    setLastModificationTime(statcache_path(repo), initTime(stNow.mtimeSec, stNow.mtimeNsec))
    check ("modified: ./" & racyRel) in go(dir, "status").output
    check ("+" & modRacy.strip()) in go(dir, "diff").output
    # Restore racy file before continuing
    writeFile(racyPath, origRacy)

    # 6. 1-file edit: diff (unscoped + path-scoped), add, O(depth) commit (<10 shard writes), log
    let editRel = "pkg_07/sub_4/file_2.txt"
    let origEdit = readFile(dir / editRel)
    writeFile(dir / editRel, origEdit & "/* scale-bench-touch */\n")

    let stDirty = go(dir, "status")
    check stDirty.exitCode == 0
    check ("modified: ./" & editRel) in stDirty.output

    let dfUnscoped = go(dir, "diff")
    check dfUnscoped.exitCode == 0
    check "+/* scale-bench-touch */" in dfUnscoped.output

    let dfScoped = go(dir, "diff", editRel)
    check dfScoped.exitCode == 0
    check "+/* scale-bench-touch */" in dfScoped.output

    check go(dir, "add", editRel).exitCode == 0
    let c2Res = go(dir, "commit", "-m", "edit one nested file")
    check c2Res.exitCode == 0
    let c2Oid = c2Res.output.strip()
    check get_commit_objects(c2Oid, repo).len < 1024
    let newTrees = countFilesUnder(repo / "trees") - treesAfterC1
    let newHists = countFilesUnder(repo / "histories")
    check newTrees == 3 # root, pkg_07, pkg_07/sub_4
    check newHists == 1 # ./pkg_07/sub_4/file_2.txt
    check (newTrees + newHists) < 10

    let logRes = go(dir, "log", "--oneline", "--limit=5")
    check logRes.exitCode == 0
    check "edit one nested file" in logRes.output
    check "initial 2500+ scale tree" in logRes.output

    let dfCommit = go(dir, "diff", "--from=HEAD~1", "--to=HEAD", editRel)
    check dfCommit.exitCode == 0
    check "+/* scale-bench-touch */" in dfCommit.output

    # 7. Checkout, stash push/pop, and clean -fd (including untracked directory symlink safety)
    check go(dir, "checkout", "--create", "--tag=feat").exitCode == 0
    let stashRel = "pkg_08/sub_3/file_1.txt"
    let origStash = readFile(dir / stashRel)
    writeFile(dir / stashRel, origStash & "stashed line\n")
    check go(dir, "stash", "push", "-m", "scale wip").exitCode == 0
    check readFile(dir / stashRel) == origStash
    check "  modified:" notin go(dir, "status").output
    check go(dir, "stash", "pop").exitCode == 0
    check readFile(dir / stashRel) == origStash & "stashed line\n"
    check go(dir, "add", stashRel).exitCode == 0
    check go(dir, "commit", "-m", "feat branch edit").exitCode == 0

    check go(dir, "checkout", "--tag=main").exitCode == 0
    check readFile(dir / stashRel) == origStash
    if symlinksOk:
      check symlinkExists(dir / "scripts" / "dtc" / "include-prefixes" / "arm")
      check read_symlink_target(dir / "scripts" / "dtc" / "include-prefixes" / "arm") == "../../../pkg_01/sub_1"

    createDir(dir / "untracked_dir" / "nested")
    writeFile(dir / "untracked_dir" / "nested" / "junk.txt", "junk\n")
    if symlinksOk:
      create_symlink_entry("pkg_00/sub_0", dir / "untracked_dir_link")
    let cleanRes = go(dir, "clean", "-fd")
    check cleanRes.exitCode == 0
    check not dirExists(dir / "untracked_dir")
    if symlinksOk:
      check not symlinkExists(dir / "untracked_dir_link")
      check fileExists(dir / "pkg_00" / "sub_0" / "file_1.txt")

    # 8. Local clone_file_sparse fetches only the requested file's blobs, not all 2,500
    let localSparse = makeSandbox()
    defer: remove_dir_safe(localSparse)
    check go(localSparse, "clone_file_sparse", "--remoterepotag=" & repo,
      "--fileandpath=" & editRel).exitCode == 0
    check readFile(localSparse / editRel) == origEdit & "/* scale-bench-touch */\n"
    check not fileExists(localSparse / "pkg_00" / "sub_0" / "file_1.txt")
    check countFilesUnder(localSparse / ".Forrest" / "objects") <= 4
    let spHist = go(localSparse, "show_oid_history", "--fileandpath=" & editRel)
    check hash_contents_for_OID(origEdit) in spHist.output
    check hash_contents_for_OID(origEdit & "/* scale-bench-touch */\n") in spHist.output

    # 9. -d:forrestWeb HTTP sync: chunked push of 2500+ files + symlinks, incremental push, web views, sparse & pull
    let dataDir = makeSandbox()
    defer: remove_dir_safe(dataDir)
    let srv = startWebServer(dataDir)
    defer:
      srv.procHandle.kill()
      discard srv.procHandle.waitForExit()

    let reg = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"alice","email":"alice@scale.local","password":"alicepassword123"}""")
    check reg.code == Http201
    let cookie = extractCookie(reg)
    let csrf = parseJson(reg.body)["csrf_token"].getStr()
    let tokResp = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"cli","scopes":["repo:read","repo:write"],"expires_days":0}""",
      cookie = cookie, csrf = csrf)
    check tokResp.code == Http201
    let pat = parseJson(tokResp.body)["token"].getStr()
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"scale","description":"2500+ scale sync","is_private":false}""",
      cookie = cookie, csrf = csrf).code == Http201

    let remoteUrl = srv.baseUrl & "/api/v1/repos/alice/scale"
    check go(dir, "set_remote", "-r", "origin", "--remoteorigin=" & remoteUrl).exitCode == 0
    let push1 = runCliEnv(dir, [("FORREST_TOKEN", pat)], "push", "origin", "main")
    check push1.exitCode == 0

    # Web /tree & /blob reflect 2500+ tree and symlinks cleanly
    let treeResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/scale/tree?ref=main&path=pkg_07/sub_4")
    check treeResp.code == Http200
    check parseJson(treeResp.body)["entries"].len == 10
    if symlinksOk:
      let symTree = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/scale/tree?ref=main&path=scripts/dtc/include-prefixes")
      check symTree.code == Http200
      let symEntries = parseJson(symTree.body)["entries"]
      check symEntries.len == 2
      check symEntries[0]["kind"].getStr() == "symlink"

    let blobResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/scale/blob?ref=main&path=" & editRel)
    check blobResp.code == Http200
    let blobJ = parseJson(blobResp.body)
    check "scale-bench-touch" in blobJ["content"].getStr()
    check blobJ["history"].len == 2

    # HTTP clone_file_sparse fetches only the requested file (and symlink when enabled)
    let httpSparse = makeSandbox()
    defer: remove_dir_safe(httpSparse)
    let sparsePaths = if symlinksOk: editRel & ",scripts/dtc/include-prefixes/arm" else: editRel
    check go(httpSparse, "clone_file_sparse", "--remoterepotag=" & remoteUrl,
      "--fileandpath=" & sparsePaths).exitCode == 0
    check readFile(httpSparse / editRel) == origEdit & "/* scale-bench-touch */\n"
    check not fileExists(httpSparse / "pkg_00" / "sub_0" / "file_1.txt")
    check countFilesUnder(httpSparse / ".Forrest" / "objects") <= 6
    if symlinksOk:
      check symlinkExists(httpSparse / "scripts" / "dtc" / "include-prefixes" / "arm")
      check read_symlink_target(httpSparse / "scripts" / "dtc" / "include-prefixes" / "arm") == "../../../pkg_01/sub_1"

    # Incremental 1-file push + pull into a fresh repo
    let pullDir = makeSandbox()
    defer: remove_dir_safe(pullDir)
    check go(pullDir, "init").exitCode == 0
    check go(pullDir, "set_remote", "-r", "origin", "--remoteorigin=" & remoteUrl).exitCode == 0
    check runCliEnv(pullDir, [("FORREST_TOKEN", pat)], "pull", "origin", "main").exitCode == 0
    check readFile(pullDir / editRel) == origEdit & "/* scale-bench-touch */\n"

    writeFile(dir / editRel, origEdit & "/* second-incremental-touch */\n")
    check go(dir, "add", editRel).exitCode == 0
    check go(dir, "commit", "-m", "second incremental edit").exitCode == 0
    check runCliEnv(dir, [("FORREST_TOKEN", pat)], "push", "origin", "main").exitCode == 0
    check runCliEnv(pullDir, [("FORREST_TOKEN", pat)], "pull", "origin", "main").exitCode == 0
    check readFile(pullDir / editRel) == origEdit & "/* second-incremental-touch */\n"
