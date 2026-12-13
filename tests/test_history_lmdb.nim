import std/[monotimes, os, sets, strutils, times, unittest]

import scale_helpers
import ../cli/commit_write
import ../lib/[binio, filehasher, historystore, lmdbscan, lmdbstore, lmdbtxn, repopath, serializeinteractions]
import ../TYPEDEFS/indexObj

suite "Phase 27 append-only LMDB histories":
  setup:
    ensureBinariesBuilt()

  proc fakeOid(i: int): string =
    align($i, 64, '0')

  test "long paths, digest mismatch, modes, deletes, and repeated OIDs":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    let repo = dir / ".Forrest"
    createDir(repo)
    check prepare_v2_repo(repo).len == 0
    check not dirExists(repo / "histories")

    let longPath = "./" & repeat('p', 600)
    check longPath.len > 511
    let longOid = hash_contents_for_OID("long-path\n")
    write_history_shard(repo, longPath, @[longOid], @[modeSymlink])
    check get_path_history(repo, longPath) == @[longOid]
    check history_tip_mode(repo, longPath) == modeSymlink

    let pathA = "./alpha.txt"
    var raw: array[32, uint8]
    check hex_to_raw32(history_shard_oid(pathA), raw)
    var key = newString(32)
    copyMem(addr key[0], addr raw[0], 32)
    var mismatch = ""
    put_str_u32(mismatch, "./beta.txt")
    put_u32(mismatch, 3'u32)
    check lmdb_write(repo, [LmdbOp(db: dbHistories, key: key, val: mismatch)]).len == 0
    check not history_stored(repo, pathA)
    check get_path_history(repo, pathA).len == 0

    let a = hash_contents_for_OID("a\n")
    let b = hash_contents_for_OID("b\n")
    let c = hash_contents_for_OID("c\n")
    var batch = init_history_write_batch(repo)
    queue_history_append(batch, "./dup.txt", b, modeSymlink, a, modeRegular)
    queue_history_append(batch, "./dup.txt", c, modeRegular, b, modeSymlink)
    queue_history_append(batch, "./dup.txt", c, modeRegular, c, modeRegular)
    flush_history_batch(batch)
    check get_path_history(repo, "./dup.txt") == @[a, b, c]
    check history_tip_mode(repo, "./dup.txt") == modeRegular
    var same = init_history_write_batch(repo)
    queue_history_append(same, "./mode.txt", b, modeSymlink, a, modeRegular)
    flush_history_batch(same)
    check history_tip_mode(repo, "./mode.txt") == modeSymlink
    var flip = init_history_write_batch(repo)
    queue_history_append(flip, "./mode.txt", b, modeRegular, b, modeSymlink)
    flush_history_batch(flip)
    check get_path_history(repo, "./mode.txt") == @[a, b]
    check history_tip_mode(repo, "./mode.txt") == modeSymlink

    var dedup = init_history_write_batch(repo)
    queue_history_append(dedup, "./dup.txt", a, modeRegular, c, modeRegular, dedupExisting = true)
    flush_history_batch(dedup)
    check get_path_history(repo, "./dup.txt") == @[a, b, c]
    var again = init_history_write_batch(repo)
    queue_history_append(again, "./dup.txt", a, modeRegular, c, modeRegular)
    flush_history_batch(again)
    check get_path_history(repo, "./dup.txt") == @[a, b, c, a]

    var deleted = init_history_write_batch(repo)
    queue_history_preserve_deleted(deleted, "./gone.txt", a, modeRegular)
    flush_history_batch(deleted)
    check get_path_history(repo, "./gone.txt") == @[a]
    var deletedAgain = init_history_write_batch(repo)
    queue_history_preserve_deleted(deletedAgain, "./gone.txt", b, modeRegular)
    flush_history_batch(deletedAgain)
    check get_path_history(repo, "./gone.txt") == @[a]
    var revived = init_history_write_batch(repo)
    queue_history_append(revived, "./gone.txt", b, modeRegular, a, modeRegular)
    flush_history_batch(revived)
    check get_path_history(repo, "./gone.txt") == @[a, b]

  test "revision keys sort numerically and append cost stays two records":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    let repo = dir / ".Forrest"
    createDir(repo)
    check prepare_v2_repo(repo).len == 0
    var ordered = newSeq[string](257)
    for i in 0 ..< ordered.len:
      ordered[i] = fakeOid(i)
    write_history_shard(repo, "./order.txt", ordered)
    let pairs = lmdb_pairs(repo, dbHistories)
    check pairs.err.len == 0
    var revKeys: seq[string] = @[]
    for row in pairs.rows:
      if row.key.len == 36:
        revKeys.add(row.key)
    check revKeys.len == 257
    check revKeys[1][^1] == chr(1)
    check revKeys[256][^1] == chr(0)
    check revKeys[256][^2] == chr(1)

    let beforeShort = lmdb_stats(repo).records
    let t0 = getMonoTime()
    var one = init_history_write_batch(repo)
    queue_history_append(one, "./order.txt", fakeOid(257), modeRegular, fakeOid(256), modeRegular)
    flush_history_batch(one)
    let shortNs = (getMonoTime() - t0).inNanoseconds
    check lmdb_stats(repo).records - beforeShort == 2

    var big = newSeq[string](4200)
    for i in 0 ..< big.len:
      big[i] = fakeOid(10_000 + i)
    let batchesBefore = lmdb_stats(repo).batches
    write_history_shard(repo, "./chunk.txt", big)
    check lmdb_stats(repo).batches - batchesBefore == 2
    check get_path_history(repo, "./chunk.txt").len == 4200
    let beforeLong = lmdb_stats(repo).records
    let t1 = getMonoTime()
    var extra = init_history_write_batch(repo)
    queue_history_append(extra, "./chunk.txt", fakeOid(20_000), modeRegular, fakeOid(10_000 + 4199), modeRegular)
    flush_history_batch(extra)
    let longNs = (getMonoTime() - t1).inNanoseconds
    check lmdb_stats(repo).records - beforeLong == 2
    check get_path_history(repo, "./chunk.txt").len == 4201
    check shortNs > 0 and longNs > 0

  test "failed batch and prefix resume do not duplicate revisions":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    let repo = dir / ".Forrest"
    createDir(repo)
    check prepare_v2_repo(repo).len == 0
    var prefix = newSeq[string](4095)
    for i in 0 ..< prefix.len:
      prefix[i] = fakeOid(i)
    write_history_shard(repo, "./wide.txt", prefix)
    check get_path_history(repo, "./wide.txt").len == 4095

    var extended = prefix
    for i in 4095 ..< 4200:
      extended.add(fakeOid(i))
    lmdb_fail_next_write(repo, 1)
    expect IOError:
      write_history_shard(repo, "./wide.txt", extended)
    check get_path_history(repo, "./wide.txt").len == 4095
    write_history_shard(repo, "./wide.txt", extended)
    let got = get_path_history(repo, "./wide.txt")
    check got.len == 4200
    var seen = initHashSet[string]()
    for oid in got:
      check oid notin seen
      seen.incl(oid)

    let a = fakeOid(1)
    let b = fakeOid(2)
    var batch = init_history_write_batch(repo)
    queue_history_append(batch, "./retry.txt", b, modeRegular, a, modeRegular)
    lmdb_fail_next_write(repo, 1)
    expect IOError:
      flush_history_batch(batch)
    check not history_stored(repo, "./retry.txt")
    flush_history_batch(batch)
    check get_path_history(repo, "./retry.txt") == @[a, b]

  test "a failed commit leaves HEAD in place and a retry appends once":
    let dir = makeSandbox()
    defer: remove_dir_safe(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    writeFile(dir / "note.txt", "v1\n")
    check go(dir, "add", "note.txt").exitCode == 0
    check go(dir, "commit", "-m", "v1").exitCode == 0
    check history_path_count(repo) == 0
    writeFile(dir / "note.txt", "v2\n")
    check go(dir, "add", "note.txt").exitCode == 0
    check repo_support_error(repo).len == 0
    let head = current_commit_oid(repo)
    lmdb_fail_next_write(repo, 1)
    let failed = commit_staged("should not publish", @[head], repoDir = repo)
    check "injected write failure" in failed
    check current_commit_oid(repo) == head
    let published = commit_staged("v2", @[head], repoDir = repo)
    check published.len == 64
    check current_commit_oid(repo) == published
    check get_path_history(repo, "./note.txt") == @[
      hash_contents_for_OID("v1\n"), hash_contents_for_OID("v2\n")]
