import std/[algorithm, atomics, os, strutils, unittest]

import scale_helpers
import ../cli/[commitbase, data]
import ../lib/[binio, headcache, headcodec, lmdbstore, lmdbtxn, repopath]

var gPhase: Atomic[int]

proc snap_writer(path: string) {.thread.} =
  var spins = 0
  while gPhase.load < 1 and spins < 5000:
    sleep(1)
    inc spins
  if gPhase.load < 1:
    gPhase.store(2)
    return
  var oid, extra: array[32, uint8]
  doAssert hex_to_raw32(repeat('2', 64), oid)
  doAssert hex_to_raw32(repeat('3', 64), extra)
  var deltas = @[
    HeadTreeDelta(path: "./snap.txt", present: true, oidRaw: oid, modeByte: ModeByteRegular),
    HeadTreeDelta(path: "./extra.txt", present: true, oidRaw: extra, modeByte: ModeByteRegular)]
  stream_update_headtree_from_deltas(path, repeat('a', 64), repeat('c', 64), deltas, false)
  gPhase.store(2)

proc entry(path: string, n: int): HeadTreeEntry =
  result.path = path
  result.modeByte = ModeByteRegular
  result.oidRaw[0] = uint8(n)

suite "Phase 28 head row codec and incremental publish":
  setup:
    useIsolatedGlobalConfig()
    if not fileExists(cliBin()):
      buildBinaries()

  test "ordered overflow matches full-path byte order":
    let maxKey = 8
    var entries = @[
      entry("a", 1),
      entry("abc", 2),
      entry("0123456", 3),
      entry("01234567", 4),
      entry("01234567XYZ", 5),
      entry("0123456a", 6),
      entry("foo-bar", 7),
      entry("foo.txt", 8),
      entry("foo/z", 9)]
    entries.sort(proc(a, b: HeadTreeEntry): int = cmp(a.path, b.path))
    let packed = pack_head_entries(entries, maxKey)
    check packed.err.len == 0
    var prev = ""
    var sawGroup = false
    for row in packed.rows:
      if prev.len > 0:
        check cmp(prev, row.key) < 0
      prev = row.key
      if row.key == "01234567":
        sawGroup = true
        check row.val.len > InlineLen
    check sawGroup
    let back = unpack_head_rows(packed.rows, maxKey)
    check back.err.len == 0
    check back.entries.len == entries.len
    for i in 0 ..< entries.len:
      check back.entries[i].path == entries[i].path
      check back.entries[i].oidRaw == entries[i].oidRaw
    var bad = ""
    put_u32(bad, 2'u32)
    put_str_u32(bad, "01234567b")
    bad.add(encode_mode_oid(ModeByteRegular, entries[0].oidRaw))
    put_str_u32(bad, "01234567a")
    bad.add(encode_mode_oid(ModeByteRegular, entries[0].oidRaw))
    check decode_head_group(bad, "01234567").err.len > 0

  test "long paths, one-file touch count, injected failure, and empty tree":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    writeFile(dir / "a.txt", "v1\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check go(dir, "commit", "-m", "base").exitCode == 0
    writeFile(dir / "a.txt", "v2\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let edited = commit("edit", repoDir = repo)
    check is_oid_hex(edited)
    check head_rows_touched() == 1
    let tree = data.load_commit_obj(edited, repo).treeOid
    check headtree_header_matches(repo, tree)
    let loaded = try_load_headtree(repo, tree)
    check loaded.hit
    check loaded.tree.entries.len == 1
    check loaded.tree.entries[0].path == "./a.txt"

    check repo_support_error(repo).len == 0
    let maxKey = lmdb_max_key(repo)
    check maxKey >= 32
    let exact = "./" & repeat('e', maxKey - 2)
    let longer = exact & "-tail"
    let neighbor = "./" & repeat('f', maxKey)
    check exact.len == maxKey
    check longer.len > maxKey
    var longDeltas = newSeq[HeadTreeDelta]()
    for path in ["./a.txt", exact, longer, neighbor, "./z.txt"]:
      var raw: array[32, uint8]
      check hex_to_raw32(repeat("ab", 32), raw)
      raw[0] = uint8(longDeltas.len + 1)
      longDeltas.add(HeadTreeDelta(path: path, present: true, oidRaw: raw, modeByte: ModeByteRegular))
    let synthetic = repeat('d', 64)
    stream_update_headtree_from_deltas(repo, tree, synthetic, longDeltas, false)
    check head_rows_touched() == 4
    check headtree_header_matches(repo, synthetic)
    let longLoaded = try_load_headtree(repo, synthetic)
    check longLoaded.hit
    var expect = newSeq[string]()
    for d in longDeltas:
      expect.add(d.path)
    sort(expect)
    check longLoaded.tree.entries.len == expect.len
    for i, path in expect:
      check longLoaded.tree.entries[i].path == path
    let found = lookup_head_entry(repo, synthetic, longer)
    check found.hit
    check found.entry.path == longer
    let exactHit = lookup_head_entry(repo, synthetic, exact)
    check exactHit.hit

    lmdb_fail_next_write(repo, 1)
    var flipped: array[32, uint8]
    check hex_to_raw32(repeat("bc", 32), flipped)
    let failedDelta = HeadTreeDelta(
      path: "./a.txt", present: true, oidRaw: flipped, modeByte: ModeByteSymlink)
    stream_update_headtree_from_deltas(repo, synthetic, repeat('e', 64), [failedDelta], false)
    check headtree_header_matches(repo, synthetic)
    check not headtree_header_matches(repo, repeat('e', 64))
    stream_update_headtree_from_deltas(repo, repeat('9', 64), tree, [], false)
    check headtree_header_matches(repo, tree)
    let healed = try_load_headtree(repo, tree)
    check healed.hit
    check healed.tree.entries.len == 1
    check healed.tree.entries[0].modeByte == ModeByteRegular

    check go(dir, "rm", "a.txt").exitCode == 0
    let emptied = commit("delete all", repoDir = repo)
    check is_oid_hex(emptied)
    let emptyTree = data.load_commit_obj(emptied, repo).treeOid
    check headtree_header_matches(repo, emptyTree)
    check try_load_headtree(repo, emptyTree).tree.entries.len == 0
    check not fileExists(repo / "serialized" / "headtree.bin")

  test "a reader snapshot stays stable while the head cache commits":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    check repo_support_error(repo).len == 0
    var oid: array[32, uint8]
    check hex_to_raw32(repeat('1', 64), oid)
    stream_update_headtree_from_deltas(repo, "", repeat('a', 64), [
      HeadTreeDelta(path: "./snap.txt", present: true, oidRaw: oid, modeByte: ModeByteRegular)], true)
    check headtree_header_matches(repo, repeat('a', 64))
    gPhase.store(0)
    var writer: Thread[string]
    createThread(writer, snap_writer, repo)
    let held = lmdb_with_read(repo, proc(view: LmdbView): string {.gcsafe.} =
      var oid: array[32, uint8]
      if not hex_to_raw32(repeat('1', 64), oid):
        return "bad oid"
      let original = encode_mode_oid(ModeByteRegular, oid)
      let first = view_fetch(view, dbHeadtree, "./snap.txt")
      if not first.found or first.val != original:
        return "stale start"
      gPhase.store(1)
      var spins = 0
      while gPhase.load < 2 and spins < 5000:
        sleep(1)
        inc spins
      let second = view_fetch(view, dbHeadtree, "./snap.txt")
      let extra = view_fetch(view, dbHeadtree, "./extra.txt")
      if second.val != original or extra.found:
        return "snapshot moved"
      "")
    joinThread(writer)
    check held.len == 0
    check headtree_header_matches(repo, repeat('c', 64))
    let updated = lookup_head_entry(repo, repeat('c', 64), "./snap.txt")
    check updated.hit
    check updated.entry.oidRaw[0] == uint8(0x22)
    check lookup_head_entry(repo, repeat('c', 64), "./extra.txt").hit
