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

    SortedStatEntry* = object
        path*: string
        entry*: StatCacheEntry

    SortedStatCache* = object
        writtenSec*: int64
        writtenNsec*: int32
        entries*: seq[SortedStatEntry]

    StatCacheDelta* = object
        path*: string
        present*: bool
        entry*: StatCacheEntry

proc entry_oid_hex*(e: StatCacheEntry): string {.inline, gcsafe.} =
    if not e.hasOid: "" else: raw32_to_hex(e.oidRaw)

proc entry_mode*(e: StatCacheEntry): string {.inline, gcsafe.} =
    byte_to_mode(e.modeByte)

proc make_statcache_entry_raw*(oidRaw: array[32, uint8], modeByte: uint8,
        st: EntryStat): StatCacheEntry {.inline, gcsafe.} =
    StatCacheEntry(
        oidRaw: oidRaw,
        modeByte: if modeByte == ModeByteSymlink: ModeByteSymlink else: ModeByteRegular,
        hasOid: true, size: st.size, mtimeSec: st.mtimeSec, mtimeNsec: st.mtimeNsec,
        ino: st.ino, dev: st.dev)

proc make_statcache_entry*(oidHex, mode: string, st: EntryStat): StatCacheEntry {.gcsafe.} =
    var oidRaw: array[32, uint8]
    let valid = hex_to_raw32(oidHex, oidRaw)
    StatCacheEntry(
        oidRaw: oidRaw, modeByte: mode_to_byte(mode), hasOid: valid,
        size: st.size, mtimeSec: st.mtimeSec, mtimeNsec: st.mtimeNsec,
        ino: st.ino, dev: st.dev)

proc ts_ge*(aSec: int64, aNsec: int32, bSec: int64, bNsec: int32): bool {.inline, gcsafe.} =
    (aSec > bSec) or (aSec == bSec and aNsec >= bNsec)

proc ts_lt*(aSec: int64, aNsec: int32, bSec: int64, bNsec: int32): bool {.inline, gcsafe.} =
    (aSec < bSec) or (aSec == bSec and aNsec < bNsec)

proc is_racy_ts*(writtenSec: int64, writtenNsec: int32, st: EntryStat): bool {.inline, gcsafe.} =
    (writtenSec == 0 and writtenNsec == 0) or ts_ge(st.mtimeSec, st.mtimeNsec, writtenSec, writtenNsec)

proc stat_entry_matches*(e: StatCacheEntry, st: EntryStat): bool {.inline, gcsafe.} =
    if not st.ok or st.isDir or not e.hasOid:
        return false
    let actualModeByte = if st.isSymlink: ModeByteSymlink else: ModeByteRegular
    e.modeByte == actualModeByte and e.size == st.size and
        e.mtimeSec == st.mtimeSec and e.mtimeNsec == st.mtimeNsec and
        e.ino == st.ino and e.dev == st.dev

when defined(posix):
    proc lstat_cstr*(path: cstring): EntryStat {.inline, gcsafe.} =
        ## Zero-allocation POSIX `lstat` wrapper shared by sequential and worker scans.
        if path.isNil or path[0] == '\0':
            return EntryStat(ok: false)
        var st: Stat
        if lstat(path, st) != 0:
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

proc lstat_entry*(path: string): EntryStat {.gcsafe.} =
    ## Inspects a path via `lstat` (or Windows non-following handle query) without
    ## dereferencing symlinks or opening file contents.
    if path.len == 0:
        return EntryStat(ok: false)
    when defined(posix):
        lstat_cstr(path.cstring)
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

proc encode_sorted_statcache_bin*(cache: SortedStatCache): string =
    var validCount = 0
    var total = 24
    for item in cache.entries:
        if item.entry.hasOid:
            inc validCount
            total += 4 + item.path.len + 1 + 1 + 32 + 36
    result = newStringOfCap(total)
    result.add(FrscMagic)
    put_u32(result, FrscVersion)
    put_i64(result, cache.writtenSec)
    put_i32(result, cache.writtenNsec)
    put_u32(result, uint32(validCount))
    for item in cache.entries:
        let e = item.entry
        if not e.hasOid:
            continue
        put_str_u32(result, item.path)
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

proc to_sorted_statcache(cache: StatCache): SortedStatCache =
    result.writtenSec = cache.writtenSec
    result.writtenNsec = cache.writtenNsec
    result.entries = newSeqOfCap[SortedStatEntry](cache.entries.len)
    for k, e in cache.entries.pairs:
        if e.hasOid:
            result.entries.add(SortedStatEntry(path: k, entry: e))
    result.entries.sort(proc(a, b: SortedStatEntry): int = cmp(a.path, b.path))

proc encode_statcache_bin*(cache: StatCache): string =
    encode_sorted_statcache_bin(to_sorted_statcache(cache))

