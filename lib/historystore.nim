import std/[algorithm, os, sets, strutils, tables]

import jsony

import ../TYPEDEFS/[commitObj, indexObj]
import filehasher, indexcodec, repopath, serializeinteractions, treestore

type
    HistoryShard* = object
        path*: string
        oids*: seq[string]
        modes*: seq[string]

proc history_shard_oid*(pathKey: string): string {.gcsafe.} =
    hash_contents_for_OID("path:" & pathKey)

proc history_shard_path*(repoDir, pathKey: string): string {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let h = history_shard_oid(pathKey)
    dir / "histories" / h[0 .. 1] / h[2 .. ^1]

proc read_history_shard*(repoDir, pathKey: string): tuple[found: bool, shard: HistoryShard] {.gcsafe.} =
    let p = history_shard_path(repoDir, pathKey)
    if not fileExists(p):
        return (false, HistoryShard())
    try:
        let raw = readFile(p).strip()
        if raw.len == 0:
            return (false, HistoryShard())
        let parsed = raw.fromJson(HistoryShard)
        if parsed.path.len > 0 and parsed.path != pathKey:
            return (false, HistoryShard())
        (true, parsed)
    except CatchableError:
        (false, HistoryShard())

proc write_history_shard*(repoDir, pathKey: string, oids: seq[string],
        modes: seq[string] = @[]) {.gcsafe.} =
    let p = history_shard_path(repoDir, pathKey)
    let rec = HistoryShard(path: pathKey, oids: oids, modes: modes)
    write_file_atomic(p, rec.toJson() & "\n")

proc legacy_forrest_path(repoDir: string): string {.gcsafe.} =
    resolve_repo_dir(repoDir) / "serialized" / "Forrest.json"

proc has_any_history_source*(repoDir: string): bool {.gcsafe.} =
    ## True when either legacy `serialized/Forrest.json` or at least one file under
    ## `.Forrest/histories/` exists, stopping on the first entry found.
    let dir = resolve_repo_dir(repoDir)
    if fileExists(legacy_forrest_path(dir)):
        return true
    let histDir = dir / "histories"
    if not dirExists(histDir):
        return false
    for kind, path in walkDir(histDir):
        if kind == pcFile:
            return true
        if kind == pcDir:
            for subKind, _ in walkDir(path):
                if subKind == pcFile:
                    return true
    false

proc legacy_path_history(repoDir, pathKey: string): seq[string] {.gcsafe.} =
    let p = legacy_forrest_path(repoDir)
    if not fileExists(p):
        return @[]
    let m = return_forrest_as_table(repoDir)
    if m.hasKey(pathKey):
        return m[pathKey]
    @[]

proc get_path_history*(repoDir, pathKey: string, tipOid: string = ""): seq[string] {.gcsafe.} =
    ## Reads ordered OID history for `pathKey` from `.Forrest/histories/`, falling back
    ## to legacy `serialized/Forrest.json`, then `tipOid` or `HEAD`'s Merkle tree (lazy 1-rev).
    let dir = resolve_repo_dir(repoDir)
    let sh = read_history_shard(dir, pathKey)
    if sh.found and sh.shard.oids.len > 0:
        return sh.shard.oids
    let legacy = legacy_path_history(dir, pathKey)
    if legacy.len > 0:
        return legacy
    if tipOid.len > 0:
        return @[tipOid]
    let head = load_head_commit_raw(dir)
    if head.ok:
        let found = lookup_commit_entry(dir, head.commit, pathKey)
        if found.found and found.oid.len > 0:
            return @[found.oid]
    @[]

proc get_path_history_at_commit*(repoDir: string, c: COMMIT, pathKey,
        tipOid: string): seq[string] {.gcsafe.} =
    ## Returns the OID history for `pathKey` up to `tipOid` at commit `c` so viewing an
    ## older ref never leaks future revisions from `HEAD`.
    let dir = resolve_repo_dir(repoDir)
    var hist: seq[string] = @[]
    if c.treeOid.len == 0 and c.commitContent.hasKey(pathKey) and c.commitContent[pathKey].len > 0:
        hist = c.commitContent[pathKey]
    else:
        let sh = read_history_shard(dir, pathKey)
        if sh.found and sh.shard.oids.len > 0:
            hist = sh.shard.oids
        else:
            let legacy = legacy_path_history(dir, pathKey)
            if legacy.len > 0:
                hist = legacy
    if tipOid.len == 0:
        return hist
    if hist.len == 0:
        return @[tipOid]
    var lastIdx = -1
    for i in countdown(hist.high, 0):
        if hist[i] == tipOid:
            lastIdx = i
            break
    if lastIdx >= 0:
        return hist[0 .. lastIdx]
    @[tipOid]

proc get_path_history_len*(repoDir, pathKey, tipOid: string): int {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let sh = read_history_shard(dir, pathKey)
    if sh.found and sh.shard.oids.len > 0:
        return sh.shard.oids.len
    if fileExists(legacy_forrest_path(dir)):
        let legacy = legacy_path_history(dir, pathKey)
        if legacy.len > 0:
            return legacy.len
    if tipOid.len > 0: 1 else: 0

proc append_path_history*(repoDir, pathKey, newOid: string, newMode: string = modeRegular,
        prevOid: string = "", prevMode: string = modeRegular,
        forceWrite: bool = false) {.gcsafe.} =
    ## Lazily materializes `.Forrest/histories/<aa>/<62-hex>` when a path reaches 2+
    ## revisions, already has a shard/legacy entry, or `forceWrite` is true.
    if newOid.len == 0:
        return
    let dir = resolve_repo_dir(repoDir)
    let normNewMode = normalize_mode(newMode)
    let sh = read_history_shard(dir, pathKey)
    if sh.found and sh.shard.oids.len > 0:
        var oids = sh.shard.oids
        var modes = sh.shard.modes
        if oids[^1] != newOid:
            oids.add(newOid)
            if modes.len == oids.len - 1:
                modes.add(normNewMode)
            write_history_shard(dir, pathKey, oids, modes)
        return
    let legacy = legacy_path_history(dir, pathKey)
    if legacy.len > 0:
        var oids = legacy
        if oids[^1] != newOid:
            oids.add(newOid)
        write_history_shard(dir, pathKey, oids)
        return
    if prevOid.len > 0 and prevOid != newOid:
        write_history_shard(dir, pathKey, @[prevOid, newOid],
            @[normalize_mode(prevMode), normNewMode])
        return
    if forceWrite:
        write_history_shard(dir, pathKey, @[newOid], @[normNewMode])

proc preserve_deleted_history*(repoDir, pathKey, prevOid: string,
        prevMode: string = modeRegular) {.gcsafe.} =
    ## Materializes a shard for a deleted path so `show_oid_history` / `roll_back_file`
    ## retain its prior OID after it leaves `HEAD`'s Merkle tree.
    if prevOid.len == 0:
        return
    let dir = resolve_repo_dir(repoDir)
    let sh = read_history_shard(dir, pathKey)
    if sh.found and sh.shard.oids.len > 0:
        return
    let legacy = legacy_path_history(dir, pathKey)
    if legacy.len > 0:
        write_history_shard(dir, pathKey, legacy)
        return
    write_history_shard(dir, pathKey, @[prevOid], @[normalize_mode(prevMode)])

proc copy_path_history*(repoDir, srcKey, dstKey, newOid: string,
        newMode: string = modeRegular, srcTipOid: string = "") {.gcsafe.} =
    ## Copies `srcKey`'s OID history chain to `dstKey` (used by `Forrest mv`).
    let dir = resolve_repo_dir(repoDir)
    var chain = get_path_history(dir, srcKey, srcTipOid)
    if newOid.len > 0 and (chain.len == 0 or chain[^1] != newOid):
        chain.add(newOid)
    if chain.len > 0:
        write_history_shard(dir, dstKey, chain)

proc merge_v1_histories_to_shards*(repoDir: string,
        snapshot: Table[string, seq[string]]) {.gcsafe.} =
    ## Persists multi-revision v1 `commitContent` histories into sharded history files.
    let dir = resolve_repo_dir(repoDir)
    for path, hist in snapshot.pairs:
        if hist.len == 0:
            continue
        let sh = read_history_shard(dir, path)
        if sh.found and sh.shard.oids.len > 0:
            var cur = sh.shard.oids
            var changed = false
            for oid in hist:
                if oid.len > 0 and oid notin cur:
                    cur.add(oid)
                    changed = true
            if changed:
                write_history_shard(dir, path, cur)
        elif hist.len > 1:
            write_history_shard(dir, path, hist)

proc update_deleted_incremental*(repoDir: string, addedPaths,
        deletedPaths: openArray[string]) {.gcsafe.} =
    ## Incrementally updates `serialized/deleted.json` for changed paths without
    ## scanning the entire tracked tree.
    if addedPaths.len == 0 and deletedPaths.len == 0:
        return
    let dir = resolve_repo_dir(repoDir)
    var delSet = toHashSet(return_deleted(dir))
    var changed = false
    for p in addedPaths:
        if p in delSet:
            delSet.excl(p)
            changed = true
    for p in deletedPaths:
        if p notin delSet:
            delSet.incl(p)
            changed = true
    if not changed:
        return
    var ordered = newSeqOfCap[string](delSet.len)
    for p in delSet:
        ordered.add(p)
    ordered.sort()
    serialize_and_write_deleted(ordered, dir)

proc resolve_history_key*(repoDir, rawInput: string): string {.gcsafe.} =
    ## Normalizes a user path for `show_oid_history` / `roll_back_file`, checking
    ## worktree-relative normalization first and falling back to legacy `Forrest.json`.
    let dir = resolve_repo_dir(repoDir)
    let root = worktree_root(dir)
    let classed = classify_repo_path(rawInput, root)
    if classed.kind == pathOk and classed.key != ".":
        let candidate = classed.key
        if read_history_shard(dir, candidate).found:
            return candidate
        let head = load_head_commit_raw(dir)
        if head.ok and lookup_commit_entry(dir, head.commit, candidate).found:
            return candidate
        if fileExists(legacy_forrest_path(dir)):
            let objMap = return_forrest_as_table(dir)
            if objMap.hasKey(candidate):
                return candidate
            var keys = newSeqOfCap[string](objMap.len)
            for k in objMap.keys():
                keys.add(k)
            return resolve_repo_path(keys, rawInput, root)
        return candidate
    let bare = normalize_bare_repo_path(rawInput)
    if bare.kind == pathOk and bare.key != ".":
        return bare.key
    rawInput
