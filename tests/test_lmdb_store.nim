import std/[atomics, monotimes, os, osproc, strutils, times, unittest]

import helpers
import ../cli/data
import ../lib/[binio, lmdbscan, lmdbstore, lmdbtxn]

proc child_main() =
    let dir = paramStr(2)
    let err = prepare_v2_repo(dir)
    if err.len > 0:
        echo err
        quit(1)
    var ops = newSeq[LmdbOp](8)
    for i in 0 ..< ops.len:
        ops[i] = LmdbOp(db: dbObjects, key: "peer-" & $i, val: repeat('x', 8192))
    let wrote = lmdb_write(dir, ops)
    if wrote.len > 0:
        echo wrote
        quit(1)
    for i in 0 ..< ops.len:
        echo "child-key peer-" & $i
    quit(0)

var gPhase: Atomic[int]
var gSawOk: Atomic[int]
var gMissedFlag: Atomic[int]

proc snapshot_writer(path: string) {.thread.} =
    while gPhase.load == 0:
        sleep(1)
    discard lmdb_write(path, [LmdbOp(db: dbObjects, key: "b", val: "B")])
    gPhase.store(2)

proc pause_writer(path: string) {.thread.} =
    discard lmdb_write(path, [LmdbOp(db: dbObjects, key: "w1", val: "1")])

if paramCount() >= 2 and paramStr(1) == "--lmdb-child":
    child_main()

const TinyMap = 8192'u64

proc repoPath(): string =
    makeSandbox() / ".Forrest"

proc touch_v1(dir: string) =
    createDir(dir / "objects")
    writeFile(dir / "HEAD", "main\n")

