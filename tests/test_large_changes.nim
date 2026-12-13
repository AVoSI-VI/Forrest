import std/[httpclient, json, os, strutils, tables, unittest]

import scale_helpers
import ../TYPEDEFS/[commitObj, indexObj]
import ../cli/data
import ../lib/[diffengine, filehasher, headcache, historystore, indexcodec, repopath, serializeinteractions, treestore]

ensureBinariesBuilt(needWeb = true)

proc assertHeadParity(repo, treeOid: string) =
  check not fileExists(repo / "serialized" / "headtree.bin")
  check headtree_header_matches(repo, treeOid)
  let cached = try_load_headtree(repo, treeOid)
  check cached.hit
  let fresh = build_headtree_from_tree(repo, treeOid)
  check cached.tree.entries.len == fresh.entries.len
  for i in 0 ..< fresh.entries.len:
    check cached.tree.entries[i].path == fresh.entries[i].path
    check cached.tree.entries[i].oidRaw == fresh.entries[i].oidRaw
    check cached.tree.entries[i].modeByte == fresh.entries[i].modeByte

proc populateLargeRepo(dir: string, withSymlinks: bool): tuple[
    totalEntries, regularFiles: int, bigFileRel: string] =
  ## Builds a nested 3,300+ file repository:
  ## - `cluster/deep/mod_00..04` (5 subdirs x 240 files = 1,200 clustered files)
  ## - `pkgs/pkg_00..29/layer_0..1` (30 x 2 = 60 scattered subdirs x 35 files = 2,100 files)
  ## - duplicate blobs + a 3,000-line file + file/dir/dangling symlinks when supported
  const SharedHeader = "/* shared-copyright-dedup-payload */\n"
  for m in 0 ..< 5:
    let cdir = dir / "cluster" / "deep" / ("mod_" & align($m, 2, '0'))
    createDir(cdir)
    for f in 0 ..< 240:
      let body = if (f mod 10) == 0: SharedHeader
                 else: "cluster mod=" & $m & " file=" & $f & " v1\n"
      writeFile(cdir / ("c_" & align($f, 3, '0') & ".cc"), body)
      inc result.regularFiles
  for p in 0 ..< 30:
    let pkg = "pkg_" & align($p, 2, '0')
    for l in 0 ..< 2:
      let sdir = dir / "pkgs" / pkg / ("layer_" & $l)
      createDir(sdir)
      for f in 0 ..< 35:
        let body = if (f mod 10) == 0: SharedHeader
                   else: "pkg=" & $p & " layer=" & $l & " item=" & $f & " v1\n"
        writeFile(sdir / ("s_" & align($f, 2, '0') & ".txt"), body)
        inc result.regularFiles

  result.bigFileRel = "pkgs/pkg_00/layer_0/big_source.cc"
  var bigBuf = newStringOfCap(3000 * 24)
  for lineNo in 0 ..< 3000:
    bigBuf.add("int sym_" & $lineNo & " = " & $lineNo & ";\n")
  writeFile(dir / result.bigFileRel, bigBuf)
  inc result.regularFiles
  result.totalEntries = result.regularFiles

  if withSymlinks:
    createDir(dir / "links" / "dir_aliases")
    create_symlink_entry("../../pkgs/pkg_01/layer_0/s_01.txt", dir / "links" / "file_alias")
    create_symlink_entry("../../../pkgs/pkg_02/layer_1", dir / "links" / "dir_aliases" / "pkg02_l1")
    create_symlink_entry("missing/target/path", dir / "links" / "dangling_alias")
    result.totalEntries += 3