proc sort_dedup_by_path[T](items: openArray[T]): seq[T] =
    var indexed = newSeqOfCap[tuple[idx: int, item: T]](items.len)
    for i, item in items:
        if item.path.len > 0:
            indexed.add((i, item))
    indexed.sort(proc(a, b: tuple[idx: int, item: T]): int =
        result = cmp(a.item.path, b.item.path)
        if result == 0:
            result = cmp(a.idx, b.idx))
    result = newSeqOfCap[T](indexed.len)
    for pair in indexed:
        if result.len > 0 and result[^1].path == pair.item.path:
            result[^1] = pair.item
        else:
            result.add(pair.item)

proc decode_statcache_sorted*(raw: string): SortedStatCache =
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
    result.entries = newSeqOfCap[SortedStatEntry](count)
    var needsSort = false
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
        else:
            raise newException(ValueError, "invalid OID kind byte in statcache.bin")
        let size = read_i64(raw, pos)
        let mtimeSec = read_i64(raw, pos)
        let mtimeNsec = read_i32(raw, pos)
        let ino = read_u64(raw, pos)
        let dev = read_u64(raw, pos)
        if hasOid:
            if result.entries.len > 0 and cmp(result.entries[^1].path, path) >= 0:
                needsSort = true
            result.entries.add(SortedStatEntry(path: path, entry: StatCacheEntry(
                oidRaw: oidRaw,
                modeByte: if modeByte == ModeByteSymlink: ModeByteSymlink else: ModeByteRegular,
                hasOid: true, size: size, mtimeSec: mtimeSec, mtimeNsec: mtimeNsec,
                ino: ino, dev: dev)))
    if pos != raw.len:
        raise newException(ValueError, "trailing bytes in statcache.bin")
    if needsSort:
        result.entries = sort_dedup_by_path(result.entries)

proc sorted_to_table_statcache(sorted: SortedStatCache): StatCache =
    result.writtenSec = sorted.writtenSec
    result.writtenNsec = sorted.writtenNsec
    result.entries = initTable[string, StatCacheEntry](max(16, sorted.entries.len))
    for item in sorted.entries:
        result.entries[item.path] = item.entry
    result.dirty = false

proc decode_statcache_bin*(raw: string): StatCache =
    sorted_to_table_statcache(decode_statcache_sorted(raw))

proc init_statcache*(): StatCache =
    StatCache(entries: initTable[string, StatCacheEntry](), dirty: false)

proc init_sorted_statcache*(): SortedStatCache =
    SortedStatCache(entries: @[])

proc load_statcache_sorted*(repoDir: string): SortedStatCache =
    result = init_sorted_statcache()
    let path = statcache_path(repoDir)
    if not fileExists(path):
        return
    try:
        let raw = readFile(path)
        if raw.len == 0:
            return
        result = decode_statcache_sorted(raw)
    except CatchableError:
        return init_sorted_statcache()
    let fileSt = lstat_entry(path)
    if fileSt.ok and ((result.writtenSec == 0 and result.writtenNsec == 0) or
            ts_lt(fileSt.mtimeSec, fileSt.mtimeNsec, result.writtenSec, result.writtenNsec)):
        result.writtenSec = fileSt.mtimeSec
        result.writtenNsec = fileSt.mtimeNsec

proc load_statcache*(repoDir: string): StatCache =
    sorted_to_table_statcache(load_statcache_sorted(repoDir))

proc find_statcache_entry*(cache: SortedStatCache, path: string): int {.gcsafe.} =
    var lo = 0
    var hi = cache.entries.len - 1
    while lo <= hi:
        let mid = (lo + hi) shr 1
        let c = cmp(cache.entries[mid].path, path)
        if c == 0: return mid
        elif c < 0: lo = mid + 1
        else: hi = mid - 1
    -1

proc save_sorted_statcache*(repoDir: string, cache: var SortedStatCache) =
    let path = statcache_path(repoDir)
    let parent = parentDir(path)
    if parent.len > 0:
        createDir(parent)
    let tmp = path & ".tmp." & $getCurrentProcessId() & "." & $next_tmp_seq()
    try:
        # Probe filesystem clock via temp file lstat so coarse timestamps never lag wall time.
        writeFile(tmp, "")
        let probe = lstat_entry(tmp)
        if probe.ok:
            cache.writtenSec = probe.mtimeSec
            cache.writtenNsec = probe.mtimeNsec
        else:
            let nowT = getTime()
            cache.writtenSec = nowT.toUnix()
            cache.writtenNsec = int32(nowT.nanosecond)
        writeFile(tmp, encode_sorted_statcache_bin(cache))
        moveFile(tmp, path)
    except CatchableError:
        if fileExists(tmp):
            try: removeFile(tmp)
            except CatchableError: discard

