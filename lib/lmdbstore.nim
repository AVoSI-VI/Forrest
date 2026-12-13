import std/[exitprocs, locks, os, tables]

import binio, lmdbabi, repopath

type
    DbKind* = enum
        dbMeta, dbTrees, dbCommits, dbHistories, dbHeadtree, dbObjects

    RepoFileKind* = enum
        rfFresh, rfV2, rfUnsupported, rfIncomplete, rfUnknownRev

    LmdbStats* = object
        batches*: int
        records*: int
        bytes*: int64
        resizeRetries*: int
        writerWaitNs*: int64

    LmdbOp* = object
        db*: DbKind
        key*: string
        val*: string
        delete*: bool
        noOverwrite*: bool

    ResizeLock* = object
        ok*: bool
        fd*: cint
        handle*: pointer

    LmdbEnv* = ref object
        canon*: string
        handle*: pointer
        dbis*: array[DbKind, cuint]
        dbReady*: array[DbKind, bool]
        gate*: Lock
        cond*: Cond
        active*: int
        resizing*: bool
        writerBusy*: bool
        mapSize*: uint64
        pageSize*: uint64
        stats*: LmdbStats
        failGrows*: int
        failWrites*: int
        pauseMs*: int
        maxKey*: int
        alive*: bool

const
    SchemaRevision* = 5'u32
    InjectedWriteFail* = -1.cint
    SchemaKey* = "schema"
    FormatMagic = "FRFM"
    DefaultMapSize* = 8'u64 * 1024 * 1024
    DefaultPage* = 4096'u64
    MaxNamedDbs* = 8.cuint
    MaxBatchRecords* = 4096
    MaxBatchBytes* = 8 * 1024 * 1024
    MsgUnsupported* = "unsupported repository format: Forrest v2 needs a fresh repository; this one was left unchanged"
    MsgIncomplete* = "incomplete repository format: FORMAT and storage/data.mdb do not match; refusing to modify this repository"
    MsgUnknownRev* = "unsupported repository format: revision is not supported; refusing to modify this repository"

var regLock: Lock
var reg = initTable[string, LmdbEnv]()
initLock(regLock)

var
    statsLoaded = false
    statsArmed = false
    statsPath = ""

proc storage_stats_file(): string {.gcsafe.} =
    {.cast(gcsafe).}:
        if not statsLoaded:
            statsLoaded = true
            statsPath = getEnv("FORREST_STORAGE_STATS")
        statsPath

proc copy_live_envs(): seq[LmdbEnv] {.gcsafe.} =
    {.cast(gcsafe).}:
        withLock regLock:
            for env in reg.values:
                if env.alive:
                    result.add(env)

proc dump_storage_stats() {.noconv, raises: [].} =
    ## One line per open environment. Counters only; no key scan.
    let path = storage_stats_file()
    if path.len == 0:
        return
    var text = ""
    for env in copy_live_envs():
        var info: MdbEnvInfo
        var mapBytes = env.mapSize
        var used = 0'u64
        if not env.handle.isNil and mdb_env_info(env.handle, addr info) == MDB_SUCCESS:
            mapBytes = uint64(info.me_mapsize)
            let page = if env.pageSize > 0: env.pageSize else: DefaultPage
            used = (uint64(info.me_last_pgno) + 1) * page
        text.add("batches=" & $env.stats.batches)
        text.add(" records=" & $env.stats.records)
        text.add(" bytes=" & $env.stats.bytes)
        text.add(" resize_retries=" & $env.stats.resizeRetries)
        text.add(" map_bytes=" & $mapBytes)
        text.add(" used_bytes=" & $used & "\n")
    try:
        let f = open(path, fmAppend)
        f.write(text)
        f.close()
    except CatchableError:
        discard

proc arm_storage_stats() {.gcsafe.} =
    {.cast(gcsafe).}:
        if statsArmed or storage_stats_file().len == 0:
            return
        statsArmed = true
        addExitProc(dump_storage_stats)

proc repo_canon*(repoDir: string): string {.gcsafe.} =
    canonical_path(repoDir)

proc storage_dir*(repoDir: string): string {.inline, gcsafe.} =
    repoDir / "storage"

proc format_path*(repoDir: string): string {.inline, gcsafe.} =
    repoDir / "FORMAT"

proc data_mdb_path*(repoDir: string): string {.inline, gcsafe.} =
    storage_dir(repoDir) / "data.mdb"

proc db_name*(kind: DbKind): cstring {.gcsafe.} =
    case kind
    of dbMeta: cstring"meta"
    of dbTrees: cstring"trees"
    of dbCommits: cstring"commits"
    of dbHistories: cstring"histories"
    of dbHeadtree: cstring"headtree"
    of dbObjects: cstring"objects"

proc schema_bytes*(): string {.gcsafe.} =
    result = ""
    put_u32(result, SchemaRevision)

proc encode_format*(): string {.gcsafe.} =
    result = FormatMagic
    put_u32(result, SchemaRevision)

proc has_repo_markers(dir: string): bool =
    fileExists(dir / "HEAD") or fileExists(dir / "bare") or
        dirExists(dir / "objects") or dirExists(dir / "branches") or
        dirExists(dir / "commits") or dirExists(dir / "serialized")

