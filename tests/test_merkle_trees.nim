import std/[httpclient, json, os, osproc, strutils, tables, unittest]

import jsony

import scale_helpers
import ../cli/data
import ../cli/commit_write
import ../lib/[filehasher, historystore, lmdbstore, lmdbtxn, objectcodec, repopath, serializeinteractions, treestore]
import ../lib/oidstore except get_tree_raw, get_commit_raw, get_wire_tree, get_wire_commit, has_tree, has_commit
import ../TYPEDEFS/[commitObj, indexObj]

ensureBinariesBuilt(needWeb = true)

suite "Phase 16 Merkle trees & sharded histories":
  test "O(depth) 1-file commit touches only ancestor tree shards and 1 history shard":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    for d in 0 ..< 10:
      let sub = dir / ("pkg_" & $d) / "sub"
      createDir(sub)
      for f in 0 ..< 10:
        writeFile(sub / ("file_" & $f & ".txt"), "pkg " & $d & " file " & $f & "\n")
    check go(dir, "add", ".").exitCode == 0
    let c1Res = go(dir, "commit", "-m", "initial 100 files")
    check c1Res.exitCode == 0
    let c1Oid = c1Res.output.strip()
    let repo = dir / ".Forrest"

    let c1Raw = get_commit_objects(c1Oid, repo)
    let c1Obj = load_commit_obj(c1Oid, repo)
    check c1Obj.treeOid.len == 64
    check c1Obj.commitContent.len == 0
    check c1Obj.modes.len == 0
    check not fileExists(repo / "serialized" / "Forrest.json")
    check history_path_count(repo) == 0 # lazy: 1-rev files resolved from HEAD tree
    check not dirExists(repo / "histories")
    check not dirExists(repo / "trees")
    let treesBefore = count_tree_records(repo)
    check treesBefore == 21 # root + 10 pkg_d + 10 pkg_d/sub

    # Edit 1 nested file at depth 3 (./pkg_3/sub/file_5.txt)
    writeFile(dir / "pkg_3" / "sub" / "file_5.txt", "updated nested content\n")
    check go(dir, "add", "pkg_3/sub/file_5.txt").exitCode == 0
    let c2Res = go(dir, "commit", "-m", "edit one nested file")
    check c2Res.exitCode == 0
    let c2Oid = c2Res.output.strip()
    let c2Raw = get_commit_objects(c2Oid, repo)
    check c2Raw.len < 1024 # compact <1 KB commit header
    let treesAfter = count_tree_records(repo)
    check (treesAfter - treesBefore) == 3 # root, pkg_3, pkg_3/sub only
    check history_path_count(repo) == 1 # only edited file materialized

    # Verify history and rollback across sharded histories
    let hRes = go(dir, "show_oid_history", "--fileandpath=pkg_3/sub/file_5.txt")
    check hRes.exitCode == 0
    let oldOid = hash_contents_for_OID("pkg 3 file 5\n")
    let newOid = hash_contents_for_OID("updated nested content\n")
    check oldOid in hRes.output
    check newOid in hRes.output
    check go(dir, "roll_back_file", "--fileandpath=pkg_3/sub/file_5.txt", "--oid=" & oldOid).exitCode == 0
    check readFile(dir / "pkg_3" / "sub" / "file_5.txt") == "pkg 3 file 5\n"

    # Verify reset --hard restores dirty worktree even when target == HEAD
    let resetRes = go(dir, "reset", "--hard", "HEAD")
    check resetRes.exitCode == 0
    check readFile(dir / "pkg_3" / "sub" / "file_5.txt") == "updated nested content\n"

    # Verify mv preserves history across shards
    check go(dir, "mv", "pkg_3/sub/file_5.txt", "pkg_3/sub/renamed.txt").exitCode == 0
    let c3Res = go(dir, "commit", "-m", "rename nested file")
    check c3Res.exitCode == 0
    let mvHist = go(dir, "show_oid_history", "--fileandpath=pkg_3/sub/renamed.txt")
    check mvHist.exitCode == 0
    check oldOid in mvHist.output
    check newOid in mvHist.output

    # Verify diff_trees skips unchanged subtrees cleanly
    let dRes = go(dir, "diff", "--from=" & c1Oid, "--to=" & c2Oid)
    check dRes.exitCode == 0
    check "-pkg 3 file 5" in dRes.output
    check "+updated nested content" in dRes.output
    check "pkg_0" notin dRes.output
    discard c1Raw

  test "file <-> directory replacement, empty tree commit, and subtree 3-way merge":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "item", "file version\n")
    writeFile(dir / "keep.txt", "keep\n")
    check go(dir, "add", ".").exitCode == 0
    let c1 = go(dir, "commit", "-m", "file item").output.strip()

    # Replace file `item` with directory `item/child.txt`
    removeFile(dir / "item")
    createDir(dir / "item")
    writeFile(dir / "item" / "child.txt", "dir version\n")
    check go(dir, "add", ".").exitCode == 0
    let c2 = go(dir, "commit", "-m", "dir item").output.strip()
    let diffFD = go(dir, "diff", "--from=" & c1, "--to=" & c2)
    check diffFD.exitCode == 0
    check "-file version" in diffFD.output
    check "+dir version" in diffFD.output

    # Branch off c1 for clean 3-way subtree merge
    check go(dir, "checkout", "--tag=" & c1).exitCode == 0
    check go(dir, "checkout", "--create", "--tag=feat").exitCode == 0
    createDir(dir / "other")
    writeFile(dir / "other" / "new.txt", "feature file\n")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "feat add").exitCode == 0

    check go(dir, "checkout", "--tag=main").exitCode == 0
    let mRes = go(dir, "merge", "--tag=feat")
    check mRes.exitCode == 0
    check "merge staged" in mRes.output
    check go(dir, "commit", "-m", "merge feat").exitCode == 0
    check readFile(dir / "item" / "child.txt") == "dir version\n"
    check readFile(dir / "other" / "new.txt") == "feature file\n"

    # Deleting all files produces canonical empty Merkle tree
    check go(dir, "rm", "keep.txt", "item/child.txt", "other/new.txt").exitCode == 0
    let emptyC = go(dir, "commit", "-m", "empty tree").output.strip()
    let emptyObj = load_commit_obj(emptyC, dir / ".Forrest")
    check emptyObj.treeOid == empty_tree_oid()

  test "legacy v1 commit interoperability and lazy log with capped changes":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    # Construct a legacy v1 commit (no treeOid, inline commitContent + Forrest.json)
    let blob1 = hash_contents_for_OID("legacy v1 text\n")
    write_object_raw(blob1, "legacy v1 text\n", repo)
    var v1Snap = initTable[string, seq[string]]()
    v1Snap["./legacy.txt"] = @[blob1]
    var v1Changes = initTable[string, seq[string]]()
    v1Changes["./legacy.txt"] = @[blob1]
    let v1Commit = COMMIT(
      commitMessage: "legacy v1 commit",
      authorName: "Old",
      authorEmail: "old@example.com",
      timestamp: "2024-01-01T00:00:00Z",
      commitContent: v1Snap,
      changes: v1Changes,
      modes: initTable[string, string](),
      parents: @[])
    let v1Oid = write_commit_objects(v1Commit.toJson(), repo)
    point_branch("main", v1Oid, repo)
    serialize_and_write_forrest(v1Snap, repo)
    writeFile(dir / "legacy.txt", "legacy v1 text\n")

    # Status, log, show, and committing v2 on top of v1 parent all work seamlessly
    check "legacy.txt" notin go(dir, "status").output
    writeFile(dir / "legacy.txt", "v2 on top of v1\n")
    check go(dir, "add", "legacy.txt").exitCode == 0
    let v2Oid = go(dir, "commit", "-m", "v2 child commit").output.strip()
    let v2Obj = load_commit_obj(v2Oid, repo)
    check v2Obj.treeOid.len == 64
    check v2Obj.parents == @[v1Oid]
    let d = go(dir, "diff", "--from=" & v1Oid, "--to=" & v2Oid)
    check "-legacy v1 text" in d.output
    check "+v2 on top of v1" in d.output
    let hist = go(dir, "show_oid_history", "--fileandpath=legacy.txt")
    check blob1 in hist.output
    check hash_contents_for_OID("v2 on top of v1\n") in hist.output

    # Lazy log --limit=1 does NOT fail even if a deep ancestor commit is missing
    let missingParent = "0".repeat(64)
    let brokenChild = COMMIT(
      commitMessage: "broken parent commit",
      authorName: "Test",
      authorEmail: "t@e.com",
      timestamp: "2025-01-01T00:00:00Z",
      treeOid: v2Obj.treeOid,
      parents: @[missingParent])
    let bcOid = write_commit_objects(brokenChild.toJson(), repo)
    let tipChild = COMMIT(
      commitMessage: "top commit",
      authorName: "Test",
      authorEmail: "t@e.com",
      timestamp: "2026-01-01T00:00:00Z",
      treeOid: v2Obj.treeOid,
      parents: @[bcOid])
    let tipOid = write_commit_objects(tipChild.toJson(), repo)
    let lazyLog = go(dir, "log", "--oid=" & tipOid, "--oneline", "--limit=1")
    check lazyLog.exitCode == 0
    check "top commit" in lazyLog.output

    # Capped commit (>1024 files): inline changes omitted, header <1KB, log --path works via tree
    let bigDir = makeSandbox()
    defer: remove_dir_safe(bigDir)
    check go(bigDir, "init").exitCode == 0
    createDir(bigDir / "many")
    for i in 0 ..< 1050:
      writeFile(bigDir / "many" / ("f" & $i & ".txt"), "val " & $i & "\n")
    check go(bigDir, "add", ".").exitCode == 0
    let bigOid = go(bigDir, "commit", "-m", "big initial commit").output.strip()
    let bigRepo = bigDir / ".Forrest"
    let bigRaw = get_commit_objects(bigOid, bigRepo)
    check bigRaw.len < 1024
    let bigObj = load_commit_obj(bigOid, bigRepo)
    check bigObj.changes.len == 0
    check bigObj.changedCount == 1050
    let bigPathLog = go(bigDir, "log", "--oneline", "--path=many/f42.txt")
    check bigPathLog.exitCode == 0
    check "big initial commit" in bigPathLog.output

  test "web /tree, /blob at older ref, PR merge, and chunked HTTP sync":
    let dataDir = makeSandbox()
    defer: remove_dir_safe(dataDir)
    let srv = startWebServer(dataDir)
    defer:
      srv.procHandle.kill()
      discard srv.procHandle.waitForExit()

    let reg = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"alice","email":"alice@test.local","password":"alicepassword123"}""")
    check reg.code == Http201
    let cookie = extractCookie(reg)
    let csrf = parseJson(reg.body)["csrf_token"].getStr()

    let tokResp = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"cli","scopes":["repo:read","repo:write"],"expires_days":0}""",
      cookie = cookie, csrf = csrf)
    check tokResp.code == Http201
    let pat = parseJson(tokResp.body)["token"].getStr()

    let repoResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"merkle","description":"v2 sync test","is_private":false}""",
      cookie = cookie, csrf = csrf)
    check repoResp.code == Http201

    # Push initial v2 commit with >2000 files so chunked stage_only push is exercised!
    let clientA = makeSandbox()
    defer: remove_dir_safe(clientA)
    check go(clientA, "init").exitCode == 0
    createDir(clientA / "src")
    writeFile(clientA / "README.md", "# Merkle Repo\n")
    writeFile(clientA / "src" / "app.nim", "echo \"v1\"\n")
    for g in 0 ..< 22:
      let gdir = clientA / "gen" / ("g" & $g)
      createDir(gdir)
      for i in 0 ..< 100:
        writeFile(gdir / ("x" & $i & ".txt"), "item " & $g & "-" & $i & "\n")
    check go(clientA, "add", ".").exitCode == 0
    let c1 = go(clientA, "commit", "-m", "initial 2202 files").output.strip()
    let remoteUrl = srv.baseUrl & "/api/v1/repos/alice/merkle"
    check go(clientA, "set_remote", "-r", "origin", "--remoteorigin=" & remoteUrl).exitCode == 0
    let push1 = runCliEnv(clientA, [("FORREST_TOKEN", pat)], "push", "origin", "main")
    check push1.exitCode == 0

    # Edit 1 file, commit c2, incremental push
    writeFile(clientA / "src" / "app.nim", "echo \"v2\"\n")
    check go(clientA, "add", "src/app.nim").exitCode == 0
    let c2 = go(clientA, "commit", "-m", "update app to v2").output.strip()
    let push2 = runCliEnv(clientA, [("FORREST_TOKEN", pat)], "push", "origin", "main")
    check push2.exitCode == 0

    # Web /tree reads single directory cleanly
    let treeResp = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/merkle/tree?ref=main&path=src")
    check treeResp.code == Http200
    let treeJ = parseJson(treeResp.body)
    check treeJ["entries"].len == 1
    check treeJ["entries"][0]["name"].getStr() == "app.nim"
    check treeJ["entries"][0]["oid_count"].getInt() == 2

    # Web /blob at older ref c1 MUST return v1 content and 1-item history, NOT v2!
    let blobOld = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/merkle/blob?ref=" & c1 & "&path=src/app.nim")
    check blobOld.code == Http200
    let blobOldJ = parseJson(blobOld.body)
    check blobOldJ["content"].getStr() == "echo \"v1\"\n"
    check blobOldJ["history"].len == 1

    let blobNew = httpReq(srv.baseUrl, "GET", "/api/v1/repos/alice/merkle/blob?ref=main&path=src/app.nim")
    check blobNew.code == Http200
    let blobNewJ = parseJson(blobNew.body)
    check blobNewJ["content"].getStr() == "echo \"v2\"\n"
    check blobNewJ["history"].len == 2

    # Feature branch push + Web PR merge creating v2 merge commit
    check go(clientA, "checkout", "--tag=" & c1).exitCode == 0
    check go(clientA, "checkout", "--create", "--tag=feat").exitCode == 0
    writeFile(clientA / "src" / "feat.nim", "echo \"feat\"\n")
    check go(clientA, "add", "src/feat.nim").exitCode == 0
    check go(clientA, "commit", "-m", "add feat").exitCode == 0
    check runCliEnv(clientA, [("FORREST_TOKEN", pat)], "push", "origin", "feat").exitCode == 0

    let prResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/merkle/pulls",
      """{"title":"Add feat","body":"Merkle PR","source_branch":"feat","target_branch":"main"}""",
      cookie = cookie, csrf = csrf)
    check prResp.code == Http201
    let mergeResp = httpReq(srv.baseUrl, "POST", "/api/v1/repos/alice/merkle/pulls/1/merge",
      """{"message":"Merge feat PR"}""", cookie = cookie, csrf = csrf)
    check mergeResp.code == Http200
    let mergeJ = parseJson(mergeResp.body)
    check mergeJ["strategy"].getStr() == "merge-commit"

    # Full clone + sparse clone + pull from v2 server
    let sparseDir = makeSandbox()
    defer: remove_dir_safe(sparseDir)
    check go(sparseDir, "clone_file_sparse", "--remoterepotag=" & remoteUrl,
      "--fileandpath=src/app.nim").exitCode == 0
    check readFile(sparseDir / "src" / "app.nim") == "echo \"v2\"\n"
    check not fileExists(sparseDir / "README.md")
    let sparseHist = go(sparseDir, "show_oid_history", "--fileandpath=src/app.nim")
    check hash_contents_for_OID("echo \"v1\"\n") in sparseHist.output
    check hash_contents_for_OID("echo \"v2\"\n") in sparseHist.output

    check go(clientA, "checkout", "--tag=main").exitCode == 0
    let pullRes = runCliEnv(clientA, [("FORREST_TOKEN", pat)], "pull", "origin", "main")
    check pullRes.exitCode == 0
    check readFile(clientA / "src" / "feat.nim") == "echo \"feat\"\n"
    discard c2

  test "raw merge preserves conflicts, file/dir replacement, and empty dirs":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    let fileOid = hash_contents_for_OID("file\n")
    let keepOid = hash_contents_for_OID("keep\n")
    let childOid = hash_contents_for_OID("child\n")
    var batch = init_tree_write_batch(repo)
    check not dirExists(repo / "trees")

    var baseIdx = initTable[string, IndexEntry]()
    baseIdx["./item"] = IndexEntry(action: actionAdd, oid: fileOid, mode: modeRegular)
    baseIdx["./keep.txt"] = IndexEntry(action: actionAdd, oid: keepOid, mode: modeRegular)
    let base = apply_index_to_tree(repo, batch, "", baseIdx, collectChanges = false)
    check base.error.len == 0

    var asDir = initTable[string, IndexEntry]()
    asDir["./item"] = IndexEntry(action: actionDelete, oid: "", mode: "")
    asDir["./item/child.txt"] = IndexEntry(action: actionAdd, oid: childOid, mode: modeRegular)
    let dirVer = apply_index_to_tree(repo, batch, base.oid, asDir)
    check dirVer.error.len == 0
    let childRaw = encode_tree_node([
      TreeEntry(kind: TreeKindFile, name: "child.txt", oid: childOid)])
    let childTree = hash_contents_for_OID(childRaw)
    let dirRoot = encode_tree_node(@[
      TreeEntry(kind: TreeKindDir, name: "item", oid: childTree),
      TreeEntry(kind: TreeKindFile, name: "keep.txt", oid: keepOid)])
    check get_tree_raw(dirVer.oid, repo) == dirRoot
    check get_tree_raw(childTree, repo) == childRaw

    var asFile = initTable[string, IndexEntry]()
    asFile["./item/child.txt"] = IndexEntry(action: actionDelete, oid: "", mode: "")
    asFile["./item"] = IndexEntry(action: actionAdd, oid: fileOid, mode: modeRegular)
    let fileVer = apply_index_to_tree(repo, batch, dirVer.oid, asFile)
    check fileVer.error.len == 0
    var itemAdd = AppliedTreeLeaf()
    for ch in fileVer.changes:
      if ch.path == "./item" and ch.action == actionAdd:
        itemAdd = ch
    check not itemAdd.prevFound
    check itemAdd.newOid == fileOid
    let fileRoot = encode_tree_node(@[
      TreeEntry(kind: TreeKindFile, name: "item", oid: fileOid),
      TreeEntry(kind: TreeKindFile, name: "keep.txt", oid: keepOid)])
    check get_tree_raw(fileVer.oid, repo) == fileRoot

    var ancestor = initTable[string, IndexEntry]()
    ancestor["./item/child.txt"] = IndexEntry(action: actionAdd, oid: childOid, mode: modeRegular)
    let anc = apply_index_to_tree(repo, batch, fileVer.oid, ancestor)
    check anc.error == "path conflicts with file ancestor: ./item"
    check anc.oid.len == 0
    check anc.changes.len == 0

    var overDir = initTable[string, IndexEntry]()
    overDir["./item"] = IndexEntry(action: actionAdd, oid: fileOid, mode: modeRegular)
    let over = apply_index_to_tree(repo, batch, dirVer.oid, overDir)
    check over.error == "path conflicts with directory: ./item"

    var both = initTable[string, IndexEntry]()
    both["./item"] = IndexEntry(action: actionAdd, oid: fileOid, mode: modeRegular)
    both["./item/x.txt"] = IndexEntry(action: actionAdd, oid: childOid, mode: modeRegular)
    let clash = apply_index_to_tree(repo, batch, "", both)
    check clash.error == "path conflicts with directory: ./item"

    var only = initTable[string, IndexEntry]()
    only["./a/b/c.txt"] = IndexEntry(action: actionAdd, oid: childOid, mode: modeRegular)
    let nested = apply_index_to_tree(repo, batch, "", only, collectChanges = false)
    check nested.error.len == 0
    var drop = initTable[string, IndexEntry]()
    drop["./a/b/c.txt"] = IndexEntry(action: actionDelete, oid: "", mode: "")
    let emptied = apply_index_to_tree(repo, batch, nested.oid, drop)
    check emptied.error.len == 0
    check emptied.oid == empty_tree_oid()
    check get_tree_raw(emptied.oid, repo) == empty_tree_raw()
    check emptied.changes.len == 1
    check emptied.changes[0].path == "./a/b/c.txt"
    check emptied.changes[0].prevFound
    check emptied.changes[0].prevOid == childOid

    check not dirExists(repo / "trees")
    let beforeDup = count_tree_records(repo)
    var again = init_tree_write_batch(repo)
    let replay = apply_index_to_tree(repo, again, "", baseIdx, collectChanges = false)
    check replay.error.len == 0
    check replay.oid == base.oid
    check count_tree_records(repo) == beforeDup

  test "one worker and eight workers build the same wide tree":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    var batch = init_tree_write_batch(repo)
    let oid = hash_contents_for_OID("wide-leaf\n")
    var idx = initTable[string, IndexEntry]()
    for i in 0 ..< 20:
      let name = "d" & align($i, 2, '0') & "/f.txt"
      idx["./" & name] = IndexEntry(action: actionAdd, oid: oid, mode: modeRegular)
    let one = apply_index_to_tree(repo, batch, "", idx, maxWorkers = 1)
    var batch2 = init_tree_write_batch(repo)
    let many = apply_index_to_tree(repo, batch2, "", idx, maxWorkers = 8)
    check one.error.len == 0 and many.error.len == 0
    check one.oid == many.oid
    check one.changes == many.changes
    check one.changes.len == 20
    # Twenty identical directories share one tree row, plus the root.
    check count_tree_records(repo) == 2

  test "compression, fixed wire bytes, failed commit, and sync resize":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    let blob = hash_contents_for_OID("fixture-body\n")
    write_object_raw(blob, "fixture-body\n", repo)
    let logical = encode_sorted_tree([
      TreeEntry(kind: TreeKindFile, name: "fixture.txt", oid: blob)])
    const FixtureTreeOid = "cc73b47b8e668ce113494412b7b980430846d158367db3a05468952528fb5aed"
    let sealedOn = seal_tree(logical, true)
    let sealedOff = seal_tree(logical, false)
    check sealedOn.oid == sealedOff.oid
    check sealedOn.oid == hash_contents_for_OID(logical)
    check sealedOn.encoded == encode_object(logical, true)
    check sealedOn.encoded[0 .. 3] == "FRZ1"
    check sealedOn.oid == FixtureTreeOid
    check sealedOff.encoded == logical
    var onBatch = init_tree_write_batch(repo, true)
    check write_tree_node(onBatch, [
      TreeEntry(kind: TreeKindFile, name: "fixture.txt", oid: blob)]) == sealedOn.oid
    check get_tree_raw(sealedOn.oid, repo) == logical
    check get_wire_tree(sealedOn.oid, repo) == sealedOn.encoded
    let offDir = makeSandbox()
    defer: remove_dir_safe(offDir)
    check go(offDir, "init").exitCode == 0
    let offRepo = offDir / ".Forrest"
    var offBatch = init_tree_write_batch(offRepo, false)
    check write_tree_node(offBatch, [
      TreeEntry(kind: TreeKindFile, name: "fixture.txt", oid: blob)]) == sealedOn.oid
    check get_wire_tree(sealedOn.oid, offRepo) == sealedOn.encoded
    let offKey = raw_oid_key(sealedOn.oid)
    check offKey.ok
    check lmdb_get(offRepo, dbTrees, offKey.key).val == logical

    writeFile(dir / "fixture.txt", "fixture-body\n")
    check go(dir, "add", "fixture.txt").exitCode == 0
    let first = go(dir, "commit", "-m", "fixture")
    check first.exitCode == 0
    let head = current_commit_oid(repo)
    check head == first.output.strip()
    writeFile(dir / "fixture.txt", "fixture-body-edited\n")
    check go(dir, "add", "fixture.txt").exitCode == 0
    check repo_support_error(repo).len == 0
    lmdb_fail_next_write(repo, 1)
    let failed = commit_staged("should not publish", @[head], repoDir = repo)
    check "injected write failure" in failed
    check current_commit_oid(repo) == head

    let tinyParent = makeSandbox()
    defer: remove_dir_safe(tinyParent)
    let tiny = tinyParent / ".Forrest"
    createDir(tiny)
    check prepare_v2_repo(tiny, 32 * 1024).len == 0
    var raw = newString(48 * 1024)
    for i in 0 ..< raw.len:
      raw[i] = chr((i * 13) and 0xff)
    let bigOid = hash_contents_for_OID(raw)
    var wb = init_sync_write_batch(tiny)
    wb.compressOn = false
    write_sync_tree(wb, bigOid, raw, raw)
    check flush_sync_batch(wb).len == 0
    check get_tree_raw(bigOid, tiny) == raw
    check lmdb_stats(tiny).resizeRetries >= 1
    check not dirExists(tiny / "trees")
