import std/[os, strutils, tables, times, unittest]

import helpers
import ../TYPEDEFS/indexObj
import ../cli/[data, stage_parallel, worktree_scan]
import ../lib/[filehasher, headcache, indexcodec, objectcodec, repopath, serializeinteractions, statcache]

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc count_tmp_files(objectsDir: string): int =
  for path in walkDirRec(objectsDir, yieldFilter = {pcFile}):
    if ".tmp." in extractFilename(path):
      inc result

proc backdate_and_refresh(dir, repoDir: string, relPaths: seq[string]) =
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

proc can_create_symlinks(): bool =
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

suite "parallel blob staging and release cli isolation":
  setup:
    useIsolatedGlobalConfig()
    if not fileExists(cliBin()):
      buildBinaries()

  test "cold parallel add stages 2000 nested files with byte-identical compressed blobs":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    const NumDirs = 20
    const FilesPerDir = 100
    for d in 0 ..< NumDirs:
      let sub = dir / ("pkg_" & align($d, 2, '0'))
      createDir(sub)
      for f in 0 ..< FilesPerDir:
        let body = "dir=" & $d & " file=" & $f & " payload=" & repeat("abc123", 12) & "\n"
        writeFile(sub / ("mod_" & align($f, 3, '0') & ".txt"), body)

    let added = go(dir, "add", ".")
    check added.exitCode == 0
    check count_tmp_files(repoDir / "objects") == 0

    let idx = return_index_as_table(repoDir)
    check idx.len == NumDirs * FilesPerDir

    # Spot-check every directory's files for exact OID, FRZ1 header, and decoded content
    for d in 0 ..< NumDirs:
      for f in [0, 49, 99]:
        let rel = "pkg_" & align($d, 2, '0') & "/mod_" & align($f, 3, '0') & ".txt"
        let key = "./" & rel
        check idx.hasKey(key)
        check idx[key].action == actionAdd
        check idx[key].mode == modeRegular
        let expectedBody = "dir=" & $d & " file=" & $f & " payload=" & repeat("abc123", 12) & "\n"
        let expectedOid = hash_contents_for_OID(expectedBody)
        check idx[key].oid == expectedOid
        let sharded = repoDir / "objects" / expectedOid[0 .. 1] / expectedOid[2 .. ^1]
        check fileExists(sharded)
        let onDisk = readFile(sharded)
        check onDisk.startsWith(frzMagic)
        check get_object(expectedOid, repoDir) == expectedBody

    # Verify CLI hash_object matches parallel staged OID
    let sampleRel = "pkg_05/mod_042.txt"
    let singleHash = go(dir, "hash_object", "--filename=" & sampleRel)
    check singleHash.exitCode == 0
    check singleHash.output.strip() == idx["./" & sampleRel].oid

  test "concurrent duplicate blobs across directories never corrupt or leave temp files":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    let payloads = [
      "",
      "identical license header\n",
      repeat("dup-block-", 200) & "\n",
      "short\n",
      repeat("x", 4096),
      "line1\nline2\nline3\n"
    ]
    var items: seq[WalkEntry] = @[]
    for d in 0 ..< 20:
      let sub = dir / ("dup_" & $d)
      createDir(sub)
      for f in 0 ..< 30:
        let name = "f_" & $f & ".txt"
        let p = sub / name
        writeFile(p, payloads[f mod payloads.len])
        items.add(WalkEntry(key: "./dup_" & $d & "/" & name, native: p, mode: modeRegular))

    # Exercise direct multi-worker batch with 8 threads on 600 files sharing 6 unique blobs
    var cache = load_statcache(repoDir)
    var batch = init_object_write_batch(repoDir)
    let tasks = hash_worktree_batch(items, cache, batch, maxWorkers = 8)
    check tasks.len == 600
    when compileOption("threads"):
      check batch.allShardsEnsured
    else:
      check batch.ensuredShards.len > 0
    check count_tmp_files(repoDir / "objects") == 0
    for i, t in tasks:
      check t.error.len == 0
      check not t.fromCache
      let expected = payloads[(i mod 30) mod payloads.len]
      check t.oid == hash_contents_for_OID(expected)
      check get_object(t.oid, repoDir) == expected

    # Also verify CLI add . on a fresh duplicate-heavy repo
    let dir2 = makeSandbox()
    defer: remove_dir_safe(dir2)
    check go(dir2, "init").exitCode == 0
    for d in 0 ..< 15:
      createDir(dir2 / ("d" & $d))
      for f in 0 ..< 20:
        writeFile(dir2 / ("d" & $d) / ("same_" & $f & ".txt"), payloads[f mod 3])
    check go(dir2, "add", ".").exitCode == 0
    let repo2 = dir2 / ".Forrest"
    check count_tmp_files(repo2 / "objects") == 0
    let idx2 = return_index_as_table(repo2)
    check idx2.len == 300
    for i in 0 ..< 3:
      let oid = hash_contents_for_OID(payloads[i])
      check get_object(oid, repo2) == payloads[i]

  test "uncompressed mode (storage.compress=false) writes raw bytes in parallel":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    check go(dir, "config", "--set", "storage.compress", "false").exitCode == 0
    let repoDir = dir / ".Forrest"

    for i in 0 ..< 60:
      writeFile(dir / ("raw_" & align($i, 3, '0') & ".txt"), "plain content " & $i & "\n")

    check go(dir, "add", ".").exitCode == 0
    let idx = return_index_as_table(repoDir)
    check idx.len == 60
    for i in 0 ..< 60:
      let key = "./raw_" & align($i, 3, '0') & ".txt"
      let body = "plain content " & $i & "\n"
      let oid = hash_contents_for_OID(body)
      check idx[key].oid == oid
      let sharded = repoDir / "objects" / oid[0 .. 1] / oid[2 .. ^1]
      check readFile(sharded) == body
      check not readFile(sharded).startsWith(frzMagic)

  test "parallel add and write_tree handle regular files and file/dir/dangling symlinks":
    if can_create_symlinks():
      let dir = makeSandbox()
      defer: remove_dir_safe(dir)
      check go(dir, "init").exitCode == 0
      let repoDir = dir / ".Forrest"

      createDir(dir / "realdir")
      for i in 0 ..< 30:
        writeFile(dir / "realdir" / ("item_" & $i & ".txt"), "data " & $i & "\n")
      create_symlink_entry("realdir/item_0.txt", dir / "link_file")
      create_symlink_entry("realdir", dir / "link_dir")
      create_symlink_entry("does/not/exist", dir / "link_dangling")

      check go(dir, "add", ".").exitCode == 0
      let idx = return_index_as_table(repoDir)
      check idx.len == 33
      check idx["./link_file"].mode == modeSymlink
      check idx["./link_file"].oid == hash_contents_for_OID("realdir/item_0.txt")
      check get_object(idx["./link_file"].oid, repoDir) == "realdir/item_0.txt"

      check idx["./link_dir"].mode == modeSymlink
      check idx["./link_dir"].oid == hash_contents_for_OID("realdir")
      check get_object(idx["./link_dir"].oid, repoDir) == "realdir"

      check idx["./link_dangling"].mode == modeSymlink
      check idx["./link_dangling"].oid == hash_contents_for_OID("does/not/exist")
      check get_object(idx["./link_dangling"].oid, repoDir) == "does/not/exist"

      # Verify write_tree produces identical OIDs via parallel pipeline
      let wt = go(dir, "write_tree")
      check wt.exitCode == 0
      let objMap = return_forrest_as_table(repoDir)
      check objMap.len == 33
      check objMap["./link_dir"][^1] == idx["./link_dir"].oid
      check objMap["./link_dangling"][^1] == idx["./link_dangling"].oid

  test "warm re-add and write_tree skip disk reads via statcache and self-heal missing blobs":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    var rels: seq[string] = @[]
    var entries: seq[WalkEntry] = @[]
    for i in 0 ..< 40:
      let rel = "warm_" & align($i, 2, '0') & ".txt"
      let p = dir / rel
      writeFile(p, "warm body " & $i & "\n")
      rels.add(rel)
      entries.add(WalkEntry(key: "./" & rel, native: p, mode: modeRegular))

    check go(dir, "add", ".").exitCode == 0
    backdate_and_refresh(dir, repoDir, rels)

    # Direct verification: every entry resolves from statcache with zero reads
    var cache = load_statcache(repoDir)
    var batch = init_object_write_batch(repoDir)
    let warmTasks = hash_worktree_batch(entries, cache, batch)
    check warmTasks.len == 40
    for t in warmTasks:
      check t.error.len == 0
      check t.fromCache

    # Self-heal when an object is deleted while statcache still matches
    let healOid = hash_contents_for_OID("warm body 0\n")
    let healBlob = repoDir / "objects" / healOid[0 .. 1] / healOid[2 .. ^1]
    check fileExists(healBlob)
    removeFile(healBlob)
    check not fileExists(healBlob)
    check go(dir, "add", ".").exitCode == 0
    check fileExists(healBlob)
    check get_object(healOid, repoDir) == "warm body 0\n"
    backdate_and_refresh(dir, repoDir, @["warm_00.txt"])

    # POSIX non-root end-to-end proof: chmod 000 proves warm add . and write_tree do not open files
    when defined(posix):
      if getEnv("USER") != "root":
        let locked = dir / "warm_01.txt"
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
          let reAdd = go(dir, "add", ".")
          check reAdd.exitCode == 0
          check "cannot read" notin reAdd.output
          let wt = go(dir, "write_tree")
          check wt.exitCode == 0
          check "cannot read" notin wt.output

  test "explicit multi-file add deduplicates paths and unreadable file does not abort siblings":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    var args: seq[string] = @["add"]
    for i in 0 ..< 25:
      let name = "multi_" & $i & ".txt"
      writeFile(dir / name, "multi " & $i & "\n")
      args.add(name)
    args.add("multi_0.txt") # duplicate explicit path
    check go(dir, args).exitCode == 0
    check return_index_as_table(repoDir).len == 25

    when defined(posix):
      if getEnv("USER") != "root":
        let dirErr = makeSandbox()
        defer: remove_dir_safe(dirErr)
        check go(dirErr, "init").exitCode == 0
        for i in 0 ..< 20:
          writeFile(dirErr / ("ok_" & $i & ".txt"), "ok " & $i & "\n")
        let bad = dirErr / "zzz_unreadable.txt"
        writeFile(bad, "secret\n")
        setFilePermissions(bad, {})
        defer:
          if fileExists(bad):
            setFilePermissions(bad, {fpUserRead, fpUserWrite})
        var readable = true
        try:
          discard readFile(bad)
        except CatchableError:
          readable = false
        if not readable:
          let res = go(dirErr, "add", ".")
          check res.exitCode != 0
          check "cannot read" in res.output
          let idxErr = return_index_as_table(dirErr / ".Forrest")
          check idxErr.len == 20
          check not idxErr.hasKey("./zzz_unreadable.txt")

  test "CLI binary built with --threads:on preserves strict web dependency isolation":
    let cli = cliBin()
    let help = run(cli, repoRoot(), "--help")
    check help.exitCode == 0
    check not hasSubcommand(help.output, "serve")
    check run(cli, repoRoot(), "serve").exitCode != 0
    check "FORREST_LISTEN_ADDR" notin readFile(cli)

  test "parallel lstat scanner and precheck parity across clean, dirty, mode-flip, racy, self-heal, and chmod 000":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    var rels: seq[string] = @[]
    for d in 0 ..< 4:
      createDir(dir / ("g" & $d))
      for f in 0 ..< 10:
        let rel = "g" & $d & "/f" & $f & ".txt"
        writeFile(dir / rel, "seed " & $d & "-" & $f & "\n")
        rels.add(rel)
    let symOk = can_create_symlinks()
    if symOk:
      create_symlink_entry("g0/f0.txt", dir / "link_entry")
      rels.add("link_entry")

    check go(dir, "add", ".").exitCode == 0
    let c1 = go(dir, "commit", "-m", "base").output.strip()
    backdate_and_refresh(dir, repoDir, rels)

    let ht = load_or_build_headtree(repoDir, load_commit_obj(c1, repoDir).treeOid)
    check ht.entries.len == rels.len

    # Prepare mixed mutations: modify 2, delete 1, untracked 1, missing blob 1, mode-flip 1, racy 1
    writeFile(dir / "g0" / "f1.txt", "modified body 1\n")
    writeFile(dir / "g1" / "f2.txt", "modified body 2\n")
    removeFile(dir / "g2" / "f3.txt")
    writeFile(dir / "untracked.txt", "hello untracked\n")
    if symOk:
      remove_worktree_entry(dir / "link_entry")
      writeFile(dir / "link_entry", "g0/f0.txt") # same length (9), mode 120000 -> 100644

    # Delete blob for g0/f4.txt to verify parallel missing-blob self-heal
    let healOid = hash_contents_for_OID("seed 0-4\n")
    let healBlob = repoDir / "objects" / healOid[0 .. 1] / healOid[2 .. ^1]
    removeFile(healBlob)
    check not fileExists(healBlob)

    # Force same-tick racy same-length edit on g3/f5.txt
    let racyPath = dir / "g3" / "f5.txt"
    let scBefore = load_statcache_sorted(repoDir)
    writeFile(racyPath, "XXXX 3-5\n")
    let racySt = lstat_entry(racyPath)
    var racyCache = scBefore
    racyCache.writtenSec = racySt.mtimeSec
    racyCache.writtenNsec = racySt.mtimeNsec
    let racyIdx = find_statcache_entry(racyCache, "./g3/f5.txt")
    check racyIdx >= 0
    racyCache.entries[racyIdx].entry = make_statcache_entry(
      hash_contents_for_OID("seed 3-5\n"), modeRegular, racySt)
    write_file_atomic(statcache_path(repoDir), encode_sorted_statcache_bin(racyCache))
    setLastModificationTime(statcache_path(repoDir), initTime(racySt.mtimeSec, racySt.mtimeNsec))

    # Direct multi-worker parallel_scan_tracked (4 threads) verification
    let scLoaded = load_statcache_sorted(repoDir)
    var trackSlots = newSeq[TrackedScanSlot](ht.entries.len)
    for i, e in ht.entries:
      let sci = find_statcache_entry(scLoaded, e.path)
      trackSlots[i] = TrackedScanSlot(
        pathPtr: ht.entries[i].path.cstring, pathLen: int32(ht.entries[i].path.len),
        dirIdx: -1'i32, hasTargetRaw: true, targetModeByte: e.modeByte, targetOidRaw: e.oidRaw,
        hasStat: sci >= 0, scEntry: (if sci >= 0: scLoaded.entries[sci].entry else: StatCacheEntry()),
        outcome: scanNeedHash)
    parallel_scan_tracked(trackSlots, dir, useJoinRoot = true,
      scLoaded.writtenSec, scLoaded.writtenNsec, maxWorkers = 4)
    check trackSlots[find_headtree_entry(ht, "./g0/f0.txt")].outcome == scanClean
    check trackSlots[find_headtree_entry(ht, "./g0/f1.txt")].outcome == scanNeedHash
    check trackSlots[find_headtree_entry(ht, "./g2/f3.txt")].outcome == scanMissing
    check trackSlots[find_headtree_entry(ht, "./g3/f5.txt")].outcome == scanNeedHash
    if symOk:
      check trackSlots[find_headtree_entry(ht, "./link_entry")].outcome == scanNeedHash

    # Direct multi-worker parallel_precheck_add (4 threads) verification
    var walkItems: seq[WalkEntry] = @[]
    for e in ht.entries:
      if e.path == "./g2/f3.txt": continue
      walkItems.add(WalkEntry(key: e.path, native: worktree_file(dir, e.path), mode: ""))
    var addSlots = newSeq[AddScanSlot](walkItems.len)
    for i, item in walkItems:
      let hi = find_headtree_entry(ht, item.key)
      let sci = find_statcache_entry(scLoaded, item.key)
      addSlots[i] = AddScanSlot(
        nativePtr: walkItems[i].native.cstring, nativeLen: int32(walkItems[i].native.len),
        hasStat: sci >= 0, scEntry: (if sci >= 0: scLoaded.entries[sci].entry else: StatCacheEntry()),
        hasHeadEntry: hi >= 0, headModeByte: ht.entries[hi].modeByte, headOidRaw: ht.entries[hi].oidRaw,
        inIndexOrConflict: (item.key == "./g0/f2.txt"))
    parallel_precheck_add(addSlots, repoDir / "objects",
      scLoaded.writtenSec, scLoaded.writtenNsec, maxWorkers = 4)
    for i, item in walkItems:
      if item.key == "./g0/f0.txt": check addSlots[i].outcome == addCleanSkip
      elif item.key == "./g0/f2.txt": check addSlots[i].outcome == addStatHit
      elif item.key == "./g0/f4.txt": check addSlots[i].outcome == addCold # missing blob
      elif item.key == "./g0/f1.txt": check addSlots[i].outcome == addCold
      elif item.key == "./g3/f5.txt": check addSlots[i].outcome == addCold # racy mtime

    # End-to-end CLI parity: status, diff, and add . (delta-only index + blob self-heal)
    let stRes = go(dir, "status")
    check stRes.exitCode == 0
    check "modified: ./g0/f1.txt" in stRes.output
    check "modified: ./g1/f2.txt" in stRes.output
    check "modified: ./g3/f5.txt" in stRes.output
    check "deleted: ./g2/f3.txt" in stRes.output
    check "./untracked.txt" in stRes.output
    if symOk: check "modified: ./link_entry" in stRes.output

    let dfRes = go(dir, "diff")
    check dfRes.exitCode == 0
    check "+modified body 1" in dfRes.output
    check "+XXXX 3-5" in dfRes.output
    if symOk:
      check "old mode 120000" in dfRes.output
      check "new mode 100644" in dfRes.output

    check go(dir, "add", ".").exitCode == 0
    check fileExists(healBlob)
    check get_object(healOid, repoDir) == "seed 0-4\n"
    let idx = return_index_as_table(repoDir)
    let expectedDirty = (if symOk: 6 else: 5) # 2 mods + 1 racy + 1 del + 1 untracked (+ 1 mode flip)
    check idx.len == expectedDirty
    check not idx.hasKey("./g0/f0.txt")
    check not idx.hasKey("./g0/f4.txt")

    # POSIX chmod 000 on clean stat-cached vs dirty tracked file
    when defined(posix):
      if getEnv("USER") != "root":
        let cleanLocked = dir / "g0" / "f0.txt"
        let dirtyLocked = dir / "g0" / "f5.txt"
        writeFile(dirtyLocked, "dirty before chmod\n")
        setFilePermissions(cleanLocked, {})
        setFilePermissions(dirtyLocked, {})
        defer:
          if fileExists(cleanLocked): setFilePermissions(cleanLocked, {fpUserRead, fpUserWrite})
          if fileExists(dirtyLocked): setFilePermissions(dirtyLocked, {fpUserRead, fpUserWrite})
        var readable = true
        try: discard readFile(dirtyLocked)
        except CatchableError: readable = false
        if not readable:
          let stBad = go(dir, "status")
          check stBad.exitCode != 0
          check "cannot read ./g0/f5.txt" in stBad.output
          check "cannot read ./g0/f0.txt" notin stBad.output
          let addBad = go(dir, "add", ".")
          check addBad.exitCode != 0
          check "cannot read" in addBad.output
          check "g0/f0.txt" notin addBad.output