proc read_format_rev(path: string): tuple[ok: bool, rev: uint32] =
    if not fileExists(path):
        return (false, 0)
    var raw = ""
    try:
        raw = readFile(path)
    except CatchableError:
        return (false, 0)
    if raw.len != 8 or not has_magic4(raw, FormatMagic):
        return (false, 0)
    var pos = 4
    try:
        (true, read_u32(raw, pos))
    except CatchableError:
        (false, 0)

proc classify_repo_files*(repoDir: string): RepoFileKind {.gcsafe.} =
    ## File-level gate. Does not open LMDB and does not create files.
    let dir = repo_canon(repoDir)
    if not dirExists(dir):
        return rfFresh
    let hasFmt = fileExists(format_path(dir))
    let hasData = fileExists(data_mdb_path(dir))
    if hasFmt != hasData:
        return rfIncomplete
    if hasFmt:
        let parsed = read_format_rev(format_path(dir))
        if not parsed.ok:
            return rfIncomplete
        if parsed.rev != SchemaRevision:
            return rfUnknownRev
        return rfV2
    if has_repo_markers(dir):
        return rfUnsupported
    rfFresh

proc lookup_env*(repoDir: string): LmdbEnv {.gcsafe.} =
    let canon = repo_canon(repoDir)
    {.cast(gcsafe).}:
        withLock regLock:
            if canon in reg and reg[canon].alive:
                result = reg[canon]

proc lmdb_max_key*(repoDir: string): int {.gcsafe.} =
    ## Native LMDB key limit for this environment. 511 on the vendored build.
    let env = lookup_env(repoDir)
    if env.isNil or env.maxKey < 2: 511 else: env.maxKey

proc register_env*(env: LmdbEnv): LmdbEnv {.gcsafe.} =
    ## Publishes `env` unless this process already has one for the path.
    {.cast(gcsafe).}:
        withLock regLock:
            if env.canon in reg and reg[env.canon].alive and reg[env.canon] != env:
                return reg[env.canon]
            reg[env.canon] = env
    arm_storage_stats()
    env

proc unregister_env*(env: LmdbEnv) {.gcsafe.} =
    if env == nil:
        return
    {.cast(gcsafe).}:
        withLock regLock:
            if env.canon in reg and reg[env.canon] == env:
                reg.del(env.canon)

proc destroy_env*(env: LmdbEnv) {.gcsafe.} =
    if env == nil or not env.alive:
        return
    env.alive = false
    if not env.handle.isNil:
        mdb_env_close(env.handle)
        env.handle = nil
    deinitCond(env.cond)
    deinitLock(env.gate)

proc close_lmdb*(repoDir: string) {.gcsafe.} =
    let env = lookup_env(repoDir)
    if env == nil:
        return
    unregister_env(env)
    destroy_env(env)

proc open_raw_env*(dir: string, mapSize: uint64, setSize: bool): tuple[env: LmdbEnv, err: string] {.gcsafe.} =
    lmdb_checked_version()
    let canon = repo_canon(dir)
    createDir(storage_dir(canon))
    var handle: pointer
    var rc = mdb_env_create(addr handle)
    if rc != MDB_SUCCESS:
        return (nil, lmdb_error(rc))
    rc = mdb_env_set_maxdbs(handle, MaxNamedDbs)
    if rc != MDB_SUCCESS:
        mdb_env_close(handle)
        return (nil, lmdb_error(rc))
    if setSize:
        rc = mdb_env_set_mapsize(handle, csize_t(mapSize))
        if rc != MDB_SUCCESS:
            mdb_env_close(handle)
            return (nil, lmdb_error(rc))
    let path = storage_dir(canon)
    rc = mdb_env_open(handle, cstring(path), 0.cuint, 0o644.cuint)
    if rc != MDB_SUCCESS:
        mdb_env_close(handle)
        return (nil, lmdb_error(rc))
    var info: MdbEnvInfo
    var page = DefaultPage
    discard mdb_env_info(handle, addr info)
    var stat: MdbStat
    if mdb_env_stat(handle, addr stat) == MDB_SUCCESS and stat.ms_psize > 0:
        page = uint64(stat.ms_psize)
    var maxKey = int(mdb_env_get_maxkeysize(handle))
    if maxKey < 2:
        maxKey = 511
    let opened = LmdbEnv(canon: canon, handle: handle, alive: true,
        mapSize: if info.me_mapsize > 0: uint64(info.me_mapsize) else: mapSize,
        pageSize: page, maxKey: maxKey)
    initLock(opened.gate)
    initCond(opened.cond)
    (opened, "")

proc read_map_size*(env: LmdbEnv): uint64 {.gcsafe.} =
    var info: MdbEnvInfo
    if env == nil or env.handle.isNil:
        return 0
    if mdb_env_info(env.handle, addr info) != MDB_SUCCESS:
        return env.mapSize
    uint64(info.me_mapsize)

