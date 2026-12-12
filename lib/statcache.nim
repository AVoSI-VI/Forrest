import std/[algorithm, os, sets, strutils, tables, times]

when defined(posix):
    import std/posix

import filehasher, indexcodec, objectcodec, repopath

const
    FrscMagic = "FRSC"
    FrscVersion = 1'u32
    FrscMinRecordLen = 42     # pathLen(4) + modeByte(1) + oidKind(1) + 5 numeric fields(36)

type
    EntryStat* = object
        ok*: bool
        isSymlink*: bool
        isDir*: bool
        size*: int64
        mtimeSec*: int64
        mtimeNsec*: int32
        ino*: uint64
        dev*: uint64

    StatCacheEntry* = object
        oidRaw*: array[32, uint8]
        modeByte*: uint8
        hasOid*: bool
        size*: int64
        mtimeSec*: int64
        mtimeNsec*: int32
        ino*: uint64
        dev*: uint64

    StatCache* = object
        writtenSec*: int64
        writtenNsec*: int32
        entries*: Table[string, StatCacheEntry]
        dirty*: bool

proc entry_oid_hex*(e: StatCacheEntry): string {.inline, gcsafe.} =
    if not e.hasOid: "" else: raw32_to_hex(e.oidRaw)

proc entry_mode*(e: StatCacheEntry): string {.inline, gcsafe.} =
    byte_to_mode(e.modeByte)

proc make_statcache_entry*(oidHex, mode: string, st: EntryStat): StatCacheEntry {.gcsafe.} =
    var oidRaw: array[32, uint8]
    let valid = hex_to_raw32(oidHex, oidRaw)
    StatCacheEntry(
        oidRaw: oidRaw,
        modeByte: mode_to_byte(mode),
        hasOid: valid,
        size: st.size,
        mtimeSec: st.mtimeSec,
        mtimeNsec: st.mtimeNsec,
        ino: st.ino,
        dev: st.dev)

proc ts_ge*(aSec: int64, aNsec: int32, bSec: int64, bNsec: int32): bool =
    (aSec > bSec) or (aSec == bSec and aNsec >= bNsec)

proc ts_lt*(aSec: int64, aNsec: int32, bSec: int64, bNsec: int32): bool =
    (aSec < bSec) or (aSec == bSec and aNsec < bNsec)

proc lstat_entry*(path: string): EntryStat =
    ## Inspects a path via `lstat` (or Windows non-following handle query) without
    ## dereferencing symlinks or opening file contents.
    if path.len == 0:
        return EntryStat(ok: false)
    when defined(posix):
        var st: Stat
        if lstat(path.cstring, st) != 0:
            return EntryStat(ok: false)
        result.ok = true
        result.isSymlink = S_ISLNK(st.st_mode)
        result.isDir = (not result.isSymlink) and S_ISDIR(st.st_mode)
        result.size = int64(st.st_size)
        result.ino = uint64(st.st_ino)
        result.dev = uint64(st.st_dev)
        when compiles(st.st_mtim):
            result.mtimeSec = int64(st.st_mtim.tv_sec)
            result.mtimeNsec = int32(st.st_mtim.tv_nsec)
        elif compiles(st.st_mtimespec):
            result.mtimeSec = int64(st.st_mtimespec.tv_sec)
            result.mtimeNsec = int32(st.st_mtimespec.tv_nsec)
        else:
            result.mtimeSec = int64(st.st_mtime)
            result.mtimeNsec = 0'i32
    else:
        try:
            let info = getFileInfo(path, followSymlink = false)
            result.ok = true
            result.isSymlink = info.kind in {pcLinkToFile, pcLinkToDir} or symlinkExists(path)
            result.isDir = (not result.isSymlink) and info.kind == pcDir
            result.size = int64(info.size)
            if result.isSymlink:
                try:
                    result.size = int64(read_symlink_target(path).len)
                except CatchableError:
                    discard
            result.mtimeSec = info.lastWriteTime.toUnix()
            result.mtimeNsec = int32(info.lastWriteTime.nanosecond)
            result.ino = cast[uint64](info.id.file)
            result.dev = uint64(cast[uint32](info.id.device))
        except CatchableError:
            result.ok = false

proc statcache_path*(repoDir: string): string =
    resolve_repo_dir(repoDir) / "serialized" / "statcache.bin"