suite "lmdb store":
    test "fresh worktree and bare init open named databases":
        let work = repoPath()
        let bare = repoPath()
        defer: removeDir(work.parentDir)
        defer: removeDir(bare.parentDir)
        initialize_repo(work)
        initialize_repo(bare, bare = true)
        check fileExists(work / "FORMAT")
        check fileExists(work / "storage" / "data.mdb")
        check fileExists(bare / "bare")
        check fileExists(bare / "FORMAT")
        for repo in [work, bare]:
            let meta = lmdb_pairs(repo, dbMeta)
            check meta.err.len == 0
            check meta.rows.len == 1
            check meta.rows[0].key == "schema"
            var pos = 0
            check read_u32(meta.rows[0].val, pos) == SchemaRevision
            for kind in [dbTrees, dbCommits, dbHistories, dbHeadtree, dbObjects]:
                let rows = lmdb_pairs(repo, kind)
                check rows.err.len == 0
                check rows.rows.len == 0
        close_lmdb(work)
        check prepare_v2_repo(work).len == 0
        check lmdb_pairs(work, dbMeta).rows.len == 1

    test "rollback discards the batch and re-init keeps committed keys":
        let repo = repoPath()
        defer: removeDir(repo.parentDir)
        initialize_repo(repo)
        let aborted = lmdb_write(repo, [LmdbOp(db: dbObjects, key: "gone", val: "no")], commit = false)
        check aborted.len == 0
        check not lmdb_get(repo, dbObjects, "gone").found
        lmdb_fail_next_write(repo, 1)
        check lmdb_write(repo, [LmdbOp(db: dbObjects, key: "nope", val: "x")]) == "injected write failure"
        check not lmdb_get(repo, dbObjects, "nope").found
        check lmdb_write(repo, [LmdbOp(db: dbObjects, key: "kept", val: "yes")]).len == 0
        initialize_repo(repo)
        let got = lmdb_get(repo, dbObjects, "kept")
        check got.found
        check got.val == "yes"

    test "unsupported, unknown, and incomplete layouts are not modified":
        let v1 = repoPath()
        defer: removeDir(v1.parentDir)
        touch_v1(v1)
        let headMt = getLastModificationTime(v1 / "HEAD")
        expect ValueError:
            initialize_repo(v1)
        check not dirExists(v1 / "storage")
        check getLastModificationTime(v1 / "HEAD") == headMt
        check "unsupported repository format" in repo_support_error(v1)

        let unknown = repoPath()
        defer: removeDir(unknown.parentDir)
        createDir(unknown / "storage")
        var rev = "FRFM"
        put_u32(rev, 99'u32)
        writeFile(unknown / "FORMAT", rev)
        writeFile(unknown / "storage" / "data.mdb", "not-a-database")
        writeFile(unknown / "HEAD", "main\n")
        let unknownMt = getLastModificationTime(unknown / "HEAD")
        expect ValueError:
            initialize_repo(unknown)
        check readFile(unknown / "storage" / "data.mdb") == "not-a-database"
        check getLastModificationTime(unknown / "HEAD") == unknownMt
        check "unsupported repository format" in repo_support_error(unknown)

        let rev1 = repoPath()
        defer: removeDir(rev1.parentDir)
        initialize_repo(rev1)
        let rev1Data = readFile(rev1 / "storage" / "data.mdb")
        var oldFmt = "FRFM"
        put_u32(oldFmt, 1'u32)
        writeFile(rev1 / "FORMAT", oldFmt)
        let rev1Mt = getLastModificationTime(rev1 / "storage" / "data.mdb")
        check "unsupported repository format" in repo_support_error(rev1)
        check readFile(rev1 / "storage" / "data.mdb") == rev1Data
        check getLastModificationTime(rev1 / "storage" / "data.mdb") == rev1Mt

        let partial = repoPath()
        defer: removeDir(partial.parentDir)
        createDir(partial)
        writeFile(partial / "FORMAT", encode_format())
        let fmtMt = getLastModificationTime(partial / "FORMAT")
        expect ValueError:
            initialize_repo(partial)
        check not fileExists(partial / "storage" / "data.mdb")
        check getLastModificationTime(partial / "FORMAT") == fmtMt
        check "incomplete repository format" in repo_support_error(partial)

        let mismatch = repoPath()
        defer: removeDir(mismatch.parentDir)
        initialize_repo(mismatch)
        var badRev = ""
        put_u32(badRev, 99'u32)
        check lmdb_write(mismatch, [LmdbOp(db: dbMeta, key: "schema", val: badRev)]).len == 0
        close_lmdb(mismatch)
        let marker = mismatch / "HEAD"
        let mismatchMt = getLastModificationTime(marker)
        check "incomplete repository format" in prepare_v2_repo(mismatch)
        check getLastModificationTime(marker) == mismatchMt

    test "growth keeps one copy of each key and a failed resize writes nothing":
        let repo = repoPath()
        defer: removeDir(repo.parentDir)
        check prepare_v2_repo(repo, TinyMap).len == 0
        var ops = newSeq[LmdbOp](30)
        for i in 0 ..< ops.len:
            ops[i] = LmdbOp(db: dbObjects, key: "g" & $i, val: repeat('k', 2500))
        ops.add(LmdbOp(db: dbObjects, key: "g0", val: "last"))
        check lmdb_write(repo, ops).len == 0
        check lmdb_stats(repo).resizeRetries >= 2
        let rows = lmdb_pairs(repo, dbObjects)
        check rows.err.len == 0
        check rows.rows.len == 30
        check lmdb_get(repo, dbObjects, "g0").val == "last"

        let limited = newSeq[LmdbOp](MaxBatchRecords + 1)
        var tooMany = newSeq[LmdbOp](limited.len)
        for i in 0 ..< tooMany.len:
            tooMany[i] = LmdbOp(db: dbObjects, key: "t" & $i, val: "v")
        check "batch exceeds" in lmdb_write(repo, tooMany)
        check lmdb_pairs(repo, dbObjects).rows.len == 30

        let blocked = repoPath()
        defer: removeDir(blocked.parentDir)
        check prepare_v2_repo(blocked, TinyMap).len == 0
        lmdb_fail_next_resize(blocked, 1)
        let err = lmdb_write(blocked, [LmdbOp(db: dbObjects, key: "nope", val: repeat('z', 1_000_000))])
        check err.len > 0
        check not lmdb_get(blocked, dbObjects, "nope").found
        check lmdb_stats(blocked).resizeRetries < 8
        let huge = repeat('h', MaxBatchBytes + 1)
        check lmdb_write(blocked, [LmdbOp(db: dbObjects, key: "huge", val: huge)]).len == 0
        check lmdb_get(blocked, dbObjects, "huge").val.len == huge.len

    test "a reader keeps its snapshot and a second writer waits":
        let repo = repoPath()
        defer: removeDir(repo.parentDir)
        initialize_repo(repo)
        check lmdb_write(repo, [LmdbOp(db: dbObjects, key: "a", val: "A")]).len == 0
        gPhase.store(0)
        var writer: Thread[string]
        createThread(writer, snapshot_writer, repo)
        let held = lmdb_with_read(repo, proc(view: LmdbView): string {.gcsafe.} =
            let first = view_get(view, dbObjects, "a")
            gPhase.store(1)
            var spins = 0
            while gPhase.load != 2 and spins < 5000:
                sleep(1)
                inc spins
            let second = view_get(view, dbObjects, "b")
            if first.found and first.val == "A":
                gSawOk.store(1)
            if not second.found:
                gMissedFlag.store(1)
            "")
        joinThread(writer)
        check held.len == 0
        check gSawOk.load == 1
        check gMissedFlag.load == 1
        check lmdb_get(repo, dbObjects, "b").val == "B"

        lmdb_pause_writer(repo, 200)
        var pauser: Thread[string]
        createThread(pauser, pause_writer, repo)
        var spins = 0
        while not lmdb_writer_busy(repo) and spins < 3000:
            sleep(1)
            inc spins
        check lmdb_writer_busy(repo)
        let t0 = getMonoTime()
        check lmdb_write(repo, [LmdbOp(db: dbObjects, key: "w2", val: "2")]).len == 0
        let waitedMs = (getMonoTime() - t0).inMilliseconds
        joinThread(pauser)
        check waitedMs > 50
        check lmdb_stats(repo).writerWaitNs > 0

    test "a peer process can grow the map and a clone does not copy lock.mdb":
        let src = repoPath()
        let dst = repoPath()
        defer: removeDir(src.parentDir)
        defer: removeDir(dst.parentDir)
        check prepare_v2_repo(src, TinyMap).len == 0
        check lmdb_write(src, [LmdbOp(db: dbObjects, key: "parent", val: "p")]).len == 0
        var child = startProcess(getAppFilename(), args = ["--lmdb-child", src],
            options = {poStdErrToStdOut})
        let output = readToEof(child.outputStream)
        let code = child.waitForExit()
        child.close()
        check code == 0
        check "child-key peer-0" in output
        check "child-key peer-7" in output
        let peer = lmdb_get(src, dbObjects, "peer-3")
        check peer.err.len == 0
        check peer.found
        check peer.val.len == 8192
        check lmdb_get(src, dbObjects, "parent").val == "p"

        initialize_repo(dst)
        check snapshot_repo(src, dst).len == 0
        check not fileExists(dst / "storage" / "lock.mdb")
        check fileExists(dst / "storage" / "data.mdb")
        close_lmdb(dst)
        check prepare_v2_repo(dst).len == 0
        check lmdb_get(dst, dbObjects, "peer-7").found
        check lmdb_get(dst, dbObjects, "parent").val == "p"

        let bad = repoPath()
        defer: removeDir(bad.parentDir)
        touch_v1(bad)
        let mt = getLastModificationTime(bad / "HEAD")
        check "unsupported repository format" in snapshot_repo(bad, dst)
        check getLastModificationTime(bad / "HEAD") == mt
        check not dirExists(bad / "storage")

    test "close allows rename and removal":
        let repo = repoPath()
        defer: removeDir(repo.parentDir)
        initialize_repo(repo)
        check lmdb_write(repo, [LmdbOp(db: dbMeta, key: "note", val: "n")]).len == 0
        close_lmdb(repo)
        let moved = repo & "-moved"
        moveDir(repo, moved)
        check prepare_v2_repo(moved).len == 0
        check lmdb_get(moved, dbMeta, "note").val == "n"
        close_lmdb(moved)
        removeDir(moved)
        check not dirExists(moved)
