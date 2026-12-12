import std/[httpclient, json, net, os, osproc, strtabs, strutils, tables, unittest]

import jsony

import helpers
import ../cli/data
import ../lib/[filehasher, repopath, serializeinteractions, treestore]
import ../TYPEDEFS/[commitObj, indexObj]

buildBinaries()

let globalDir = makeSandbox()
putEnv("FORREST_GLOBAL_CONFIG", globalDir / "global.json")
writeFile(globalDir / "global.json", "{}\n")

proc pickFreePort(): int =
  let sock = newSocket()
  sock.bindAddr(Port(0), "127.0.0.1")
  let (_, p) = sock.getLocalAddr()
  sock.close()
  int(p)

proc toHttpMethod(m: string): HttpMethod =
  case m
  of "GET": HttpGet
  of "POST": HttpPost
  of "PUT": HttpPut
  of "PATCH": HttpPatch
  of "DELETE": HttpDelete
  else: HttpGet

proc httpReq(baseUrl, meth, path: string, body = "", cookie = "", csrf = "", bearer = ""): Response =
  let client = newHttpClient(timeout = 10_000)
  defer: client.close()
  var hdrs = newHttpHeaders()
  if body.len > 0: hdrs["Content-Type"] = "application/json"
  if cookie.len > 0: hdrs["Cookie"] = cookie
  if csrf.len > 0: hdrs["X-CSRF-Token"] = csrf
  if bearer.len > 0: hdrs["Authorization"] = "Bearer " & bearer
  client.request(baseUrl & path, httpMethod = toHttpMethod(meth), body = body, headers = hdrs)

proc extractSessionCookie(resp: Response): string =
  if not resp.headers.hasKey("set-cookie"): return ""
  for raw in seq[string](resp.headers["set-cookie"]):
    for part in raw.split(';'):
      if part.strip().startsWith("forrest_session="): return part.strip()
  ""