proc save_statcache*(repoDir: string, cache: var StatCache) =
    var sorted = to_sorted_statcache(cache)
    save_sorted_statcache(repoDir, sorted)
    cache.writtenSec = sorted.writtenSec
    cache.writtenNsec = sorted.writtenNsec
    cache.dirty = false

proc apply_statcache_deltas*(cache: SortedStatCache,
        deltas: openArray[StatCacheDelta]): SortedStatCache =
    result.writtenSec = cache.writtenSec
    result.writtenNsec = cache.writtenNsec
    if deltas.len == 0:
        result.entries = cache.entries
        return
    let ordered = sort_dedup_by_path(deltas)
    result.entries = newSeqOfCap[SortedStatEntry](cache.entries.len + ordered.len)
    var oi = 0
    var di = 0
    while oi < cache.entries.len and di < ordered.len:
        let c = cmp(cache.entries[oi].path, ordered[di].path)
        if c < 0:
            result.entries.add(cache.entries[oi])
            inc oi
        else:
            let d = ordered[di]
            if d.present and d.entry.hasOid:
                result.entries.add(SortedStatEntry(path: d.path, entry: d.entry))
            if c == 0: inc oi
            inc di
    while oi < cache.entries.len:
        result.entries.add(cache.entries[oi]); inc oi
    while di < ordered.len:
        let d = ordered[di]
        if d.present and d.entry.hasOid:
            result.entries.add(SortedStatEntry(path: d.path, entry: d.entry))
        inc di

proc apply_statcache_deltas_and_save*(repoDir: string, cache: SortedStatCache,
        deltas: openArray[StatCacheDelta], forceWrite: bool = false) =
    if deltas.len == 0 and not forceWrite:
        return
    var merged = apply_statcache_deltas(cache, deltas)
    save_sorted_statcache(repoDir, merged)

proc is_racy*(cache: StatCache, st: EntryStat): bool =
    is_racy_ts(cache.writtenSec, cache.writtenNsec, st)

proc stat_matches_raw*(cache: StatCache, key: string, st: EntryStat): tuple[
        hit: bool, oidRaw: array[32, uint8], modeByte: uint8] =
    if not st.ok or st.isDir or not cache.entries.hasKey(key) or is_racy(cache, st):
        return
    let e = cache.entries[key]
    if stat_entry_matches(e, st):
        return (true, e.oidRaw, e.modeByte)

proc stat_matches*(cache: StatCache, key: string, st: EntryStat): tuple[hit: bool, oid, mode: string] =
    let m = stat_matches_raw(cache, key, st)
    if not m.hit: (false, "", "") else: (true, raw32_to_hex(m.oidRaw), byte_to_mode(m.modeByte))

proc record_stat_from_raw*(cache: var StatCache, key: string, st: EntryStat,
        oidRaw: array[32, uint8], modeByte: uint8) =
    if not st.ok or st.isDir:
        return
    let next = make_statcache_entry_raw(oidRaw, modeByte, st)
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
    if hex_to_raw32(oid, oidRaw):
        record_stat_from_raw(cache, key, st, oidRaw, mode_to_byte(mode))

proc record_stat_raw*(cache: var StatCache, key, nativePath: string,
        oidRaw: array[32, uint8], modeByte: uint8) =
    record_stat_from_raw(cache, key, lstat_entry(nativePath), oidRaw, modeByte)

proc record_stat*(cache: var StatCache, key, nativePath, oid, mode: string) =
    record_stat_from(cache, key, lstat_entry(nativePath), oid, mode)

proc remove_stat*(cache: var StatCache, key: string) =
    if cache.entries.hasKey(key):
        cache.entries.del(key)
        cache.dirty = true

proc prune_statcache*(cache: var StatCache, keepKeys: HashSet[string]) =
    var stale: seq[string] = @[]
    for k in cache.entries.keys():
        if k notin keepKeys: stale.add(k)
    for k in stale:
        cache.entries.del(k)
        cache.dirty = true

proc cached_has_symlink_ancestor*(worktree, key: string,
        dirCache: var Table[string, bool]): bool =
    var rel = key.replace('\\', '/')
    if rel.startsWith("./"): rel = rel[2 .. ^1]
    if rel.len == 0 or rel == ".": return false
    let parts = rel.split('/')
    if parts.len <= 1: return false
    var prefix = ""
    var cur = worktree
    for i in 0 ..< parts.len - 1:
        let seg = parts[i]
        if seg.len == 0 or seg == ".": continue
        prefix = if prefix.len == 0: seg else: prefix & "/" & seg
        cur = cur / seg
        if dirCache.hasKey(prefix):
            if dirCache[prefix]: return true
        else:
            let isLink = symlinkExists(cur)
            dirCache[prefix] = isLink
            if isLink: return true
    false

proc resolve_worktree_oid*(cache: var StatCache, key, nativePath: string,
        stOpt: EntryStat = EntryStat()): tuple[oid, mode, error: string, hashed: bool] =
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