proc encode_statcache_bin*(cache: StatCache): string =
    var keys = newSeqOfCap[string](cache.entries.len)
    for k, e in cache.entries.pairs:
        if e.hasOid:
            keys.add(k)
    keys.sort()
    var total = 24
    for k in keys:
        total += 4 + k.len + 1 + 1 + 32 + 36
    result = newStringOfCap(total)
    result.add(FrscMagic)
    put_u32(result, FrscVersion)
    put_i64(result, cache.writtenSec)
    put_i32(result, cache.writtenNsec)
    put_u32(result, uint32(keys.len))
    for k in keys:
        let e = cache.entries[k]
        put_str_u32(result, k)
        put_u8(result, if e.modeByte == ModeByteSymlink: ModeByteSymlink else: ModeByteRegular)
        put_u8(result, 1'u8)
        let prevLen = result.len
        result.setLen(prevLen + 32)
        copyMem(addr result[prevLen], unsafeAddr e.oidRaw[0], 32)
        put_i64(result, e.size)
        put_i64(result, e.mtimeSec)
        put_i32(result, e.mtimeNsec)
        put_u64(result, e.ino)
        put_u64(result, e.dev)

proc decode_statcache_bin*(raw: string): StatCache =
    if raw.len < 24 or raw[0 .. 3] != FrscMagic:
        raise newException(ValueError, "invalid statcache.bin magic")
    var pos = 4
    let ver = read_u32(raw, pos)
    if ver != FrscVersion:
        raise newException(ValueError, "unsupported statcache.bin version: " & $ver)
    result.writtenSec = read_i64(raw, pos)
    result.writtenNsec = read_i32(raw, pos)
    let count = int(read_u32(raw, pos))
    if count < 0 or uint64(count) * uint64(FrscMinRecordLen) > uint64(raw.len - pos):
        raise newException(ValueError, "invalid statcache.bin entry count")
    result.entries = initTable[string, StatCacheEntry](max(16, count))
    for i in 0 ..< count:
        discard i
        let path = read_str_u32(raw, pos)
        let modeByte = read_u8(raw, pos)
        let oidKind = read_u8(raw, pos)
        var oidRaw: array[32, uint8]
        var hasOid = false
        case oidKind
        of 0'u8:
            hasOid = false
        of 1'u8:
            if pos + 32 > raw.len:
                raise newException(ValueError, "truncated raw OID in statcache.bin")
            copyMem(addr oidRaw[0], unsafeAddr raw[pos], 32)
            pos += 32
            hasOid = true
        of 2'u8:
            let n = int(read_u16(raw, pos))
            if pos + n > raw.len:
                raise newException(ValueError, "truncated fallback OID in statcache.bin")
            pos += n
            hasOid = false
        else:
            raise newException(ValueError, "invalid OID kind byte in statcache.bin")
        let size = read_i64(raw, pos)
        let mtimeSec = read_i64(raw, pos)
        let mtimeNsec = read_i32(raw, pos)
        let ino = read_u64(raw, pos)
        let dev = read_u64(raw, pos)
        if hasOid:
            result.entries[path] = StatCacheEntry(
                oidRaw: oidRaw,
                modeByte: if modeByte == ModeByteSymlink: ModeByteSymlink else: ModeByteRegular,
                hasOid: true,
                size: size,
                mtimeSec: mtimeSec,
                mtimeNsec: mtimeNsec,
                ino: ino,
                dev: dev)
    if pos != raw.len:
        raise newException(ValueError, "trailing bytes in statcache.bin")

proc init_statcache*(): StatCache =
    StatCache(entries: initTable[string, StatCacheEntry](), dirty: false)

proc load_statcache*(repoDir: string): StatCache =
    result = init_statcache()
    let path = statcache_path(repoDir)
    if not fileExists(path):
        return
    try:
        let raw = readFile(path)
        if raw.len == 0:
            return
        result = decode_statcache_bin(raw)
    except CatchableError:
        return init_statcache()
    let fileSt = lstat_entry(path)
    if fileSt.ok:
        if (result.writtenSec == 0 and result.writtenNsec == 0) or
                ts_lt(fileSt.mtimeSec, fileSt.mtimeNsec, result.writtenSec, result.writtenNsec):
            result.writtenSec = fileSt.mtimeSec
            result.writtenNsec = fileSt.mtimeNsec

proc save_statcache*(repoDir: string, cache: var StatCache) =
    let path = statcache_path(repoDir)
    let parent = parentDir(path)
    if parent.len > 0:
        createDir(parent)
    let tmp = path & ".tmp." & $getCurrentProcessId() & "." & $next_tmp_seq()
    try:
        # Probe the filesystem clock via the temp file's own lstat mtime so coarse
        # filesystem timestamps never lag wall-clock time (preventing racy-stat misses).
        writeFile(tmp, "")
        let probe = lstat_entry(tmp)
        if probe.ok:
            cache.writtenSec = probe.mtimeSec
            cache.writtenNsec = probe.mtimeNsec
        else:
            let nowT = getTime()
            cache.writtenSec = nowT.toUnix()
            cache.writtenNsec = int32(nowT.nanosecond)
        writeFile(tmp, encode_statcache_bin(cache))
        moveFile(tmp, path)
        cache.dirty = false
    except CatchableError:
        if fileExists(tmp):
            try:
                removeFile(tmp)
            except CatchableError:
                discard

proc is_racy*(cache: StatCache, st: EntryStat): bool =
    if cache.writtenSec == 0 and cache.writtenNsec == 0:
        return true
    ts_ge(st.mtimeSec, st.mtimeNsec, cache.writtenSec, cache.writtenNsec)

proc stat_matches_raw*(cache: StatCache, key: string, st: EntryStat): tuple[
        hit: bool, oidRaw: array[32, uint8], modeByte: uint8] =
    if not st.ok or st.isDir or not cache.entries.hasKey(key):
        return
    if is_racy(cache, st):
        return
    let e = cache.entries[key]
    if not e.hasOid:
        return
    let actualModeByte = if st.isSymlink: ModeByteSymlink else: ModeByteRegular
    if e.modeByte == actualModeByte and
            e.size == st.size and
            e.mtimeSec == st.mtimeSec and
            e.mtimeNsec == st.mtimeNsec and
            e.ino == st.ino and
            e.dev == st.dev:
        return (true, e.oidRaw, e.modeByte)

proc stat_matches*(cache: StatCache, key: string, st: EntryStat): tuple[hit: bool, oid, mode: string] =
    let m = stat_matches_raw(cache, key, st)
    if not m.hit:
        return (false, "", "")
    (true, raw32_to_hex(m.oidRaw), byte_to_mode(m.modeByte))

proc record_stat_from_raw*(cache: var StatCache, key: string, st: EntryStat,
        oidRaw: array[32, uint8], modeByte: uint8) =
    if not st.ok or st.isDir:
        return
    let next = StatCacheEntry(
        oidRaw: oidRaw,
        modeByte: if modeByte == ModeByteSymlink: ModeByteSymlink else: ModeByteRegular,
        hasOid: true,
        size: st.size,
        mtimeSec: st.mtimeSec,
        mtimeNsec: st.mtimeNsec,
        ino: st.ino,
        dev: st.dev)
    if cache.entries.hasKey(key) and cache.entries[key] == next:
        if is_racy(cache, st):
            cache.dirty = true
        return
    cache.entries[key] = next
    cache.dirty = true

proc record_stat_from*(cache: var StatCache, key: string, st: EntryStat, oid, mode: string) =
    if not st.ok or st.isDir or oid.len == 0:
        return
    var oidRaw: array[32, uint8]
    if not hex_to_raw32(oid, oidRaw):
        return
    record_stat_from_raw(cache, key, st, oidRaw, mode_to_byte(mode))

proc record_stat_raw*(cache: var StatCache, key, nativePath: string,
        oidRaw: array[32, uint8], modeByte: uint8) =
    let st = lstat_entry(nativePath)
    record_stat_from_raw(cache, key, st, oidRaw, modeByte)

proc record_stat*(cache: var StatCache, key, nativePath, oid, mode: string) =
    let st = lstat_entry(nativePath)
    record_stat_from(cache, key, st, oid, mode)

proc remove_stat*(cache: var StatCache, key: string) =
    if cache.entries.hasKey(key):
        cache.entries.del(key)
        cache.dirty = true

proc prune_statcache*(cache: var StatCache, keepKeys: HashSet[string]) =
    var stale: seq[string] = @[]
    for k in cache.entries.keys():
        if k notin keepKeys:
            stale.add(k)
    for k in stale:
        cache.entries.del(k)
        cache.dirty = true

proc cached_has_symlink_ancestor*(worktree, key: string,
        dirCache: var Table[string, bool]): bool =
    ## Memoized version of `has_symlink_ancestor` avoiding repeated per-file
    ## `lstat` calls on shared ancestor directories across large trees.
    var rel = key.replace('\\', '/')
    if rel.startsWith("./"):
        rel = rel[2 .. ^1]
    if rel.len == 0 or rel == ".":
        return false
    let parts = rel.split('/')
    if parts.len <= 1:
        return false
    var prefix = ""
    var cur = worktree
    for i in 0 ..< parts.len - 1:
        let seg = parts[i]
        if seg.len == 0 or seg == ".":
            continue
        prefix = if prefix.len == 0: seg else: prefix & "/" & seg
        cur = cur / seg
        if dirCache.hasKey(prefix):
            if dirCache[prefix]:
                return true
        else:
            let isLink = symlinkExists(cur)
            dirCache[prefix] = isLink
            if isLink:
                return true
    false

proc resolve_worktree_oid*(cache: var StatCache, key, nativePath: string,
        stOpt: EntryStat = EntryStat()): tuple[oid, mode, error: string, hashed: bool] =
    ## Resolves a tracked worktree entry's OID and mode using `statcache.bin` on
    ## non-racy `lstat` hits, falling back to hashing and opportunistically
    ## refreshing the cache on stat misses or racy timestamps.
    let st = if stOpt.ok: stOpt else: lstat_entry(nativePath)
    if not st.ok or st.isDir:
        return ("", "", "cannot read " & key & ": file not found", false)
    let matched = stat_matches(cache, key, st)
    if matched.hit:
        return (matched.oid, matched.mode, "", false)
    try:
        let h = hash_worktree_entry(nativePath)
        record_stat_from(cache, key, st, h.oid, h.mode)
        (h.oid, h.mode, "", true)
    except CatchableError as e:
        ("", "", "cannot read " & key & ": " & e.msg, false)
