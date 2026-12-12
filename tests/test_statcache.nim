import std/[os, strutils, tables, times, unittest]

import jsony

import helpers
import ../TYPEDEFS/indexObj
import ../cli/[data, worktree_scan]
import ../lib/[clearing, filehasher, headcache, indexcodec, repopath, serializeinteractions, statcache]

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc backdate_and_refresh(dir, repoDir: string, relPaths: seq[string]) =
  ## Backdates files by 10 seconds so they are strictly older than `statcache.bin`,
  ## then refreshes `statcache.bin` so subsequent operations get non-racy hits.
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

suite "binary index, stat cache, and pruned worktree walk":
  setup:
    useIsolatedGlobalConfig()
    if not fileExists(cliBin()):
      buildBinaries()

  test "FRIX binary index round-trip and transparent legacy index.json migration":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    # Fresh init creates index.bin, not index.json
    check fileExists(repoDir / "serialized" / "index.bin")
    check not fileExists(repoDir / "serialized" / "index.json")

    # Simulate a legacy repository with only serialized/index.json
    removeFile(repoDir / "serialized" / "index.bin")
    writeFile(dir / "legacy.txt", "hello legacy\n")
    let legacyOid = hash_contents_for_OID("hello legacy\n")
    var legacyIdx = initTable[string, IndexEntry]()
    legacyIdx["./legacy.txt"] = IndexEntry(action: actionAdd, oid: legacyOid, mode: modeRegular)
    legacyIdx["./removed.txt"] = IndexEntry(action: actionDelete, oid: "", mode: "")
    writeFile(repoDir / "serialized" / "index.json", legacyIdx.toJson() & "\n")

    # Transparent read fallback
    let loaded = return_index_as_table(repoDir)
    check loaded.len == 2
    check loaded["./legacy.txt"].action == actionAdd
    check loaded["./legacy.txt"].oid == legacyOid
    check loaded["./legacy.txt"].mode == modeRegular
    check loaded["./removed.txt"].action == actionDelete

    # CLI status reads legacy index.json cleanly
    let stLegacy = go(dir, "status")
    check stLegacy.exitCode == 0
    check "new: ./legacy.txt" in stLegacy.output
    check "deleted: ./removed.txt" in stLegacy.output

    # Writing migrates to index.bin and removes stale index.json
    writeFile(dir / "new.txt", "fresh\n")
    check go(dir, "add", "new.txt").exitCode == 0
    check fileExists(repoDir / "serialized" / "index.bin")
    check not fileExists(repoDir / "serialized" / "index.json")

    let migrated = return_index_as_table(repoDir)
    check migrated.hasKey("./legacy.txt")
    check migrated.hasKey("./new.txt")
    check migrated.hasKey("./removed.txt")

    # Direct encode/decode preserves symlink mode and delete entries
    var mixed = initTable[string, IndexEntry]()
    mixed["./a.txt"] = IndexEntry(action: actionAdd, oid: legacyOid, mode: modeRegular)
    mixed["./link"] = IndexEntry(action: actionAdd, oid: hash_contents_for_OID("a.txt"), mode: modeSymlink)
    mixed["./gone"] = IndexEntry(action: actionDelete, oid: "", mode: "")
    let decoded = decode_index_bin(encode_index_bin(mixed))
    check decoded.len == 3
    check decoded["./a.txt"] == mixed["./a.txt"]
    check decoded["./link"] == mixed["./link"]
    check decoded["./gone"].action == actionDelete
    check decoded["./gone"].oid == ""

  test "zero file-content reads on clean status, unscoped diff, checkout, stash, and rm":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    writeFile(dir / "alpha.txt", "alpha contents\n")
    writeFile(dir / "beta.txt", "beta contents\n")
    check go(dir, "add", ".").exitCode == 0
    check go(dir, "commit", "-m", "initial").exitCode == 0
    check fileExists(repoDir / "serialized" / "statcache.bin")

    backdate_and_refresh(dir, repoDir, @["alpha.txt", "beta.txt"])

    # Cross-platform verification: resolve_worktree_oid hits cache with hashed == false
    var cache = load_statcache(repoDir)
    let rAlpha = resolve_worktree_oid(cache, "./alpha.txt", dir / "alpha.txt")
    check rAlpha.error.len == 0
    check not rAlpha.hashed
    check rAlpha.oid == hash_contents_for_OID("alpha contents\n")
    check rAlpha.mode == modeRegular

    # POSIX non-root end-to-end proof: chmod 000 makes reading fail if anything opens the file
    when defined(posix):
      if getEnv("USER") != "root":
        let alphaPath = dir / "alpha.txt"
        setFilePermissions(alphaPath, {})
        defer:
          if fileExists(alphaPath):
            setFilePermissions(alphaPath, {fpUserRead, fpUserWrite})
        var readable = true
        try:
          discard readFile(alphaPath)
        except CatchableError:
          readable = false
        if not readable:
          let st = go(dir, "status")
          check st.exitCode == 0
          check "modified: ./alpha.txt" notin st.output
          check "cannot read" notin st.output

          let df = go(dir, "diff")
          check df.exitCode == 0
          check df.output.strip().len == 0

          let dfHead = go(dir, "diff", "--from=HEAD")
          check dfHead.exitCode == 0
          check dfHead.output.strip().len == 0

          let co = go(dir, "checkout", "--create", "--tag=fast-branch")
          check co.exitCode == 0

          let sp = go(dir, "stash", "push")
          check sp.exitCode == 0
          check "No local changes to save" in sp.output

          let rmc = go(dir, "rm", "--cached", "alpha.txt")
          check rmc.exitCode == 0

  test "touch-only mtime refresh updates statcache cleanly":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    writeFile(dir / "doc.txt", "unchanged body\n")
    check go(dir, "add", "doc.txt").exitCode == 0
    check go(dir, "commit", "-m", "add doc").exitCode == 0

    let t1 = getTime() - initDuration(seconds = 30)
    let t2 = getTime() - initDuration(seconds = 5)
    setLastModificationTime(dir / "doc.txt", t1)
    var c1 = load_statcache(repoDir)
    record_stat(c1, "./doc.txt", dir / "doc.txt", hash_contents_for_OID("unchanged body\n"), modeRegular)
    save_statcache(repoDir, c1)

    # Touch mtime without changing content
    setLastModificationTime(dir / "doc.txt", t2)
    let st = go(dir, "status")
    check st.exitCode == 0
    check "modified: ./doc.txt" notin st.output

    # statcache.bin now has the refreshed mtime, so next lookup does not re-hash
    var c2 = load_statcache(repoDir)
    let res = resolve_worktree_oid(c2, "./doc.txt", dir / "doc.txt")
    check res.error.len == 0
    check not res.hashed
    check res.oid == hash_contents_for_OID("unchanged body\n")

  test "same-tick racy edit with identical byte length is detected as modified":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    let p = dir / "racy.txt"
    writeFile(p, "aaaa\n")
    check go(dir, "add", "racy.txt").exitCode == 0
    check go(dir, "commit", "-m", "initial").exitCode == 0

    # Force a same-tick racy scenario: cache writtenTs == file mtime, same byte length
    let cacheBefore = load_statcache(repoDir)
    let cacheTs = initTime(cacheBefore.writtenSec, cacheBefore.writtenNsec)
    writeFile(p, "bbbb\n")
    setLastModificationTime(p, cacheTs)

    # Make sure cache entry still thinks it was "aaaa\n" with that exact timestamp/size/ino
    var forced = cacheBefore
    let stNow = lstat_entry(p)
    forced.writtenSec = stNow.mtimeSec
    forced.writtenNsec = stNow.mtimeNsec
    forced.entries["./racy.txt"] = make_statcache_entry(
      hash_contents_for_OID("aaaa\n"), modeRegular, stNow)
    write_file_atomic(statcache_path(repoDir), encode_statcache_bin(forced))
    setLastModificationTime(statcache_path(repoDir), initTime(stNow.mtimeSec, stNow.mtimeNsec))

    let stRes = go(dir, "status")
    check stRes.exitCode == 0
    check "modified: ./racy.txt" in stRes.output

    let dfRes = go(dir, "diff")
    check dfRes.exitCode == 0
    check "-aaaa" in dfRes.output
    check "+bbbb" in dfRes.output

  test "mode and symlink flips are detected despite identical byte lengths":
    var symlinksOk = false
    when defined(posix):
      symlinksOk = true
    else:
      let probe = makeSandbox()
      defer: remove_dir_safe(probe)
      try:
        create_symlink_entry("target", probe / "lnk")
        symlinksOk = symlinkExists(probe / "lnk") and read_symlink_target(probe / "lnk") == "target"
      except CatchableError:
        symlinksOk = false
    if symlinksOk:
      let dir = makeSandbox()
      defer: remove_dir_safe(dir)
      check go(dir, "init").exitCode == 0
      let repoDir = dir / ".Forrest"

      writeFile(dir / "target", "real\n")
      writeFile(dir / "entry", "target")
      check go(dir, "add", ".").exitCode == 0
      check go(dir, "commit", "-m", "regular").exitCode == 0
      backdate_and_refresh(dir, repoDir, @["target", "entry"])

      # Replace regular file "entry" (contents "target", len 6) with symlink -> "target" (len 6)
      removeFile(dir / "entry")
      create_symlink_entry("target", dir / "entry")

      let st1 = go(dir, "status")
      check st1.exitCode == 0
      check "modified: ./entry" in st1.output
      let df1 = go(dir, "diff")
      check df1.exitCode == 0
      check "old mode 100644" in df1.output
      check "new mode 120000" in df1.output

      check go(dir, "add", "entry").exitCode == 0
      check go(dir, "commit", "-m", "now symlink").exitCode == 0

      # Retarget symlink to same-length target
      remove_worktree_entry(dir / "entry")
      create_symlink_entry("other!", dir / "entry")
      let st2 = go(dir, "status")
      check st2.exitCode == 0
      check "modified: ./entry" in st2.output
      let df2 = go(dir, "diff")
      check df2.exitCode == 0
      check "-target" in df2.output
      check "+other!" in df2.output

  test ".clearing directory pruning skips ignored untracked subtrees safely":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    createDir(dir / "ignored_dir" / "deep")
    writeFile(dir / "ignored_dir" / "deep" / "junk.txt", "junk\n")
    createDir(dir / "has_tracked")
    writeFile(dir / "has_tracked" / "keep.txt", "keep\n")
    writeFile(dir / "root.txt", "root\n")

    # Track has_tracked/keep.txt before ignoring has_tracked/ in .clearing
    check go(dir, "add", "root.txt", "has_tracked/keep.txt").exitCode == 0
    writeFile(dir / ".clearing", "ignored_dir/\nhas_tracked/\n")
    writeFile(dir / "has_tracked" / "skip.txt", "skip\n")
    check go(dir, "add", ".clearing").exitCode == 0
    check go(dir, "commit", "-m", "init").exitCode == 0

    let matcher = load_clearing(repoDir)
    check should_prune_dir(matcher, "./ignored_dir")
    check not should_prune_dir(matcher, "./has_tracked")

    # Verify walk_worktree_entries does not descend into ignored_dir
    let walked = walk_worktree_entries(dir, ".",
      proc(d: string): bool = should_prune_dir(matcher, d))
    for item in walked.entries:
      check not item.key.startsWith("./ignored_dir/")
    var sawKeep = false
    for item in walked.entries:
      if item.key == "./has_tracked/keep.txt":
        sawKeep = true
    check sawKeep

    # On POSIX non-root: chmod 000 on ignored_dir proves status never even opens/walks it
    when defined(posix):
      if getEnv("USER") != "root":
        let igDir = dir / "ignored_dir"
        setFilePermissions(igDir, {})
        defer:
          if dirExists(igDir):
            setFilePermissions(igDir, {fpUserRead, fpUserWrite, fpUserExec})
        let st = go(dir, "status")
        check st.exitCode == 0
        check "cannot read directory" notin st.output
        check "./has_tracked/skip.txt" notin st.output

    # With a negation rule in .clearing, directory pruning is disabled so un-ignored files appear
    writeFile(dir / ".clearing", "ignored_dir/*\n!ignored_dir/deep/junk.txt\n")
    let negMatcher = load_clearing(repoDir)
    check negMatcher.hasNegation
    check not should_prune_dir(negMatcher, "./ignored_dir")

  test "statcache stays synchronized across mv, restore, reset --hard, checkout, and stash":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    writeFile(dir / "a.txt", "v1\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check go(dir, "commit", "-m", "c1").exitCode == 0

    # mv updates statcache for new key and removes old key
    check go(dir, "mv", "a.txt", "b.txt").exitCode == 0
    let cAfterMv = load_statcache(repoDir)
    check not cAfterMv.entries.hasKey("./a.txt")
    check cAfterMv.entries.hasKey("./b.txt")
    check go(dir, "commit", "-m", "c2").exitCode == 0

    # Modify + stash push restores HEAD entry and updates statcache
    writeFile(dir / "b.txt", "dirty\n")
    check go(dir, "stash", "push").exitCode == 0
    check readFile(dir / "b.txt") == "v1\n"
    check go(dir, "status").exitCode == 0
    check "modified:" notin go(dir, "status").output

    # stash pop updates statcache to stashed content
    check go(dir, "stash", "pop").exitCode == 0
    check readFile(dir / "b.txt") == "dirty\n"
    check "modified: ./b.txt" in go(dir, "status").output

    # restore brings back v1 and syncs statcache
    check go(dir, "restore", "b.txt").exitCode == 0
    check readFile(dir / "b.txt") == "v1\n"
    check "modified:" notin go(dir, "status").output

    # reset --hard HEAD~1 brings back a.txt and prunes b.txt from statcache
    check go(dir, "reset", "--hard", "HEAD~1").exitCode == 0
    let cAfterReset = load_statcache(repoDir)
    check cAfterReset.entries.hasKey("./a.txt")
    check not cAfterReset.entries.hasKey("./b.txt")
    check "modified:" notin go(dir, "status").output

  test "SortedStatCache unsorted recovery, delta merge, and symlink-ancestor memoization":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    let oA = hash_contents_for_OID("a\n")
    let oZ1 = hash_contents_for_OID("z1\n")
    let oZ2 = hash_contents_for_OID("z2\n")
    let oM = hash_contents_for_OID("m\n")
    let stA = EntryStat(ok: true, size: 2, mtimeSec: 100, mtimeNsec: 1, ino: 1, dev: 1)
    let stZ1 = EntryStat(ok: true, size: 3, mtimeSec: 101, mtimeNsec: 2, ino: 2, dev: 1)
    let stZ2 = EntryStat(ok: true, size: 4, mtimeSec: 102, mtimeNsec: 3, ino: 2, dev: 1)
    let stM = EntryStat(ok: true, size: 5, mtimeSec: 103, mtimeNsec: 4, ino: 3, dev: 1)
    # Encode unsorted + duplicate-key FRSC stream directly
    var raw = SortedStatCache(writtenSec: 200, writtenNsec: 0, entries: @[
      SortedStatEntry(path: "./z.txt", entry: make_statcache_entry(oZ1, modeRegular, stZ1)),
      SortedStatEntry(path: "./a.txt", entry: make_statcache_entry(oA, modeRegular, stA)),
      SortedStatEntry(path: "./z.txt", entry: make_statcache_entry(oZ2, modeRegular, stZ2))])
    let decoded = decode_statcache_sorted(encode_sorted_statcache_bin(raw))
    check decoded.entries.len == 2
    check decoded.entries[0].path == "./a.txt"
    check decoded.entries[1].path == "./z.txt"
    check decoded.entries[1].entry.size == 4
    check find_statcache_entry(decoded, "./a.txt") == 0
    check find_statcache_entry(decoded, "./z.txt") == 1
    check find_statcache_entry(decoded, "./missing.txt") == -1
    let merged = apply_statcache_deltas(decoded, @[
      StatCacheDelta(path: "./a.txt", present: false),
      StatCacheDelta(path: "./m.txt", present: true, entry: make_statcache_entry(oM, modeRegular, stM))])
    check merged.entries.len == 2
    check merged.entries[0].path == "./m.txt"
    check merged.entries[1].path == "./z.txt"

    createDir(dir / "realdir" / "nested")
    writeFile(dir / "realdir" / "nested" / "a.txt", "a\n")
    writeFile(dir / "realdir" / "nested" / "b.txt", "b\n")
    var symlinksOk = false
    when defined(posix):
      symlinksOk = true
    else:
      try:
        create_symlink_entry("realdir", dir / "probe_lnk")
        symlinksOk = symlinkExists(dir / "probe_lnk")
        remove_worktree_entry(dir / "probe_lnk")
      except CatchableError:
        symlinksOk = false
    if symlinksOk:
      create_symlink_entry("realdir", dir / "linkdir")
      var memo = init_symlink_ancestor_memo(dir)
      check not memo.is_blocked("./top.txt")
      check not memo.is_blocked("./realdir/nested/a.txt")
      check not memo.is_blocked("./realdir/nested/b.txt")
      check memo.is_blocked("./linkdir/nested/a.txt")
      check memo.is_blocked("./linkdir/nested/b.txt")
      var anc = init_dir_ancestry()
      let d1 = anc.intern_parent("./realdir/nested/a.txt")
      let d2 = anc.intern_parent("./realdir/nested/b.txt")
      let d3 = anc.intern_parent("./linkdir/nested/a.txt")
      check d1 == d2
      let blocked = resolve_blocked_dirs(anc, dir)
      check not blocked[d1]
      check blocked[d3]

  test "streaming unscoped diff and diff --from handle overlay, symlink-ancestor, and headtree":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repoDir = dir / ".Forrest"

    createDir(dir / "sub" / "deep")
    writeFile(dir / "keep.txt", "v1\n")
    writeFile(dir / "delme.txt", "gone soon\n")
    writeFile(dir / "sub" / "deep" / "x.txt", "deep v1\n")
    check go(dir, "add", ".").exitCode == 0
    let c1 = go(dir, "commit", "-m", "c1").output.strip()

    writeFile(dir / "keep.txt", "v2\n")
    check go(dir, "add", "keep.txt").exitCode == 0
    let c2 = go(dir, "commit", "-m", "c2").output.strip()
    let c2Tree = load_commit_obj(c2, repoDir).treeOid
    check headtree_header_matches(repoDir, c2Tree)

    # Stage delete of delme.txt, stage new extra.txt, stage edit of keep.txt then edit again
    removeFile(dir / "delme.txt")
    check go(dir, "add", "delme.txt").exitCode == 0
    writeFile(dir / "extra.txt", "brand new\n")
    check go(dir, "add", "extra.txt").exitCode == 0
    writeFile(dir / "keep.txt", "v3 staged\n")
    check go(dir, "add", "keep.txt").exitCode == 0
    writeFile(dir / "keep.txt", "v4 worktree\n")

    # Unscoped diff overlays index (omits staged delme.txt, diffs keep.txt vs v3 staged)
    let dfWork = go(dir, "diff")
    check dfWork.exitCode == 0
    check "delme.txt" notin dfWork.output
    check "-v3 staged" in dfWork.output
    check "+v4 worktree" in dfWork.output

    # Unscoped diff --from=HEAD uses HEAD (includes deleted delme.txt, extra.txt, keep.txt vs v2)
    let dfHead = go(dir, "diff", "--from=HEAD")
    check dfHead.exitCode == 0
    check "delme.txt" in dfHead.output
    check "extra.txt" in dfHead.output
    check "-v2" in dfHead.output
    check "+v4 worktree" in dfHead.output

    # diff --from=c1 must NOT clobber headtree.bin (still keyed by HEAD c2Tree)
    let dfC1 = go(dir, "diff", "--from=" & c1)
    check dfC1.exitCode == 0
    check "-v1" in dfC1.output
    check headtree_header_matches(repoDir, c2Tree)

    # Symlink-ancestor replacement blocks worktree side in both diff and diff --from=HEAD
    when defined(posix):
      createDir(dir / "other" / "deep")
      writeFile(dir / "other" / "deep" / "x.txt", "deep v1\n")
      remove_dir_safe(dir / "sub")
      create_symlink_entry("other", dir / "sub")
      let dfBlocked = go(dir, "diff")
      check dfBlocked.exitCode == 0
      check "deleted file" in dfBlocked.output
      check "+++ /dev/null" in dfBlocked.output
      check "-deep v1" in dfBlocked.output
      let dfBlockedHead = go(dir, "diff", "--from=HEAD")
      check dfBlockedHead.exitCode == 0
      check "-deep v1" in dfBlockedHead.output