proc apply_map_size*(env: LmdbEnv, size: uint64): string {.gcsafe.} =
    ## `size == 0` adopts a peer's published map. A positive size grows.
    if size > 0 and env.failGrows > 0:
        dec env.failGrows
        return "mdb_env_set_mapsize failed"
    let rc = mdb_env_set_mapsize(env.handle, csize_t(size))
    if rc != MDB_SUCCESS:
        return lmdb_error(rc) & " (requested " & $size & ")"
    let observed = read_map_size(env)
    if size > 0 and observed < size:
        return "mdb_env_set_mapsize left map at " & $observed & " after " & $size
    env.mapSize = if observed > 0: observed else: size
    ""

when defined(windows):
    const
        WGenericRead = 0x80000000'i32
        WGenericWrite = 0x40000000'i32
        WShareRead = 1'i32
        WShareWrite = 2'i32
        WOpenAlways = 4'i32
        WNormal = 0x80'i32
        WLockExclusive = 2'i32

    type WOverlapped {.final.} = object
        internal, internalHigh: int
        offset, offsetHigh: int32
        hEvent: pointer

    proc createFileA(name: cstring, access, share: int32, sec: pointer,
            disp, flags: int32, tmpl: pointer): pointer {.importc: "CreateFileA",
            stdcall, dynlib: "kernel32".}
    proc lockFileEx(h: pointer, flags, reserved, low, high: int32,
            ov: ptr WOverlapped): int32 {.importc: "LockFileEx", stdcall, dynlib: "kernel32".}
    proc unlockFileEx(h: pointer, reserved, low, high: int32,
            ov: ptr WOverlapped): int32 {.importc: "UnlockFileEx", stdcall, dynlib: "kernel32".}
    proc closeHandle(h: pointer): int32 {.importc: "CloseHandle", stdcall, dynlib: "kernel32".}

    proc acquire_storage_lock*(repoDir, lockName: string): ResizeLock {.gcsafe.} =
        let path = storage_dir(repo_canon(repoDir)) / lockName
        createDir(parentDir(path))
        let handle = createFileA(cstring(path), WGenericRead or WGenericWrite,
            WShareRead or WShareWrite, nil, WOpenAlways, WNormal, nil)
        if handle.isNil or cast[int](handle) == -1:
            return
        var ov: WOverlapped
        if lockFileEx(handle, WLockExclusive, 0, 1, 0, addr ov) == 0:
            discard closeHandle(handle)
            return
        ResizeLock(ok: true, handle: handle)

    proc acquire_resize_lock*(repoDir: string): ResizeLock {.gcsafe.} =
        acquire_storage_lock(repoDir, "resize.lock")

    proc release_resize_lock*(lock: ResizeLock) {.gcsafe.} =
        if not lock.ok or lock.handle.isNil:
            return
        var ov: WOverlapped
        discard unlockFileEx(lock.handle, 0, 1, 0, addr ov)
        discard closeHandle(lock.handle)
else:
    import std/posix

    proc flock(fd: cint, operation: cint): cint {.importc, header: "<sys/file.h>", cdecl.}
    const
        LOCK_EX = 2.cint
        LOCK_UN = 8.cint

    proc acquire_storage_lock*(repoDir, lockName: string): ResizeLock {.gcsafe.} =
        let path = storage_dir(repo_canon(repoDir)) / lockName
        createDir(parentDir(path))
        let fd = posix.open(cstring(path), posix.O_RDWR or posix.O_CREAT, Mode(0o644))
        if fd < 0:
            return
        if flock(fd, LOCK_EX) != 0:
            discard posix.close(fd)
            return
        ResizeLock(ok: true, fd: fd)

    proc acquire_resize_lock*(repoDir: string): ResizeLock {.gcsafe.} =
        acquire_storage_lock(repoDir, "resize.lock")

    proc release_resize_lock*(lock: ResizeLock) {.gcsafe.} =
        if not lock.ok:
            return
        discard flock(lock.fd, LOCK_UN)
        discard posix.close(lock.fd)

proc release_storage_lock*(lock: ResizeLock) {.inline, gcsafe.} =
    release_resize_lock(lock)

proc write_format_file*(repoDir: string) {.gcsafe.} =
    write_file_atomic(format_path(repo_canon(repoDir)), encode_format())

proc copy_repo_files*(src, dst: string) {.gcsafe.} =
    ## Copies a repository tree except `storage/` and any `lock.mdb`.
    createDir(dst)
    for kind, path in walkDir(src):
        let name = extractFilename(path)
        if name == "lock.mdb":
            continue
        let target = dst / name
        if kind == pcDir and not symlinkExists(path):
            if name == "storage":
                continue
            copy_repo_files(path, target)
        else:
            if fileExists(target):
                removeFile(target)
            copyFile(path, target)

proc replace_storage_from*(env: LmdbEnv, dstRepo: string): string {.gcsafe.} =
    let storage = storage_dir(repo_canon(dstRepo))
    if dirExists(storage):
        removeDir(storage)
    createDir(storage)
    let rc = mdb_env_copy(env.handle, cstring(storage))
    if rc != MDB_SUCCESS:
        return lmdb_error(rc)
    let lockFile = storage / "lock.mdb"
    if fileExists(lockFile):
        removeFile(lockFile)
    ""
