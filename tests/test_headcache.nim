import std/[os, strutils, tables, times, typetraits, unittest]

import jsony

import scale_helpers
import ../TYPEDEFS/[commitObj, indexObj]
import ../cli/data
import ../lib/[filehasher, headcache, indexcodec, repopath, serializeinteractions, statcache]

proc assertHeadTreeParity(repo, treeOid: string) =
  check fileExists(headtree_path(repo))
  check headtree_header_matches(repo, treeOid)
  let cached = try_load_headtree(repo, treeOid)
  check cached.hit
  let fresh = build_headtree_from_tree(repo, treeOid)
  check readFile(headtree_path(repo)) == encode_headtree_bin(fresh)
  check cached.tree.rootOid == fresh.rootOid
  check cached.tree.entries.len == fresh.entries.len
  for i in 0 ..< fresh.entries.len:
    check cached.tree.entries[i].path == fresh.entries[i].path
    check cached.tree.entries[i].oidRaw == fresh.entries[i].oidRaw
    check cached.tree.entries[i].modeByte == fresh.entries[i].modeByte
    if i > 0:
      check cmp(cached.tree.entries[i - 1].path, cached.tree.entries[i].path) < 0
    check find_headtree_entry(cached.tree, fresh.entries[i].path) == i

suite "Phase 19 headtree.bin cache and compact 32-byte raw statcache OIDs":
  setup:
    useIsolatedGlobalConfig()
    if not fileExists(cliBin()):
      buildBinaries()

  test "cold build, FRHT header, sibling dir/file sort order, and warm hit without reading trees":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    # Deliberately mix sibling dir "foo/" with files "foo-bar.txt" and "foo.txt"
    # ('-' = 45 < '.' = 46 < '/' = 47) so Merkle walk order != path cmp order.
    createDir(dir / "foo")
    createDir(dir / "foo" / "sub")
    writeFile(dir / "foo" / "z.txt", "inside foo\n")
    writeFile(dir / "foo" / "sub" / "deep.txt", "deep body\n")
    writeFile(dir / "foo-bar.txt", "hyphen sibling\n")
    writeFile(dir / "foo.txt", "dot sibling\n")
    writeFile(dir / "alpha.txt", "alpha\n")

    check go(dir, "add", ".").exitCode == 0
    let c1Res = go(dir, "commit", "-m", "initial mixed siblings")
    check c1Res.exitCode == 0
    let c1Oid = c1Res.output.strip()
    let c1 = data.load_commit_obj(c1Oid, repo)
    check c1.treeOid.len == 64

    # Verify FRHT v1 binary header and strict sorted order
    assertHeadTreeParity(repo, c1.treeOid)
    let raw = readFile(headtree_path(repo))
    check raw.len >= FrhtHeaderLen
    check raw[0 .. 3] == FrhtMagic
    let ht = load_or_build_headtree(repo, c1.treeOid)
    check ht.entries.len == 5
    check ht.entries[0].path == "./alpha.txt"
    check ht.entries[1].path == "./foo-bar.txt"
    check ht.entries[2].path == "./foo.txt"
    check ht.entries[3].path == "./foo/sub/deep.txt"
    check ht.entries[4].path == "./foo/z.txt"

    # Warm-hit proof: move .Forrest/trees aside and verify full-tree commands
    # never touch .Forrest/trees/ when headtree.bin matches HEAD's rootTreeOid.
    let treesDir = repo / "trees"
    let hiddenTrees = repo / "trees_hidden"
    moveDir(treesDir, hiddenTrees)
    var restored = false
    defer:
      if not restored and dirExists(hiddenTrees):
        moveDir(hiddenTrees, treesDir)

    let hitLoad = load_or_build_headtree(repo, c1.treeOid)
    check hitLoad.entries.len == 5
    let stClean = go(dir, "status")
    check stClean.exitCode == 0
    check "modified:" notin stClean.output

    # Modify one file and run unscoped status & diff while .Forrest/trees is hidden
    writeFile(dir / "foo.txt", "dot sibling edited\n")
    let stDirty = go(dir, "status")
    check stDirty.exitCode == 0
    check "modified: ./foo.txt" in stDirty.output
    let dfDirty = go(dir, "diff")
    check dfDirty.exitCode == 0
    check "-dot sibling" in dfDirty.output
    check "+dot sibling edited" in dfDirty.output
    let dfDot = go(dir, "diff", ".")
    check dfDot.exitCode == 0
    check "+dot sibling edited" in dfDot.output

    moveDir(hiddenTrees, treesDir)
    restored = true

  test "self-healing rebuild on missing, truncated, corrupt, huge-count, unsorted, and stale headtree.bin":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    writeFile(dir / "a.txt", "one\n")
    writeFile(dir / "b.txt", "two\n")
    check go(dir, "add", ".").exitCode == 0
    let c1Oid = go(dir, "commit", "-m", "c1").output.strip()
    let c1Tree = data.load_commit_obj(c1Oid, repo).treeOid
    assertHeadTreeParity(repo, c1Tree)

    let htPath = headtree_path(repo)

    # 1. Missing file
    removeFile(htPath)
    check not fileExists(htPath)
    check go(dir, "status").exitCode == 0
    assertHeadTreeParity(repo, c1Tree)

    # 2. Truncated header (10 bytes)
    writeFile(htPath, "FRHT\x01\x00\x00\x00ab")
    check not try_load_headtree(repo, c1Tree).hit
    check go(dir, "status").exitCode == 0
    assertHeadTreeParity(repo, c1Tree)

    # 3. Corrupt magic
    var badMagic = readFile(htPath)
    badMagic[0] = 'X'
    writeFile(htPath, badMagic)
    check not headtree_header_matches(repo, c1Tree)
    check not try_load_headtree(repo, c1Tree).hit
    discard load_or_build_headtree(repo, c1Tree)
    assertHeadTreeParity(repo, c1Tree)

    # 4. Corrupt huge count (0xFFFFFFFF) must not OOM; cleanly rebuilds
    var hugeCount = readFile(htPath)
    hugeCount[40] = '\xff'
    hugeCount[41] = '\xff'
    hugeCount[42] = '\xff'
    hugeCount[43] = '\xff'
    writeFile(htPath, hugeCount)
    check not try_load_headtree(repo, c1Tree).hit
    check go(dir, "diff").exitCode == 0
    assertHeadTreeParity(repo, c1Tree)

    # 5. Trailing garbage bytes rejected and rebuilt
    let withGarbage = readFile(htPath) & "EXTRA"
    writeFile(htPath, withGarbage)
    check not try_load_headtree(repo, c1Tree).hit
    discard load_or_build_headtree(repo, c1Tree)
    assertHeadTreeParity(repo, c1Tree)

    # 6. Unsorted records rejected
    var rootRaw: array[32, uint8]
    check hex_to_raw32(c1Tree, rootRaw)
    var unsorted = "FRHT"
    put_u32(unsorted, FrhtVersion)
    for b in rootRaw: unsorted.add(chr(b))
    put_u32(unsorted, 2'u32)
    put_str_u32(unsorted, "./z.txt")
    put_u8(unsorted, 0'u8)
    for b in rootRaw: unsorted.add(chr(b))
    put_str_u32(unsorted, "./a.txt")
    put_u8(unsorted, 0'u8)
    for b in rootRaw: unsorted.add(chr(b))
    writeFile(htPath, unsorted)
    check not try_load_headtree(repo, c1Tree).hit
    discard load_or_build_headtree(repo, c1Tree)
    assertHeadTreeParity(repo, c1Tree)

    # 7. Stale treeOid after external ref mutation rebuilds transparently
    writeFile(dir / "c.txt", "three\n")
    check go(dir, "add", ".").exitCode == 0
    let c2Oid = go(dir, "commit", "-m", "c2").output.strip()
    let c2Tree = data.load_commit_obj(c2Oid, repo).treeOid
    assertHeadTreeParity(repo, c2Tree)
    let savedC2Cache = readFile(htPath)

    # Reset HEAD back to c1 then overwrite headtree.bin with stale c2 bytes
    check go(dir, "reset", "--hard", c1Oid).exitCode == 0
    assertHeadTreeParity(repo, c1Tree)
    writeFile(htPath, savedC2Cache)
    check not headtree_header_matches(repo, c1Tree)
    check go(dir, "status").exitCode == 0
    assertHeadTreeParity(repo, c1Tree)

  test "incremental delta parity across adds, edits, deletes, symlinks, checkout, reset, amend, merge, rebase, cherry-pick, stash, and pull":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    writeFile(dir / "keep.txt", "keep\n")
    writeFile(dir / "edit.txt", "v1\n")
    writeFile(dir / "del.txt", "remove me\n")
    writeFile(dir / "flip", "keep.txt")
    check go(dir, "add", ".").exitCode == 0
    let c1 = go(dir, "commit", "-m", "c1").output.strip()
    assertHeadTreeParity(repo, data.load_commit_obj(c1, repo).treeOid)

    # Edit, delete, add, and symlink mode flip in one commit
    writeFile(dir / "edit.txt", "v2\n")
    removeFile(dir / "del.txt")
    createDir(dir / "nested")
    writeFile(dir / "nested" / "new.txt", "brand new\n")
    let symOk = canCreateSymlinks()
    if symOk:
      removeFile(dir / "flip")
      create_symlink_entry("keep.txt", dir / "flip")
    check go(dir, "add", ".").exitCode == 0
    let c2 = go(dir, "commit", "-m", "c2").output.strip()
    let c2Tree = data.load_commit_obj(c2, repo).treeOid
    assertHeadTreeParity(repo, c2Tree)
    if symOk:
      let ht = load_or_build_headtree(repo, c2Tree)
      let idx = find_headtree_entry(ht, "./flip")
      check idx >= 0
      check ht.entries[idx].modeByte == ModeByteSymlink

    # Amend commit
    writeFile(dir / "edit.txt", "v2-amended\n")
    check go(dir, "add", "edit.txt").exitCode == 0
    let c2Amend = go(dir, "commit", "--amend", "-m", "c2 amended").output.strip()
    assertHeadTreeParity(repo, data.load_commit_obj(c2Amend, repo).treeOid)

    # Branch, commit, checkout, merge, cherry-pick, rebase
    check go(dir, "checkout", "--create", "--tag=feat").exitCode == 0
    writeFile(dir / "feat.txt", "feature\n")
    check go(dir, "add", "feat.txt").exitCode == 0
    let f1 = go(dir, "commit", "-m", "feat 1").output.strip()
    assertHeadTreeParity(repo, data.load_commit_obj(f1, repo).treeOid)

    check go(dir, "checkout", "--tag=main").exitCode == 0
    assertHeadTreeParity(repo, data.load_commit_obj(c2Amend, repo).treeOid)
    writeFile(dir / "main_only.txt", "main\n")
    check go(dir, "add", "main_only.txt").exitCode == 0
    let m1 = go(dir, "commit", "-m", "main 1").output.strip()
    assertHeadTreeParity(repo, data.load_commit_obj(m1, repo).treeOid)

    # Cherry-pick f1 onto main
    let cpRes = go(dir, "cherry_pick", f1)
    check cpRes.exitCode == 0
    let cpOid = cpRes.output.strip()
    assertHeadTreeParity(repo, data.load_commit_obj(cpOid, repo).treeOid)

    # Stash push on cpOid, switch to c1, stash pop (non-HEAD stash base must not clobber headtree.bin)
    writeFile(dir / "keep.txt", "stashed edit\n")
    check go(dir, "stash", "push").exitCode == 0
    assertHeadTreeParity(repo, data.load_commit_obj(cpOid, repo).treeOid)
    check go(dir, "reset", "--soft", m1).exitCode == 0
    assertHeadTreeParity(repo, data.load_commit_obj(m1, repo).treeOid)
    check go(dir, "reset", "--mixed", m1).exitCode == 0
    assertHeadTreeParity(repo, data.load_commit_obj(m1, repo).treeOid)
    check go(dir, "stash", "pop").exitCode == 0
    # headtree.bin must still match m1 (current HEAD), NOT cpOid (stash base)!
    assertHeadTreeParity(repo, data.load_commit_obj(m1, repo).treeOid)
    check go(dir, "restore", "keep.txt").exitCode == 0

    # Rebase feat onto main (m1)
    check go(dir, "checkout", "--tag=feat").exitCode == 0
    assertHeadTreeParity(repo, data.load_commit_obj(f1, repo).treeOid)
    check go(dir, "rebase", "main").exitCode == 0
    let rebasedOid = current_commit_oid(repo)
    assertHeadTreeParity(repo, data.load_commit_obj(rebasedOid, repo).treeOid)

    # Fast-forward merge feat into main
    check go(dir, "checkout", "--tag=main").exitCode == 0
    check go(dir, "merge", "--tag=feat").exitCode == 0
    assertHeadTreeParity(repo, data.load_commit_obj(rebasedOid, repo).treeOid)

    # Local clone + pull keeps headtree.bin warm
    let cloneDir = makeSandbox()
    defer: remove_dir_safe(cloneDir)
    check go(cloneDir, "clone_repo", "--remoterepotag", dir / ".Forrest").exitCode == 0
    assertHeadTreeParity(cloneDir / ".Forrest", data.load_commit_obj(rebasedOid, cloneDir / ".Forrest").treeOid)
    writeFile(dir / "pull_new.txt", "pulled\n")
    check go(dir, "add", "pull_new.txt").exitCode == 0
    let cPull = go(dir, "commit", "-m", "for pull").output.strip()
    check go(cloneDir, "set_remote", "--remotename=origin", "--remoteorigin=" & (dir / ".Forrest")).exitCode == 0
    check go(cloneDir, "pull", "origin", "main").exitCode == 0
    assertHeadTreeParity(cloneDir / ".Forrest", data.load_commit_obj(cPull, cloneDir / ".Forrest").treeOid)

  test "StatCacheEntry is pure POD with 32-byte raw OIDs and preserves racy-stat semantics":
    static:
      doAssert supportsCopyMem(StatCacheEntry)

    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    let fpath = dir / "sample.txt"
    writeFile(fpath, "payload\n")
    setLastModificationTime(fpath, getTime() - initDuration(seconds = 30))
    let st = lstat_entry(fpath)
    let expectedOid = hash_contents_for_OID("payload\n")
    var expectedRaw: array[32, uint8]
    check hex_to_raw32(expectedOid, expectedRaw)

    var cache = init_statcache()
    record_stat_from_raw(cache, "./sample.txt", st, expectedRaw, ModeByteRegular)
    save_statcache(repo, cache)

    let loaded = load_statcache(repo)
    let rawHit = stat_matches_raw(loaded, "./sample.txt", st)
    check rawHit.hit
    check rawHit.oidRaw == expectedRaw
    check rawHit.modeByte == ModeByteRegular

    let hexHit = stat_matches(loaded, "./sample.txt", st)
    check hexHit.hit
    check hexHit.oid == expectedOid
    check hexHit.mode == modeRegular

    # Corrupt huge count in statcache.bin must not OOM; returns empty cache cleanly
    var badSc = readFile(statcache_path(repo))
    badSc[20] = '\xff'
    badSc[21] = '\xff'
    badSc[22] = '\xff'
    badSc[23] = '\xff'
    writeFile(statcache_path(repo), badSc)
    let healed = load_statcache(repo)
    check healed.entries.len == 0

  test "legacy v1 repository without treeOid works cleanly and upgrades to v2 with headtree.bin":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    writeFile(dir / "legacy.txt", "v1 content\n")
    let blobOid = hash_contents_for_OID("v1 content\n")
    data.write_object_raw(blobOid, "v1 content\n", repo)
    var content = initTable[string, seq[string]]()
    content["./legacy.txt"] = @[blobOid]
    serialize_and_write_forrest(content, repo)
    let v1Commit = COMMIT(
      commitMessage: "legacy v1 commit",
      authorName: "Tester",
      authorEmail: "tester@example.com",
      timestamp: "2026-01-01T00:00:00Z",
      treeOid: "",
      commitContent: content,
      changes: content,
      modes: initTable[string, string](),
      parents: @[])
    let v1Oid = data.write_commit_objects(v1Commit.toJson(), repo)
    point_branch("main", v1Oid, repo)

    # Full-tree readers work on v1 HEAD without headtree.bin
    check not fileExists(headtree_path(repo))
    let st1 = go(dir, "status")
    check st1.exitCode == 0
    check "modified:" notin st1.output
    check go(dir, "diff").exitCode == 0

    # Committing v2 on top of v1 parent builds accurate headtree.bin with both files
    writeFile(dir / "added.txt", "v2 addition\n")
    check go(dir, "add", "added.txt").exitCode == 0
    let v2Oid = go(dir, "commit", "-m", "v2 on v1").output.strip()
    let v2Tree = data.load_commit_obj(v2Oid, repo).treeOid
    assertHeadTreeParity(repo, v2Tree)
    let ht = load_or_build_headtree(repo, v2Tree)
    check ht.entries.len == 2
    check find_headtree_entry(ht, "./legacy.txt") >= 0
    check find_headtree_entry(ht, "./added.txt") >= 0

    # Checkout back to v1 and forward to v2 (tests v1->v2 switch_to_commit oldWasEmpty=false guard)
    check go(dir, "checkout", "--tag=" & v1Oid).exitCode == 0
    check not fileExists(dir / "added.txt")
    removeFile(headtree_path(repo))
    check go(dir, "checkout", "--tag=main").exitCode == 0
    assertHeadTreeParity(repo, v2Tree)
    check load_or_build_headtree(repo, v2Tree).entries.len == 2

  test "streamed FRHT spans match a tree rebuild across inserts, edits, and corrupt fallback":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    proc commitMsg(msg: string): string =
      let res = go(dir, "commit", "-m", msg)
      check res.exitCode == 0
      res.output.strip()
    proc replay(oldOid, newOid, oldRaw, expectRaw: string, deltas: seq[HeadTreeDelta],
        oldWasEmpty: bool) =
      let trees = repo / "trees"
      let hidden = repo / "trees_span_hidden"
      writeFile(headtree_path(repo), if oldWasEmpty: "not-a-headtree" else: oldRaw)
      moveDir(trees, hidden)
      var failed = ""
      try:
        stream_update_headtree_from_deltas(repo, oldOid, newOid, deltas, oldWasEmpty)
      except CatchableError as e:
        failed = e.msg
      moveDir(hidden, trees)
      check failed.len == 0
      check readFile(headtree_path(repo)) == expectRaw

    writeFile(dir / "b.txt", "b\n")
    writeFile(dir / "m.txt", "m\n")
    writeFile(dir / "z.txt", "z\n")
    check go(dir, "add", ".").exitCode == 0
    let baseOid = commitMsg("base")
    let baseTree = data.load_commit_obj(baseOid, repo).treeOid
    assertHeadTreeParity(repo, baseTree)
    let baseRaw = readFile(headtree_path(repo))
    let baseHt = decode_headtree_bin(baseRaw, build_headtree_from_tree(repo, baseTree).rootOid)
    var born: seq[HeadTreeDelta] = @[]
    for e in baseHt.entries:
      born.add(HeadTreeDelta(path: e.path, present: true, oidRaw: e.oidRaw, modeByte: e.modeByte))
    replay("", baseTree, baseRaw, baseRaw, born, true)

    writeFile(dir / "a.txt", "leading\n")
    writeFile(dir / "b.txt", "b-edit\n")
    removeFile(dir / "m.txt")
    create_symlink_entry("b.txt", dir / "m.txt")
    writeFile(dir / "n.txt", "interior\n")
    writeFile(dir / "zz.txt", "trailing\n")
    check go(dir, "rm", "z.txt").exitCode == 0
    check go(dir, "add", "a.txt", "b.txt", "m.txt", "n.txt", "zz.txt").exitCode == 0
    let midOid = commitMsg("spans")
    let midTree = data.load_commit_obj(midOid, repo).treeOid
    assertHeadTreeParity(repo, midTree)
    let midRaw = readFile(headtree_path(repo))
    let midHt = load_or_build_headtree(repo, midTree)
    var deltas: seq[HeadTreeDelta] = @[]
    var i = 0
    var j = 0
    while i < baseHt.entries.len or j < midHt.entries.len:
      let oldLeft = i < baseHt.entries.len
      let newLeft = j < midHt.entries.len
      if newLeft and (not oldLeft or midHt.entries[j].path < baseHt.entries[i].path):
        let e = midHt.entries[j]
        deltas.add(HeadTreeDelta(path: e.path, present: true, oidRaw: e.oidRaw, modeByte: e.modeByte))
        inc j
      elif oldLeft and (not newLeft or baseHt.entries[i].path < midHt.entries[j].path):
        deltas.add(HeadTreeDelta(path: baseHt.entries[i].path, present: false))
        inc i
      else:
        let o = baseHt.entries[i]
        let n = midHt.entries[j]
        if o.oidRaw != n.oidRaw or o.modeByte != n.modeByte:
          deltas.add(HeadTreeDelta(path: n.path, present: true, oidRaw: n.oidRaw, modeByte: n.modeByte))
        inc i
        inc j
    replay(baseTree, midTree, baseRaw, midRaw, deltas, false)
    check midHt.entries[0].path == "./a.txt"
    check midHt.entries[^1].path == "./zz.txt"
    check midHt.entries[2].modeByte == ModeByteSymlink
    check find_headtree_entry(midHt, "./z.txt") == -1

    var corrupt = readFile(headtree_path(repo))
    var off = FrhtHeaderLen
    for e in midHt.entries:
      let modeAt = off + 4 + e.path.len
      if e.path == "./b.txt":
        corrupt[modeAt] = '\x7f'
        break
      off = modeAt + 33
    writeFile(headtree_path(repo), corrupt)
    writeFile(dir / "c.txt", "after corrupt\n")
    check go(dir, "add", "c.txt").exitCode == 0
    let healedTree = data.load_commit_obj(commitMsg("heal corrupt body"), repo).treeOid
    assertHeadTreeParity(repo, healedTree)

    var stale = readFile(headtree_path(repo))
    stale[8] = char(uint8(stale[8]) xor 1'u8)
    writeFile(headtree_path(repo), stale)
    writeFile(dir / "c.txt", "after stale header\n")
    check go(dir, "add", "c.txt").exitCode == 0
    let staleTree = data.load_commit_obj(commitMsg("heal stale header"), repo).treeOid
    assertHeadTreeParity(repo, staleTree)

    check go(dir, "rm", "a.txt", "b.txt", "c.txt", "m.txt", "n.txt", "zz.txt").exitCode == 0
    let emptyTree = data.load_commit_obj(commitMsg("delete all"), repo).treeOid
    assertHeadTreeParity(repo, emptyTree)
    check readFile(headtree_path(repo)).len == FrhtHeaderLen