proc runCli(dir: string, envExtra: openArray[(string, string)], cmd: varargs[string]): RunResult =
  var argv: seq[string] = @[]
  for part in cmd: argv.add(part)
  var env = newStringTable()
  for k, v in envPairs(): env[k] = v
  env.del("FORREST_TOKEN")
  for (k, v) in envExtra: env[k] = v
  var p = startProcess(cliBin(), workingDir = dir, args = argv, env = env, options = {poStdErrToStdOut})
  result.output = readToEof(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc go(dir: string, cmd: varargs[string]): RunResult = runCli(dir, [], cmd)
proc goTok(dir, token: string, cmd: varargs[string]): RunResult =
  runCli(dir, [("FORREST_TOKEN", token)], cmd)

proc startWebServer(dataDir: string): tuple[procHandle: Process, baseUrl: string] =
  let port = pickFreePort()
  var env = newStringTable()
  for k, v in envPairs(): env[k] = v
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
  for _ in 0 ..< 100:
    try:
      if httpReq(baseUrl, "GET", "/healthz").code == Http200:
        ready = true
        break
    except CatchableError: discard
    sleep(50)
  doAssert ready, "Forrest-web server did not become ready on " & baseUrl
  (p, baseUrl)

proc stopWebServer(p: Process) =
  try: p.terminate()
  except CatchableError: discard
  discard p.waitForExit()
  p.close()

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

if canCreateSymlinks():
  suite "symlink tracking (mode 120000)":
    test "directory, file, and dangling symlinks stage, commit, diff, blame, and grep cleanly":
      let dir = makeSandbox()
      defer: remove_dir_safe(dir)
      check go(dir, "init").exitCode == 0
      createDir(dir / "arch" / "arm" / "boot" / "dts")
      writeFile(dir / "arch" / "arm" / "boot" / "dts" / "board.dts", "/dts-v1/;\n")
      createDir(dir / "scripts" / "dtc" / "include-prefixes")
      create_symlink_entry("../../../arch/arm/boot/dts",
        dir / "scripts" / "dtc" / "include-prefixes" / "arm")
      writeFile(dir / "README", "hello kernel\n")
      create_symlink_entry("README", dir / "AGENTS.md")
      create_symlink_entry("does/not/exist", dir / "dangling")

      let addRes = go(dir, "add", ".")
      check addRes.exitCode == 0
      let st1 = go(dir, "status")
      check st1.exitCode == 0
      check "new: ./AGENTS.md" in st1.output
      check "new: ./dangling" in st1.output
      check "new: ./scripts/dtc/include-prefixes/arm" in st1.output
      check "./scripts/dtc/include-prefixes/arm/board.dts" notin st1.output

      let c1 = go(dir, "commit", "-m", "track symlinks")
      check c1.exitCode == 0
      let oid1 = c1.output.strip()
      check isOid(oid1)

      let repo = dir / ".Forrest"
      let cObj = load_commit_obj(oid1, repo)
      check cObj.treeOid.len == 64
      let eAgents = lookup_commit_entry(repo, cObj, "./AGENTS.md")
      let eDangling = lookup_commit_entry(repo, cObj, "./dangling")
      let eArm = lookup_commit_entry(repo, cObj, "./scripts/dtc/include-prefixes/arm")
      let eReadme = lookup_commit_entry(repo, cObj, "./README")
      check eAgents.found and eAgents.mode == modeSymlink
      check eDangling.found and eDangling.mode == modeSymlink
      check eArm.found and eArm.mode == modeSymlink
      check eReadme.found and eReadme.mode == modeRegular
      check eAgents.oid == hash_contents_for_OID("README")
      check eDangling.oid == hash_contents_for_OID("does/not/exist")
      check eArm.oid == hash_contents_for_OID("../../../arch/arm/boot/dts")

      let showRes = go(dir, "show", "--oid=" & oid1)
      check showRes.exitCode == 0
      check "new file mode 120000" in showRes.output
      check "+../../../arch/arm/boot/dts" in showRes.output

      # Editing README must NOT mark AGENTS.md as modified
      writeFile(dir / "README", "hello kernel v2\n")
      let st2 = go(dir, "status")
      check st2.exitCode == 0
      check "modified: ./README" in st2.output
      check "AGENTS.md" notin st2.output

      # Changing symlink target IS detected in status and diff
      remove_worktree_entry(dir / "AGENTS.md")
      create_symlink_entry("arch/arm/boot/dts/board.dts", dir / "AGENTS.md")
      let diffLink = go(dir, "diff", "AGENTS.md")
      check diffLink.exitCode == 0
      check "-README" in diffLink.output
      check "+arch/arm/boot/dts/board.dts" in diffLink.output

      # grep skips 120000 symlinks; blame handles 120000 cleanly
      let grepRes = go(dir, "grep", "does/not/exist")
      check grepRes.exitCode == 0
      check grepRes.output.strip().len == 0
      let blameRes = go(dir, "blame", "AGENTS.md")
      check blameRes.exitCode == 0
      check "README" in blameRes.output

    test "mode transitions, symlink-to-directory checkout, stash, mv, rm, and merge":
      let dir = makeSandbox()
      defer: remove_dir_safe(dir)
      check go(dir, "init").exitCode == 0
      createDir(dir / "targetdir")
      writeFile(dir / "targetdir" / "keep.txt", "keep\n")
      writeFile(dir / "flip", "README")
      create_symlink_entry("targetdir", dir / "node")
      check go(dir, "add", ".").exitCode == 0
      let c1 = go(dir, "commit", "-m", "initial").output.strip()
      check isOid(c1)

      # Replace regular file "flip" containing "README" with symlink -> "README" (same OID, different mode)
      removeFile(dir / "flip")
      create_symlink_entry("README", dir / "flip")
      let stFlip = go(dir, "status")
      check stFlip.exitCode == 0
      check "modified: ./flip" in stFlip.output
      let diffFlip = go(dir, "diff", "flip")
      check diffFlip.exitCode == 0
      check "old mode 100644" in diffFlip.output
      check "new mode 120000" in diffFlip.output

      # Stash push/pop preserves symlink mode transition
      check go(dir, "stash", "push").exitCode == 0
      check not symlinkExists(dir / "flip")
      check readFile(dir / "flip") == "README"
      check go(dir, "stash", "pop").exitCode == 0
      check symlinkExists(dir / "flip")
      check read_symlink_target(dir / "flip") == "README"

      check go(dir, "add", "flip").exitCode == 0
      check isOid(go(dir, "commit", "-m", "flip to symlink").output.strip())

      # Symlink-to-directory transition across branches
      check go(dir, "checkout", "--create", "--tag=as-dir").exitCode == 0
      remove_worktree_entry(dir / "node")
      createDir(dir / "node")
      writeFile(dir / "node" / "inside.txt", "real dir\n")
      check go(dir, "add", ".").exitCode == 0
      check isOid(go(dir, "commit", "-m", "node is now dir").output.strip())

      check go(dir, "checkout", "--tag=main").exitCode == 0
      check symlinkExists(dir / "node")
      check read_symlink_target(dir / "node") == "targetdir"
      check readFile(dir / "targetdir" / "keep.txt") == "keep\n"

      check go(dir, "checkout", "--tag=as-dir").exitCode == 0
      check not symlinkExists(dir / "node")
      check readFile(dir / "node" / "inside.txt") == "real dir\n"
      check readFile(dir / "targetdir" / "keep.txt") == "keep\n"

      # mv and rm on symlinks keep target untouched
      check go(dir, "checkout", "--tag=main").exitCode == 0
      check go(dir, "mv", "node", "moved-node").exitCode == 0
      check not symlinkExists(dir / "node")
      check symlinkExists(dir / "moved-node")
      check read_symlink_target(dir / "moved-node") == "targetdir"
      check isOid(go(dir, "commit", "-m", "mv symlink").output.strip())
      check go(dir, "rm", "moved-node").exitCode == 0
      check not symlinkExists(dir / "moved-node")
      check readFile(dir / "targetdir" / "keep.txt") == "keep\n"
      check go(dir, "restore", "--staged", "--worktree", "moved-node").exitCode == 0
      check symlinkExists(dir / "moved-node")
      check read_symlink_target(dir / "moved-node") == "targetdir"

      # 3-way merge propagates new symlink from branch
      check go(dir, "checkout", "--create", "--tag=add-link").exitCode == 0
      create_symlink_entry("targetdir/keep.txt", dir / "merged-link")
      check go(dir, "add", "merged-link").exitCode == 0
      check isOid(go(dir, "commit", "-m", "add symlink on branch").output.strip())
      check go(dir, "checkout", "--tag=main").exitCode == 0
      writeFile(dir / "other.txt", "main edit\n")
      check go(dir, "add", "other.txt").exitCode == 0
      check isOid(go(dir, "commit", "-m", "main edit").output.strip())
      let mRes = go(dir, "merge", "--tag=add-link")
      check mRes.exitCode == 0
      check "merge staged" in mRes.output
      check symlinkExists(dir / "merged-link")
      check read_symlink_target(dir / "merged-link") == "targetdir/keep.txt"
      let mCommitOid = go(dir, "commit", "-m", "finish merge").output.strip()
      check isOid(mCommitOid)
      check lookup_commit_entry(dir / ".Forrest",
        load_commit_obj(mCommitOid, dir / ".Forrest"), "./merged-link").mode == modeSymlink

    test "clean -fd unlinks directory symlinks without touching target contents":
      let dir = makeSandbox()
      defer: remove_dir_safe(dir)
      check go(dir, "init").exitCode == 0
      createDir(dir / "keepdir")
      writeFile(dir / "keepdir" / "precious.txt", "do not delete\n")
      check go(dir, "add", "keepdir/precious.txt").exitCode == 0
      check isOid(go(dir, "commit", "-m", "keep").output.strip())

      create_symlink_entry("keepdir", dir / "untracked-dir-link")
      createDir(dir / "untracked-real-dir")
      create_symlink_entry("../keepdir", dir / "untracked-real-dir" / "nested-link")
      create_symlink_entry("missing-target", dir / "untracked-dangling")

      let cln = go(dir, "clean", "-fd")
      check cln.exitCode == 0
      check not symlinkExists(dir / "untracked-dir-link")
      check not dirExists(dir / "untracked-real-dir")
      check not symlinkExists(dir / "untracked-dangling")
      check fileExists(dir / "keepdir" / "precious.txt")
      check readFile(dir / "keepdir" / "precious.txt") == "do not delete\n"

    test "checkout refuses symlink-escape commits and untracked symlink ancestors":
      let outer = makeSandbox()
      defer: remove_dir_safe(outer)
      let dir = outer / "repo"
      let outsideDir = outer / "outside"
      createDir(dir)
      createDir(outsideDir)
      check go(dir, "init").exitCode == 0
      writeFile(dir / "safe.txt", "ok\n")
      check go(dir, "add", "safe.txt").exitCode == 0
      let safeOid = go(dir, "commit", "-m", "safe").output.strip()
      check isOid(safeOid)

      # Case A: malicious commit containing symlink `./evil -> outsideDir` AND `./evil/pwned.txt`
      let repo = dir / ".Forrest"
      let linkOid = hash_contents_for_OID(outsideDir)
      let fileOid = hash_contents_for_OID("pwned\n")
      write_object_raw(linkOid, outsideDir, repo)
      write_object_raw(fileOid, "pwned\n", repo)
      var snap = initTable[string, seq[string]]()
      snap["./evil"] = @[linkOid]
      snap["./evil/pwned.txt"] = @[fileOid]
      var modes = initTable[string, string]()
      modes["./evil"] = modeSymlink
      let evilCommit = COMMIT(
        commitMessage: "malicious",
        authorName: "Eve",
        authorEmail: "eve@example.com",
        timestamp: "2026-12-11T00:00:00Z",
        commitContent: snap,
        changes: snap,
        modes: modes,
        parents: @[safeOid])
      let evilOid = write_commit_objects(evilCommit.toJson(), repo)
      var branches = return_branches_as_table(repo)
      branches["evil"] = evilOid
      serialize_and_write_branch(branches, repo)

      let coEvil = go(dir, "checkout", "--tag=evil")
      check coEvil.exitCode == QuitFailure
      check "symlink ancestor" in coEvil.output
      check not fileExists(outsideDir / "pwned.txt")

      let coCommitEvil = go(dir, "checkout_commit", "--oid=" & evilOid)
      check coCommitEvil.exitCode == QuitFailure
      check "symlink ancestor" in coCommitEvil.output
      check not fileExists(outsideDir / "pwned.txt")

      # Case B: legitimate branch writes `./sub/file.txt`, worktree has untracked symlink `sub -> outsideDir`
      check go(dir, "checkout", "--create", "--tag=with-sub").exitCode == 0
      createDir(dir / "sub")
      writeFile(dir / "sub" / "file.txt", "nested\n")
      check go(dir, "add", "sub/file.txt").exitCode == 0
      check isOid(go(dir, "commit", "-m", "add sub").output.strip())
      check go(dir, "checkout", "--tag=main").exitCode == 0
      create_symlink_entry(outsideDir, dir / "sub")

      let coSub = go(dir, "checkout", "--tag=with-sub")
      check coSub.exitCode == QuitFailure
      check "symlink ancestor" in coSub.output
      check not fileExists(outsideDir / "file.txt")
      remove_worktree_entry(dir / "sub")

    when defined(posix):
      test "unreadable file reports clean error in add and status without stack trace":
        if getEnv("USER") != "root":
          let dir = makeSandbox()
          defer:
            if fileExists(dir / "secret.txt"):
              setFilePermissions(dir / "secret.txt", {fpUserRead, fpUserWrite})
            remove_dir_safe(dir)
          check go(dir, "init").exitCode == 0
          writeFile(dir / "secret.txt", "top secret\n")
          setFilePermissions(dir / "secret.txt", {})
          # Verify OS enforces permission (e.g. non-root)
          var readable = true
          try:
            discard readFile(dir / "secret.txt")
          except CatchableError:
            readable = false
          if not readable:
            let addRes = go(dir, "add", "secret.txt")
            check addRes.exitCode == QuitFailure
            check "cannot read" in addRes.output
            check "unhandled exception" notin addRes.output
            let stRes = go(dir, "status")
            check stRes.exitCode == QuitFailure
            check "cannot read" in stRes.output
            check "unhandled exception" notin stRes.output

    test "HTTP push, clone, sparse clone, and web tree/blob views preserve symlinks safely":
      let sandbox = makeSandbox()
      defer: remove_dir_safe(sandbox)
      let dataDir = sandbox / "data"
      let workDir = sandbox / "work"
      let fullCloneDir = sandbox / "clone-full"
      let sparseCloneDir = sandbox / "clone-sparse"
      createDir(dataDir)
      createDir(workDir)
      createDir(fullCloneDir)
      createDir(sparseCloneDir)

      let srv = startWebServer(dataDir)
      defer: stopWebServer(srv.procHandle)

      let reg = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
        body = $(%*{"username": "alice", "email": "alice@example.com", "password": "password1234"}))
      check reg.code == Http201
      let regJson = parseJson(reg.body)
      let cookie = extractSessionCookie(reg)
      let csrf = regJson["csrf_token"].getStr()

      let mkRepo = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
        body = $(%*{"name": "links", "description": "symlink test", "is_private": false}),
        cookie = cookie, csrf = csrf)
      check mkRepo.code == Http201

      let mkTok = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
        body = $(%*{"name": "cli", "scopes": ["repo:read", "repo:write"], "expires_days": 7}),
        cookie = cookie, csrf = csrf)
      check mkTok.code == Http201
      let token = parseJson(mkTok.body)["token"].getStr()
      let remoteUrl = srv.baseUrl & "/api/v1/repos/alice/links"

      check go(workDir, "init").exitCode == 0
      createDir(workDir / "arch" / "arm" / "boot" / "dts")
      writeFile(workDir / "arch" / "arm" / "boot" / "dts" / "soc.dts", "dts\n")
      createDir(workDir / "scripts" / "dtc" / "include-prefixes")
      create_symlink_entry("../../../arch/arm/boot/dts",
        workDir / "scripts" / "dtc" / "include-prefixes" / "arm")
      writeFile(workDir / "README", "root readme\n")
      create_symlink_entry("README", workDir / "AGENTS.md")
      create_symlink_entry("<script>alert(1)</script>", workDir / "xss-link")

      check go(workDir, "add", ".").exitCode == 0
      let commitOid = go(workDir, "commit", "-m", "push symlinks").output.strip()
      check isOid(commitOid)
      check go(workDir, "set_remote", "--remotename=origin", "--remoteorigin=" & remoteUrl).exitCode == 0
      let pushed = goTok(workDir, token, "push", "origin", "main")
      check pushed.exitCode == 0

      # Verify JSON /tree and /blob endpoints
      let treeResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/links/tree?ref=main")
      check treeResp.code == Http200
      let treeJson = parseJson(treeResp.body)
      var sawAgents = false
      var sawXss = false
      for e in treeJson["entries"]:
        if e["name"].getStr() == "AGENTS.md":
          sawAgents = true
          check e["kind"].getStr() == "symlink"
          check e["symlink_target"].getStr() == "README"
        elif e["name"].getStr() == "xss-link":
          sawXss = true
          check e["kind"].getStr() == "symlink"
          check e["symlink_target"].getStr() == "<script>alert(1)</script>"
      check sawAgents and sawXss

      let blobResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/links/blob?ref=main&path=AGENTS.md")
      check blobResp.code == Http200
      let blobJson = parseJson(blobResp.body)
      check blobJson["kind"].getStr() == "symlink"
      check blobJson["mode"].getStr() == modeSymlink
      check blobJson["symlink_target"].getStr() == "README"

      # Verify HTML escaping on tree and blob pages
      let htmlTree = httpReq(srv.baseUrl, "GET", "/alice/links/tree?ref=main")
      check htmlTree.code == Http200
      check "LINK" in htmlTree.body
      check "-&gt; README" in htmlTree.body
      check "&lt;script&gt;alert(1)&lt;/script&gt;" in htmlTree.body
      check "<script>alert(1)</script>" notin htmlTree.body

      let htmlBlob = httpReq(srv.baseUrl, "GET", "/alice/links/blob?ref=main&path=xss-link")
      check htmlBlob.code == Http200
      check "symlink (120000) -&gt; &lt;script&gt;alert(1)&lt;/script&gt;" in htmlBlob.body
      check "<script>alert(1)</script>" notin htmlBlob.body

      # Full HTTP clone preserves all symlinks
      let cloned = goTok(fullCloneDir, token, "clone_repo", "--remoterepotag=" & remoteUrl)
      check cloned.exitCode == 0
      check symlinkExists(fullCloneDir / "AGENTS.md")
      check read_symlink_target(fullCloneDir / "AGENTS.md") == "README"
      check symlinkExists(fullCloneDir / "scripts" / "dtc" / "include-prefixes" / "arm")
      check read_symlink_target(fullCloneDir / "scripts" / "dtc" / "include-prefixes" / "arm") ==
        "../../../arch/arm/boot/dts"
      check symlinkExists(fullCloneDir / "xss-link")
      check read_symlink_target(fullCloneDir / "xss-link") == "<script>alert(1)</script>"

      # Sparse HTTP clone preserves symlink mode via sparse_modes
      let sparse = goTok(sparseCloneDir, token, "clone_file_sparse",
        "--remoterepotag=" & remoteUrl, "--fileandpath=AGENTS.md")
      check sparse.exitCode == 0
      check symlinkExists(sparseCloneDir / "AGENTS.md")
      check read_symlink_target(sparseCloneDir / "AGENTS.md") == "README"
      check not fileExists(sparseCloneDir / "README")
else:
  suite "symlink tracking (mode 120000)":
    test "symlink creation unavailable on unprivileged host; fallback helper works":
      let dir = makeSandbox()
      defer: remove_dir_safe(dir)
      check go(dir, "init").exitCode == 0
      check normalize_mode("") == modeRegular
      check normalize_mode(modeSymlink) == modeSymlink