suite "Phase 21 multi-thousand-change CI stress & half-million-file hot-path invariants":
  test "binary codec bounds, Myers large-file fast paths, and case-insensitive VCS segment guards":
    var badFrix = "FRIX"
    put_u32(badFrix, 1'u32)
    put_u32(badFrix, 0xFFFF_FFFF'u32)
    expect(ValueError):
      discard decode_index_bin(badFrix)

    var badTree = "FRT1"
    put_u32(badTree, 0x7FFF_FFFF'u32)
    expect(ValueError):
      discard decode_tree_node(badTree)

    check not is_valid_tree_name(".GIT")
    check not is_valid_tree_name(".forrest")
    check not is_valid_tree_name(".FoRrEsT")
    check normalize_bare_repo_path("src/.GIT/config").kind == pathInvalid
    check normalize_bare_repo_path("src/.FoRrEsT/HEAD").kind == pathInvalid

    # Pure 5,000-line addition, deletion, and 1-line tail append stay fast and exact
    var largeText = newStringOfCap(5000 * 16)
    for i in 0 ..< 5000:
      largeText.add("line_" & $i & "\n")
    let addedDiff = compare_file("./big.txt", "", largeText, false, true)
    check addedDiff.changed
    check addedDiff.row.additions == 5000 and addedDiff.row.deletions == 0
    let deletedDiff = compare_file("./big.txt", largeText, "", true, false)
    check deletedDiff.changed
    check deletedDiff.row.additions == 0 and deletedDiff.row.deletions == 5000
    let tailAppend = compare_file("./big.txt", largeText, largeText & "tail_marker\n", true, true)
    check tailAppend.changed
    check tailAppend.row.additions == 1 and tailAppend.row.deletions == 0
    check "+tail_marker\n" in tailAppend.body

  test "clustered and scattered multi-thousand edits/adds/deletes, reset --hard, and chunked HTTP sync":
    let symOk = canCreateSymlinks()
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    let pop = populateLargeRepo(dir, symOk)
    check pop.regularFiles == 3301
    check pop.totalEntries == (if symOk: 3304 else: 3301)

    # 1. Initial parallel add + Merkle commit + headtree.bin initialization
    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == pop.totalEntries
    check countTmpFiles(repo) == 0

    let c0Res = go(dir, "commit", "-m", "initial 3300+ tree")
    check c0Res.exitCode == 0
    let c0Oid = c0Res.output.strip()
    check isOid(c0Oid)
    let c0Obj = load_commit_obj(c0Oid, repo)
    check c0Obj.changedCount == pop.totalEntries
    check c0Obj.changes.len == 0
    check get_commit_objects(c0Oid, repo).len < 1024
    assertHeadParity(repo, c0Obj.treeOid)
    check history_path_count(repo) == 0
    check not dirExists(repo / "histories")
    let treesAfterC0 = count_tree_records(repo)

    # 2. Clustered 1,250-change batch inside `cluster/deep/*`:
    #    1,100 edits + 100 deletes + 50 brand-new files => exact 1,250 delta index entries
    var cEdits = 0
    var cDeletes = 0
    for m in 0 ..< 5:
      let cdir = dir / "cluster" / "deep" / ("mod_" & align($m, 2, '0'))
      for f in 0 ..< 220:
        let p = cdir / ("c_" & align($f, 3, '0') & ".cc")
        writeFile(p, readFile(p) & "/* c1250-edit-" & $m & "-" & $f & " */\n")
        inc cEdits
      for f in 220 ..< 240:
        removeFile(cdir / ("c_" & align($f, 3, '0') & ".cc"))
        inc cDeletes
      for n in 0 ..< 10:
        writeFile(cdir / ("new_c_" & align($n, 2, '0') & ".cc"),
          "clustered new " & $m & "-" & $n & "\n")
    check cEdits == 1100 and cDeletes == 100
    let clusteredDirty = 1100 + 100 + 50 # 1,250 total staged entries

    # Unscoped dirty diff sees the 1,100 modified + 100 deleted tracked files (1,200)
    let dfClusterDirty = go(dir, "diff")
    check dfClusterDirty.exitCode == 0
    check dfClusterDirty.output.count("diff --forrest ") == 1200
    check dfClusterDirty.output.count("+/* c1250-edit-") == 1100

    check go(dir, "add", ".").exitCode == 0
    let idxCluster = return_index_as_table(repo)
    check idxCluster.len == clusteredDirty
    check getFileSize(repo / "serialized" / "index.bin") < 120_000

    let stCluster = go(dir, "status")
    check stCluster.exitCode == 0
    check stCluster.output.count("  modified: ./") == 1100
    check stCluster.output.count("  deleted: ./") == 100
    check stCluster.output.count("  new: ./") == 50

    let c1Res = go(dir, "commit", "-m", "clustered 1250 changes")
    check c1Res.exitCode == 0
    let c1Oid = c1Res.output.strip()
    let c1Obj = load_commit_obj(c1Oid, repo)
    check c1Obj.changedCount == clusteredDirty
    check c1Obj.changes.len == 0 # > MaxInlineCommitChanges (1024)
    check get_commit_objects(c1Oid, repo).len < 1024
    assertHeadParity(repo, c1Obj.treeOid)
    # Untouched `pkgs/*` (91 Merkle tree nodes) are reused completely:
    # only root + cluster + cluster/deep + 5 mod_XX = 8 new Merkle tree nodes!
    let treesAfterC1 = count_tree_records(repo)
    check (treesAfterC1 - treesAfterC0) == 8
    # 1,100 modified + 100 preserved deletes = 1,200 shards; 50 brand-new files stay lazy!
    let histsAfterC1 = history_path_count(repo)
    check histsAfterC1 == 1200
    check not dirExists(repo / "histories")

    let dfClusterCommit = go(dir, "diff", "--from=HEAD~1", "--to=HEAD")
    check dfClusterCommit.exitCode == 0
    check dfClusterCommit.output.count("diff --forrest ") == clusteredDirty

    let stClean1 = go(dir, "status")
    check stClean1.exitCode == 0
    check "  modified:" notin stClean1.output
    check "  new:" notin stClean1.output
    check "  deleted:" notin stClean1.output

    # 3. Scattered 1,501-change batch across all 60 `pkgs/pkg_XX/layer_Y` dirs + big_source.cc:
    #    60 * (20 edits + 3 deletes + 2 adds) + 1 big_source edit = 1,201 edits + 180 deletes + 120 adds = 1,501
    for p in 0 ..< 30:
      let pkg = "pkg_" & align($p, 2, '0')
      for l in 0 ..< 2:
        let sdir = dir / "pkgs" / pkg / ("layer_" & $l)
        for f in 0 ..< 20:
          let fp = sdir / ("s_" & align($f, 2, '0') & ".txt")
          writeFile(fp, readFile(fp) & "/* s1501-edit-" & $p & "-" & $l & "-" & $f & " */\n")
        for f in 20 ..< 23:
          removeFile(sdir / ("s_" & align($f, 2, '0') & ".txt"))
        for n in 0 ..< 2:
          writeFile(sdir / ("s_new_" & $n & ".txt"), "scattered new " & $p & "-" & $l & "-" & $n & "\n")
    writeFile(dir / pop.bigFileRel, readFile(dir / pop.bigFileRel) & "int tail_sym = 9999;\n")
    let scatteredDirty = 1201 + 180 + 120 # 1,501

    let dfScatDirty = go(dir, "diff")
    check dfScatDirty.exitCode == 0
    check dfScatDirty.output.count("diff --forrest ") == 1201 + 180
    check "+int tail_sym = 9999;" in dfScatDirty.output

    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == scatteredDirty
    check getFileSize(repo / "serialized" / "index.bin") < 150_000

    let stScat = go(dir, "status")
    check stScat.exitCode == 0
    check stScat.output.count("  modified: ./") == 1201
    check stScat.output.count("  deleted: ./") == 180
    check stScat.output.count("  new: ./") == 120

    let c2Res = go(dir, "commit", "-m", "scattered 1501 changes")
    check c2Res.exitCode == 0
    let c2Oid = c2Res.output.strip()
    let c2Obj = load_commit_obj(c2Oid, repo)
    check c2Obj.changedCount == scatteredDirty
    assertHeadParity(repo, c2Obj.treeOid)
    # Scattered across all 30 pkgs x 2 layers: root + pkgs + 30 pkg_XX + 60 layer_Y = 92 trees
    let treesAfterC2 = count_tree_records(repo)
    check (treesAfterC2 - treesAfterC1) == 92
    # + (1,201 edits + 180 deletes) = +1,381 new distinct history shards (total 2,581)
    check history_path_count(repo) == 1200 + 1381
    check not dirExists(repo / "histories")

    let dfScatCommit = go(dir, "diff", "--from=HEAD~1", "--to=HEAD")
    check dfScatCommit.exitCode == 0
    check dfScatCommit.output.count("diff --forrest ") == scatteredDirty

    let logRes = go(dir, "log", "--oneline", "--limit=10")
    check logRes.exitCode == 0
    check "scattered 1501 changes" in logRes.output
    check "clustered 1250 changes" in logRes.output
    check "initial 3300+ tree" in logRes.output

    # 4. Multi-thousand-change `reset --hard`:
    #    Create a throwaway branch `temp_reset` at c2, stage 150 extra brand-new files + dirty 200 files,
    #    then `reset --hard HEAD~1` (back across all 1,501 scattered changes to c1!)
    check go(dir, "checkout", "--create", "--tag=temp_reset").exitCode == 0
    for i in 0 ..< 150:
      writeFile(dir / "cluster" / ("ephemeral_" & align($i, 3, '0') & ".tmp"), "ephemeral " & $i & "\n")
    for p in 0 ..< 20:
      let sdir = dir / "pkgs" / ("pkg_" & align($p, 2, '0')) / "layer_0"
      for f in 0 ..< 10:
        writeFile(sdir / ("s_" & align($f, 2, '0') & ".txt"), "dirty before hard reset\n")
    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == 350

    let rstRes = go(dir, "reset", "--hard", "HEAD~1")
    check rstRes.exitCode == 0
    check current_commit_oid(repo) == c1Oid
    check return_index_as_table(repo).len == 0
    check getFileSize(repo / "serialized" / "index.bin") == 12
    check headtree_header_matches(repo, c1Obj.treeOid)
    check not fileExists(dir / "cluster" / "ephemeral_000.tmp")
    check fileExists(dir / "pkgs" / "pkg_15" / "layer_1" / "s_21.txt") # deleted in c2, restored in c1!
    check not fileExists(dir / "pkgs" / "pkg_15" / "layer_1" / "s_new_0.txt") # added in c2, removed in c1!
    let stAfterReset = go(dir, "status")
    check stAfterReset.exitCode == 0
    check "  modified:" notin stAfterReset.output
    check "  new:" notin stAfterReset.output
    check "  deleted:" notin stAfterReset.output
    check go(dir, "diff").output.strip().len == 0

    # Switch back to `main` (at c2Oid) cleanly
    check go(dir, "checkout", "--tag=main").exitCode == 0
    check headtree_header_matches(repo, c2Obj.treeOid)

    # 5. Chunked `-d:forrestWeb` HTTP `push` & `pull` (> 2,000 objects -> exercises `stage_only` chunks)
    #    PLUS second-branch shared-history push verifying zero duplicate history OIDs on server!
    let dataDir = makeSandbox()
    defer: remove_dir_safe(dataDir)
    let srv = startWebServer(dataDir)
    defer: stopWebServer(srv)

    let reg = httpReq(srv.baseUrl, "POST", "/api/v1/auth/register",
      """{"username":"bench","email":"bench@chrome.local","password":"benchpassword123"}""")
    check reg.code == Http201
    let cookie = extractCookie(reg)
    let csrf = parseJson(reg.body)["csrf_token"].getStr()
    let tokResp = httpReq(srv.baseUrl, "POST", "/api/v1/auth/tokens",
      """{"name":"sync","scopes":["repo:read","repo:write"],"expires_days":0}""",
      cookie = cookie, csrf = csrf)
    check tokResp.code == Http201
    let pat = parseJson(tokResp.body)["token"].getStr()
    check httpReq(srv.baseUrl, "POST", "/api/v1/repos",
      """{"name":"chromium_sim","description":"multi-thousand sync","is_private":false}""",
      cookie = cookie, csrf = csrf).code == Http201

    let remoteUrl = srv.baseUrl & "/api/v1/repos/bench/chromium_sim"
    check go(dir, "set_remote", "-r", "origin", "--remoteorigin=" & remoteUrl).exitCode == 0
    let pushMain = runCliEnv(dir, [("FORREST_TOKEN", pat)], "push", "origin", "main")
    check pushMain.exitCode == 0

    # Create a feature branch sharing c0->c1->c2 history, edit one already-modified file, and push
    let sharedRel = "pkgs/pkg_04/layer_0/s_03.txt"
    check go(dir, "checkout", "--create", "--tag=feature").exitCode == 0
    writeFile(dir / sharedRel, readFile(dir / sharedRel) & "/* feature-branch-edit */\n")
    check go(dir, "add", sharedRel).exitCode == 0
    check go(dir, "commit", "-m", "feature edit on shared history").exitCode == 0
    let pushFeat = runCliEnv(dir, [("FORREST_TOKEN", pat)], "push", "origin", "feature")
    check pushFeat.exitCode == 0

    # Verify `/blob` history on `main` has exact 2 revisions (no leaked/duplicated OIDs from `feature` push!)
    let mainBlob = httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/bench/chromium_sim/blob?ref=main&path=" & sharedRel)
    check mainBlob.code == Http200
    check parseJson(mainBlob.body)["history"].len == 2

    let featBlob = httpReq(srv.baseUrl, "GET",
      "/api/v1/repos/bench/chromium_sim/blob?ref=feature&path=" & sharedRel)
    check featBlob.code == Http200
    check parseJson(featBlob.body)["history"].len == 3

    # Pull `main` and `feature` into a brand-new working repository
    let cloneDir = makeSandbox()
    defer: remove_dir_safe(cloneDir)
    check go(cloneDir, "init").exitCode == 0
    check go(cloneDir, "set_remote", "-r", "origin", "--remoteorigin=" & remoteUrl).exitCode == 0
    let pullMain = runCliEnv(cloneDir, [("FORREST_TOKEN", pat)], "pull", "origin", "main")
    check pullMain.exitCode == 0
    check headtree_header_matches(cloneDir / ".Forrest", c2Obj.treeOid)
    let pulled = readFile(cloneDir / sharedRel)
    check "s1501-edit-4-0-3" in pulled
    check "feature-branch-edit" notin pulled
    let pulledOid = hash_contents_for_OID(pulled)
    let hosted = dataDir / "repos" / "bench" / "chromium_sim.Forrest"
    check has_object(pulledOid, cloneDir / ".Forrest")
    check has_object(pulledOid, hosted)
    for repo in [cloneDir / ".Forrest", dir / ".Forrest", hosted]:
      check fileExists(repo / "FORMAT")
      check fileExists(repo / "storage" / "data.mdb")
      check not dirExists(repo / "objects")
      check not dirExists(repo / "trees")
      check not dirExists(repo / "histories")
    if symOk:
      check symlinkExists(cloneDir / "links" / "dir_aliases" / "pkg02_l1")
    let stPulled = go(cloneDir, "status")
    check stPulled.exitCode == 0
    check "  modified:" notin stPulled.output
    check "  deleted:" notin stPulled.output

  test "parallel bottom-up commits match one worker across deep scattered directories":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    let shared = hash_contents_for_OID("identical-subtree\n")
    var idx = initTable[string, IndexEntry]()
    for i in 0 ..< 2000:
      let path = "./g" & align($i, 4, '0') & "/a/b/c/d/e/f.txt"
      idx[path] = IndexEntry(action: actionAdd, oid: shared, mode: modeRegular)
    var batch1 = init_tree_write_batch(repo)
    let one = apply_index_to_tree(repo, batch1, "", idx, maxWorkers = 1)
    var batch8 = init_tree_write_batch(repo)
    let many = apply_index_to_tree(repo, batch8, "", idx, maxWorkers = 8)
    check one.error.len == 0 and many.error.len == 0
    check one.oid == many.oid
    check one.changes == many.changes
    check one.changes.len == 2000
    check not dirExists(repo / "trees")

    var drop = initTable[string, IndexEntry]()
    for path in idx.keys:
      drop[path] = IndexEntry(action: actionDelete, oid: "", mode: "")
    var batchDrop = init_tree_write_batch(repo)
    let gone = apply_index_to_tree(repo, batchDrop, one.oid, drop, maxWorkers = 8)
    check gone.error.len == 0
    check gone.oid == empty_tree_oid()
    check gone.changes.len == 2000

    var clash = initTable[string, IndexEntry]()
    for i in 0 ..< 20:
      clash["./s" & align($i, 2, '0') & "/keep.txt"] = IndexEntry(
        action: actionAdd, oid: shared, mode: modeRegular)
    clash["./s00/keep.txt/child.txt"] = IndexEntry(
      action: actionAdd, oid: shared, mode: modeRegular)
    var batchClash1 = init_tree_write_batch(repo)
    let bad1 = apply_index_to_tree(repo, batchClash1, "", clash, maxWorkers = 1)
    var batchClash8 = init_tree_write_batch(repo)
    let bad8 = apply_index_to_tree(repo, batchClash8, "", clash, maxWorkers = 8)
    check bad1.error == "path conflicts with directory: ./s00/keep.txt"
    check bad8.error == bad1.error
    check bad1.oid.len == 0 and bad8.oid.len == 0

    var fileBase = initTable[string, IndexEntry]()
    for i in 0 ..< 20:
      fileBase["./p" & align($i, 2, '0') & "/item"] = IndexEntry(
        action: actionAdd, oid: shared, mode: modeRegular)
    var batchFile = init_tree_write_batch(repo)
    let fileTree = apply_index_to_tree(repo, batchFile, "", fileBase, collectChanges = false, maxWorkers = 1)
    check fileTree.error.len == 0
    var nest = initTable[string, IndexEntry]()
    for i in 0 ..< 20:
      nest["./p" & align($i, 2, '0') & "/extra.txt"] = IndexEntry(
        action: actionAdd, oid: shared, mode: modeRegular)
    nest["./p00/item/child.txt"] = IndexEntry(action: actionAdd, oid: shared, mode: modeRegular)
    var batchNest1 = init_tree_write_batch(repo)
    let nest1 = apply_index_to_tree(repo, batchNest1, fileTree.oid, nest, maxWorkers = 1)
    var batchNest8 = init_tree_write_batch(repo)
    let nest8 = apply_index_to_tree(repo, batchNest8, fileTree.oid, nest, maxWorkers = 8)
    check nest1.error == "path conflicts with file ancestor: ./p00/item"
    check nest8.error == nest1.error
    check nest1.changes.len == 0 and nest8.changes.len == 0
