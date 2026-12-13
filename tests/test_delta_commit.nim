import std/[os, strutils, tables, unittest]

import scale_helpers
import ../TYPEDEFS/indexObj
import ../cli/[data, stage]
import ../lib/[filehasher, historystore, repopath, serializeinteractions, statcache, treestore]

suite "Phase 18 delta-only index, single-pass commit, and batched history shards":
  setup:
    ensureBinariesBuilt()

  test "delta-only index.bin on add ., clean re-add, unborn repo, and stage_add_cached":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    for d in 0 ..< 10:
      let sub = dir / ("d" & $d)
      createDir(sub)
      for f in 0 ..< 20:
        writeFile(sub / ("f" & $f & ".txt"), "seed " & $d & "-" & $f & "\n")

    check go(dir, "write_tree").exitCode == 0
    check fileExists(repo / "serialized" / "Forrest.json")
    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == 200
    removeFile(repo / "serialized" / "Forrest.json")

    let c1 = go(dir, "commit", "-m", "initial 200 files")
    check c1.exitCode == 0

    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == 0
    check getFileSize(repo / "serialized" / "index.bin") == 12
    check "nothing to commit" in go(dir, "commit", "-m", "noop").output
    check go(dir, "checkout", "--create", "--tag=other").exitCode == 0
    check go(dir, "checkout", "--tag=main").exitCode == 0

    for i in 0 ..< 5:
      writeFile(dir / ("d" & $i) / "f0.txt", "edited " & $i & "\n")
    removeFile(dir / "d6" / "f1.txt")
    removeFile(dir / "d7" / "f2.txt")
    for i in 0 ..< 3:
      writeFile(dir / "d9" / ("new_" & $i & ".txt"), "brand new " & $i & "\n")

    check go(dir, "add", ".").exitCode == 0
    let idx = return_index_as_table(repo)
    check idx.len == 10
    check getFileSize(repo / "serialized" / "index.bin") < 2048
    check idx["./d0/f0.txt"].action == actionAdd
    check idx["./d6/f1.txt"].action == actionDelete
    check idx["./d9/new_0.txt"].action == actionAdd
    check not idx.hasKey("./d0/f1.txt")

    var directIdx = return_index_as_table(repo)
    var sc = load_statcache(repo)
    writeFile(dir / "d0" / "f0.txt", "seed 0-0\n")
    check stage_add_cached(repo, directIdx, sc, "./d0/f0.txt")
    check not directIdx.hasKey("./d0/f0.txt")
    writeFile(dir / "d0" / "f1.txt", "changed directly\n")
    check stage_add_cached(repo, directIdx, sc, "./d0/f1.txt")
    check directIdx.hasKey("./d0/f1.txt")

  test "reverting staged modification, deletion, new file, and mode flip unstages cleanly":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    writeFile(dir / "a.txt", "orig a\n")
    writeFile(dir / "b.txt", "orig b\n")
    let symOk = canCreateSymlinks()
    if symOk:
      create_symlink_entry("orig_target", dir / "link.txt")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "base").exitCode == 0

    writeFile(dir / "a.txt", "modified a\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check return_index_as_table(repo).len == 1
    writeFile(dir / "a.txt", "orig a\n")
    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == 0
    check "nothing to commit" in go(dir, "commit", "-m", "empty1").output

    removeFile(dir / "b.txt")
    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo)["./b.txt"].action == actionDelete
    writeFile(dir / "b.txt", "orig b\n")
    check go(dir, "add", "b.txt").exitCode == 0
    check return_index_as_table(repo).len == 0
    check "nothing to commit" in go(dir, "commit", "-m", "empty2").output

    writeFile(dir / "tmp_new.txt", "ephemeral\n")
    check go(dir, "add", "tmp_new.txt").exitCode == 0
    check return_index_as_table(repo).hasKey("./tmp_new.txt")
    removeFile(dir / "tmp_new.txt")
    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == 0

    if symOk:
      remove_worktree_entry(dir / "link.txt")
      writeFile(dir / "link.txt", "orig_target")
      check go(dir, "add", "link.txt").exitCode == 0
      check return_index_as_table(repo).len == 1
      check return_index_as_table(repo)["./link.txt"].mode == modeRegular
      removeFile(dir / "link.txt")
      create_symlink_entry("orig_target", dir / "link.txt")
      check go(dir, "add", ".").exitCode == 0
      check return_index_as_table(repo).len == 0
      check "nothing to commit" in go(dir, "commit", "-m", "empty3").output

  test "merge conflict resolved to ours stays stageable and committable":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    writeFile(dir / "shared.txt", "base\n")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "base").exitCode == 0

    check go(dir, "checkout", "--create", "--tag=feat").exitCode == 0
    writeFile(dir / "shared.txt", "theirs\n")
    check go(dir, "add", "shared.txt").exitCode == 0
    check go(dir, "commit", "-m", "theirs change").exitCode == 0

    check go(dir, "checkout", "--tag=main").exitCode == 0
    writeFile(dir / "shared.txt", "ours\n")
    check go(dir, "add", "shared.txt").exitCode == 0
    check go(dir, "commit", "-m", "ours change").exitCode == 0

    let mRes = go(dir, "merge", "--tag=feat")
    check "conflicts:" in mRes.output
    writeFile(dir / "shared.txt", "ours\n")
    check go(dir, "add", "shared.txt").exitCode == 0
    check return_index_as_table(repo).hasKey("./shared.txt")
    let merged = go(dir, "commit", "-m", "merge keeping ours")
    check merged.exitCode == 0
    let mOid = merged.output.strip()
    check isOid(mOid)
    check load_commit_obj(mOid, repo).parents.len == 2
    check return_index_as_table(repo).len == 0

  test "missing blob self-heals on committed repo while index.bin remains empty":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    writeFile(dir / "heal.txt", "important committed payload\n")
    writeFile(dir / "other.txt", "other file\n")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "initial").exitCode == 0

    let oid = hash_contents_for_OID("important committed payload\n")
    let blobPath = repo / "objects" / oid[0 .. 1] / oid[2 .. ^1]
    check fileExists(blobPath)
    removeFile(blobPath)
    check not fileExists(blobPath)

    check go(dir, "add", ".").exitCode == 0
    check fileExists(blobPath)
    check get_object(oid, repo) == "important committed payload\n"
    check return_index_as_table(repo).len == 0

  test "re-adding deleted files preserves history and brand-new files stay lazy":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    writeFile(dir / "keep.txt", "keep v1\n")
    writeFile(dir / "revive.txt", "revive v1\n")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "c1").exitCode == 0
    check countFilesUnder(repo / "histories") == 0

    writeFile(dir / "keep.txt", "keep v2\n")
    removeFile(dir / "revive.txt")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "c2").exitCode == 0
    check countFilesUnder(repo / "histories") == 2

    writeFile(dir / "fresh.txt", "brand new file\n")
    writeFile(dir / "revive.txt", "revive v2\n")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "c3").exitCode == 0

    check countFilesUnder(repo / "histories") == 2
    check not read_history_shard(repo, "./fresh.txt").found
    let revivedHist = get_path_history(repo, "./revive.txt")
    check revivedHist == @[
      hash_contents_for_OID("revive v1\n"),
      hash_contents_for_OID("revive v2\n")]

    var tBatch = init_tree_write_batch(repo)
    let c3Obj = load_commit_obj(current_commit_oid(repo), repo)
    var idx = initTable[string, IndexEntry]()
    idx["./keep.txt"] = IndexEntry(action: actionDelete, oid: "", mode: "")
    idx["./keep.txt/child.txt"] = IndexEntry(action: actionAdd,
      oid: hash_contents_for_OID("child\n"), mode: modeRegular)
    idx["./nonexistent.txt"] = IndexEntry(action: actionDelete, oid: "", mode: "")
    let applied = apply_index_to_tree(repo, tBatch, c3Obj.treeOid, idx)
    check applied.error.len == 0
    check applied.changes.len == 3
    var byPath = initTable[string, AppliedTreeLeaf]()
    for ch in applied.changes:
      byPath[ch.path] = ch
    check byPath["./keep.txt"].prevFound
    check byPath["./keep.txt"].prevOid == hash_contents_for_OID("keep v2\n")
    check not byPath["./keep.txt/child.txt"].prevFound
    check not byPath["./nonexistent.txt"].prevFound

  test "1000+ file clustered and scattered commits produce exact trees and parallel history shards":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    let clusterDir = dir / "cluster" / "sub"
    createDir(clusterDir)
    for i in 0 ..< 1000:
      writeFile(clusterDir / ("c_" & align($i, 4, '0') & ".txt"), "cluster v1 " & $i & "\n")
    for d in 0 ..< 100:
      let sdir = dir / ("s_" & align($d, 2, '0'))
      createDir(sdir)
      for f in 0 ..< 11:
        writeFile(sdir / ("f_" & align($f, 2, '0') & ".txt"), "scat v1 " & $d & "-" & $f & "\n")

    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == 2100
    let c1Res = go(dir, "commit", "-m", "initial 2100")
    check c1Res.exitCode == 0
    let c1 = c1Res.output.strip()
    check countFilesUnder(repo / "histories") == 0
    let treesAfterC1 = countFilesUnder(repo / "trees")
    check treesAfterC1 == 103

    for i in 0 ..< 1000:
      writeFile(clusterDir / ("c_" & align($i, 4, '0') & ".txt"), "cluster v2 " & $i & "\n")
    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == 1000
    let c2Res = go(dir, "commit", "-m", "clustered 1000 edits")
    check c2Res.exitCode == 0
    let c2 = c2Res.output.strip()
    check load_commit_obj(c2, repo).changedCount == 1000
    check (countFilesUnder(repo / "trees") - treesAfterC1) == 3
    check countFilesUnder(repo / "histories") == 1000
    check countTmpFiles(repo / "histories") == 0
    let treesAfterC2 = countFilesUnder(repo / "trees")

    for d in 0 ..< 100:
      let sdir = dir / ("s_" & align($d, 2, '0'))
      for f in 0 ..< 10:
        writeFile(sdir / ("f_" & align($f, 2, '0') & ".txt"), "scat v2 " & $d & "-" & $f & "\n")
    check go(dir, "add", ".").exitCode == 0
    check return_index_as_table(repo).len == 1000
    let c3Res = go(dir, "commit", "-m", "scattered 1000 edits")
    check c3Res.exitCode == 0
    let c3 = c3Res.output.strip()
    check load_commit_obj(c3, repo).changedCount == 1000
    check (countFilesUnder(repo / "trees") - treesAfterC2) == 101
    check countFilesUnder(repo / "histories") == 2000
    check countTmpFiles(repo / "histories") == 0

    let st = go(dir, "status")
    check st.exitCode == 0
    check "  modified:" notin st.output
    check "  new:" notin st.output
    check "  deleted:" notin st.output

    check get_path_history(repo, "./cluster/sub/c_0420.txt") == @[
      hash_contents_for_OID("cluster v1 420\n"),
      hash_contents_for_OID("cluster v2 420\n")]
    check get_path_history(repo, "./s_42/f_05.txt") == @[
      hash_contents_for_OID("scat v1 42-5\n"),
      hash_contents_for_OID("scat v2 42-5\n")]
    check not read_history_shard(repo, "./s_42/f_10.txt").found
    let dRes = go(dir, "diff", "--from=" & c2, "--to=" & c3, "s_42/f_05.txt")
    check dRes.exitCode == 0
    check "-scat v1 42-5" in dRes.output
    check "+scat v2 42-5" in dRes.output
    discard c1

  test "HistoryWriteBatch handles duplicate paths and legacy Forrest.json cleanly":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"

    var legacy = initTable[string, seq[string]]()
    let o1 = hash_contents_for_OID("leg1\n")
    let o2 = hash_contents_for_OID("leg2\n")
    legacy["./leg.txt"] = @[o1]
    serialize_and_write_forrest(legacy, repo)
    var legBatch = init_history_write_batch(repo)
    check legBatch.legacyExists
    queue_history_append(legBatch, "./leg.txt", o2, modeRegular, o1, modeRegular)
    flush_history_batch(legBatch)
    check get_path_history(repo, "./leg.txt") == @[o1, o2]

    removeFile(repo / "serialized" / "Forrest.json")
    var dupBatch = init_history_write_batch(repo)
    let o3 = hash_contents_for_OID("dup3\n")
    for i in 0 ..< 70:
      let p = "./item_" & $i & ".txt"
      let a = hash_contents_for_OID("a_" & $i)
      let b = hash_contents_for_OID("b_" & $i)
      queue_history_append(dupBatch, p, b, modeRegular, a, modeRegular)
    queue_history_append(dupBatch, "./item_0.txt", o3, modeRegular,
      hash_contents_for_OID("b_0"), modeRegular)
    flush_history_batch(dupBatch)
    check get_path_history(repo, "./item_0.txt").len == 3
    check get_path_history(repo, "./item_0.txt")[^1] == o3

  test "wide directory raw merge is byte-identical and skips legacy flat stats":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    var batch = init_tree_write_batch(repo)
    check not batch.hasLegacyFlat
    createDir(repo / "trees" / "ab")
    check not init_tree_write_batch(repo).hasLegacyFlat

    proc leaf(i: int): string = "k" & align($i, 3, '0')
    proc body(name, rev: string): string = hash_contents_for_OID(name & ":" & rev)
    let editName = "e_edit"
    let delName = "d_del"
    let modeName = "m_mode"
    let addName = "a_new"
    let oldEdit = body(editName, "v1")
    let newEdit = body(editName, "v2")
    let delOid = body(delName, "v1")
    let modeOid = body(modeName, "v1")
    let addOid = body(addName, "v1")

    var baseIdx = initTable[string, IndexEntry]()
    var expectBase: seq[TreeEntry] = @[]
    for i in 0 ..< 500:
      let name = leaf(i)
      let oid = body(name, "v1")
      baseIdx["./" & name] = IndexEntry(action: actionAdd, oid: oid, mode: modeRegular)
      expectBase.add(TreeEntry(kind: TreeKindFile, name: name, oid: oid))
    baseIdx["./" & editName] = IndexEntry(action: actionAdd, oid: oldEdit, mode: modeRegular)
    baseIdx["./" & delName] = IndexEntry(action: actionAdd, oid: delOid, mode: modeRegular)
    baseIdx["./" & modeName] = IndexEntry(action: actionAdd, oid: modeOid, mode: modeRegular)
    expectBase.add(TreeEntry(kind: TreeKindFile, name: delName, oid: delOid))
    expectBase.add(TreeEntry(kind: TreeKindFile, name: editName, oid: oldEdit))
    expectBase.add(TreeEntry(kind: TreeKindFile, name: modeName, oid: modeOid))
    let base = apply_index_to_tree(repo, batch, "", baseIdx, collectChanges = false)
    check base.error.len == 0
    check get_tree_raw(base.oid, repo) == encode_tree_node(expectBase)

    var delta = initTable[string, IndexEntry]()
    delta["./" & editName] = IndexEntry(action: actionAdd, oid: newEdit, mode: modeRegular)
    delta["./" & delName] = IndexEntry(action: actionDelete, oid: "", mode: "")
    delta["./" & modeName] = IndexEntry(action: actionAdd, oid: modeOid, mode: modeSymlink)
    delta["./" & addName] = IndexEntry(action: actionAdd, oid: addOid, mode: modeRegular)
    let applied = apply_index_to_tree(repo, batch, base.oid, delta)
    check applied.error.len == 0
    var expectNext: seq[TreeEntry] = @[]
    for i in 0 ..< 500:
      let name = leaf(i)
      expectNext.add(TreeEntry(kind: TreeKindFile, name: name, oid: body(name, "v1")))
    expectNext.add(TreeEntry(kind: TreeKindFile, name: addName, oid: addOid))
    expectNext.add(TreeEntry(kind: TreeKindFile, name: editName, oid: newEdit))
    expectNext.add(TreeEntry(kind: TreeKindLink, name: modeName, oid: modeOid))
    let want = encode_tree_node(expectNext)
    check get_tree_raw(applied.oid, repo) == want
    check hash_contents_for_OID(want) == applied.oid
    check applied.changes.len == 4
    check applied.changes[0].path == "./" & delName
    check applied.changes[0].action == actionDelete
    check applied.changes[0].prevFound
    check applied.changes[0].prevOid == delOid
    check applied.changes[0].prevMode == modeRegular
    check applied.changes[1].path == "./" & addName
    check not applied.changes[1].prevFound
    check applied.changes[1].newOid == addOid
    check applied.changes[1].newMode == modeRegular
    check applied.changes[2].path == "./" & editName
    check applied.changes[2].prevFound
    check applied.changes[2].prevOid == oldEdit
    check applied.changes[2].newOid == newEdit
    check applied.changes[2].prevMode == modeRegular
    check applied.changes[3].path == "./" & modeName
    check applied.changes[3].prevFound
    check applied.changes[3].prevOid == modeOid
    check applied.changes[3].newOid == modeOid
    check applied.changes[3].prevMode == modeRegular
    check applied.changes[3].newMode == modeSymlink

    let sharded = repo / "trees" / applied.oid[0 .. 1] / applied.oid[2 .. ^1]
    let flat = repo / "trees" / applied.oid
    check fileExists(sharded)
    moveFile(sharded, flat)
    var legacyBatch = init_tree_write_batch(repo)
    check legacyBatch.hasLegacyFlat
    let entries = decode_tree_node(get_tree_raw(applied.oid, repo))
    check write_tree_node(legacyBatch, entries) == applied.oid
    check fileExists(flat)
    check not fileExists(sharded)
