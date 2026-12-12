import std/[algorithm, os, strutils, tables]

import jsony

import ../TYPEDEFS/[commitObj, indexObj]
import filehasher, indexcodec, objectcodec, repopath, serializeinteractions

const
    FrtMagic* = "FRT1"
    TreeKindDir* = 'D'
    TreeKindFile* = 'F'
    TreeKindLink* = 'L'

type
    TreeEntry* = object
        kind*: char
        name*: string
        oid*: string

    TreeLeaf* = object
        path*: string
        oid*: string
        mode*: string

    AppliedTreeLeaf* = object
        path*, action*: string
        prevFound*: bool
        prevOid*, prevMode*: string
        newOid*, newMode*: string

    TreeWriteBatch* = object
        repoDir*: string
        treesDir*: string
        compressOn*: bool
        ensuredShards*: set[uint8]
        pid*: int
        seqNo*: int

    TreeDeltaNode = ref object
        leaves: Table[string, IndexEntry]
        subdirs: Table[string, TreeDeltaNode]

proc is_valid_tree_name*(name: string): bool {.gcsafe.} =
    if name.len == 0 or name == "." or name == ".." or name == ".Forrest" or name == ".git":
        return false
    for ch in name:
        if ch == '\0' or ch == '/' or ch == '\\':
            return false
    true

proc entry_mode*(kind: char): string {.inline, gcsafe.} =
    if kind == TreeKindLink: modeSymlink else: modeRegular

proc mode_to_kind*(mode: string): char {.inline, gcsafe.} =
    if is_symlink_mode(mode): TreeKindLink else: TreeKindFile

proc split_repo_key*(key: string): seq[string] {.gcsafe.} =
    result = @[]
    var s = key.replace('\\', '/')
    if s == "." or s == "./" or s.len == 0:
        return
    if s.startsWith("./"):
        s = s[2 .. ^1]
    for seg in s.split('/'):
        if seg.len == 0 or seg == ".":
            continue
        result.add(seg)

proc join_key(prefix, name: string): string {.inline, gcsafe.} =
    if prefix.len == 0: "./" & name else: prefix & "/" & name

proc encode_tree_node*(entries: openArray[TreeEntry]): string {.gcsafe.} =
    var ordered = newSeqOfCap[TreeEntry](entries.len)
    for e in entries:
        ordered.add(e)
    ordered.sort(proc(a, b: TreeEntry): int = cmp(a.name, b.name))
    result = newStringOfCap(8 + ordered.len * 48)
    result.add(FrtMagic)
    put_u32(result, uint32(ordered.len))
    var prev = ""
    for i, e in ordered:
        if e.kind notin {TreeKindDir, TreeKindFile, TreeKindLink}:
            raise newException(ValueError, "invalid tree entry kind")
        if not is_valid_tree_name(e.name):
            raise newException(ValueError, "invalid tree entry name: " & e.name)
        if i > 0 and e.name == prev:
            raise newException(ValueError, "duplicate tree entry name: " & e.name)
        prev = e.name
        var raw32: array[32, uint8]
        if not hex_to_raw32(e.oid, raw32):
            raise newException(ValueError, "invalid tree entry oid: " & e.oid)
        put_u8(result, uint8(ord(e.kind)))
        for b in raw32:
            result.add(chr(b))
        put_str_u32(result, e.name)

proc decode_tree_node*(raw: string): seq[TreeEntry] {.gcsafe.} =
    if raw.len < 8 or raw[0 .. 3] != FrtMagic:
        raise newException(ValueError, "invalid tree object magic")
    var pos = 4
    let count = int(read_u32(raw, pos))
    if count < 0:
        raise newException(ValueError, "invalid tree entry count")
    result = newSeqOfCap[TreeEntry](count)
    var prev = ""
    for i in 0 ..< count:
        let kindByte = read_u8(raw, pos)
        let kind = chr(kindByte)
        if kind notin {TreeKindDir, TreeKindFile, TreeKindLink}:
            raise newException(ValueError, "invalid tree entry kind")
        if pos + 32 > raw.len:
            raise newException(ValueError, "truncated tree entry oid")
        var raw32: array[32, uint8]
        for j in 0 ..< 32:
            raw32[j] = uint8(raw[pos + j])
        pos += 32
        let oid = raw32_to_hex(raw32)
        let name = read_str_u32(raw, pos)
        if not is_valid_tree_name(name):
            raise newException(ValueError, "invalid tree entry name: " & name)
        if i > 0 and cmp(prev, name) >= 0:
            raise newException(ValueError, "unsorted or duplicate tree entry: " & name)
        prev = name
        result.add(TreeEntry(kind: kind, name: name, oid: oid))
    if pos != raw.len:
        raise newException(ValueError, "trailing bytes in tree object")

proc empty_tree_raw*(): string {.gcsafe.} =
    encode_tree_node(@[])

proc empty_tree_oid*(): string {.gcsafe.} =
    hash_contents_for_OID(empty_tree_raw())

proc has_tree_obj*(repoDir, treeOid: string): bool {.gcsafe.} =
    has_sharded_kind(resolve_repo_dir(repoDir), "trees", treeOid)

proc load_tree_node*(repoDir, treeOid: string): seq[TreeEntry] {.gcsafe.} =
    if treeOid.len == 0:
        return @[]
    decode_tree_node(read_sharded_kind(resolve_repo_dir(repoDir), "trees", treeOid))

proc init_tree_write_batch*(repoDir: string, compressOn: bool = true): TreeWriteBatch {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    TreeWriteBatch(
        repoDir: dir,
        treesDir: dir / "trees",
        compressOn: compressOn,
        ensuredShards: {},
        pid: getCurrentProcessId(),
        seqNo: 0)

proc ensure_tree_shard(batch: var TreeWriteBatch, oid: string) {.gcsafe.} =
    let sb = oid_shard_byte(oid)
    if sb >= 0:
        let b = uint8(sb)
        if b notin batch.ensuredShards:
            createDir(batch.treesDir / oid[0 .. 1])
            batch.ensuredShards.incl(b)
    else:
        createDir(batch.treesDir)

proc write_tree_node*(batch: var TreeWriteBatch, entries: openArray[TreeEntry]): string {.gcsafe.} =
    let raw = encode_tree_node(entries)
    let oid = hash_contents_for_OID(raw)
    if has_sharded_in(batch.treesDir, oid):
        return oid
    ensure_tree_shard(batch, oid)
    inc batch.seqNo
    let dest = if oid.len >= 3: kind_sharded_path(batch.treesDir, oid)
               else: kind_legacy_path(batch.treesDir, oid)
    write_object_atomic(dest, encode_object(raw, batch.compressOn),
        batch.pid, 0, next_tmp_seq())
    oid

proc find_entry_idx(entries: seq[TreeEntry], name: string): int {.gcsafe.} =
    var lo = 0
    var hi = entries.len - 1
    while lo <= hi:
        let mid = (lo + hi) shr 1
        let c = cmp(entries[mid].name, name)
        if c == 0:
            return mid
        elif c < 0:
            lo = mid + 1
        else:
            hi = mid - 1
    -1

proc insert_delta(root: TreeDeltaNode, segs: seq[string], entry: IndexEntry) {.gcsafe.} =
    var cur = root
    for i in 0 ..< segs.len - 1:
        let seg = segs[i]
        if not cur.subdirs.hasKey(seg):
            cur.subdirs[seg] = TreeDeltaNode(
                leaves: initTable[string, IndexEntry](),
                subdirs: initTable[string, TreeDeltaNode]())
        cur = cur.subdirs[seg]
    cur.leaves[segs[^1]] = entry

proc apply_delta(repoDir: string, batch: var TreeWriteBatch, baseTreeOid: string,
        delta: TreeDeltaNode, prefix: string, collectChanges: bool,
        outChanges: var seq[AppliedTreeLeaf]): tuple[oid, error: string] {.gcsafe.} =
    var cur = initTable[string, TreeEntry]()
    if baseTreeOid.len > 0:
        try:
            for e in load_tree_node(repoDir, baseTreeOid):
                cur[e.name] = e
        except CatchableError as e:
            return ("", "failed to load tree " & baseTreeOid & ": " & e.msg)

    var leafNames = newSeqOfCap[string](delta.leaves.len)
    for name in delta.leaves.keys:
        leafNames.add(name)
    leafNames.sort()

    # Step A: remove deleted leaf entries before processing subdirs/adds
    for name in leafNames:
        let entry = delta.leaves[name]
        if entry.action == actionDelete:
            let hadPrev = cur.hasKey(name) and cur[name].kind != TreeKindDir
            let prevOid = if hadPrev: cur[name].oid else: ""
            let prevMode = if hadPrev: entry_mode(cur[name].kind) else: ""
            if hadPrev:
                cur.del(name)
            if collectChanges:
                outChanges.add(AppliedTreeLeaf(path: join_key(prefix, name),
                    action: actionDelete, prevFound: hadPrev, prevOid: prevOid,
                    prevMode: prevMode, newOid: "", newMode: ""))

    # Step B: recursively update touched subdirectories
    var subNames = newSeqOfCap[string](delta.subdirs.len)
    for name in delta.subdirs.keys:
        subNames.add(name)
    subNames.sort()
    for name in subNames:
        let childPrefix = join_key(prefix, name)
        let subBase = if cur.hasKey(name) and cur[name].kind == TreeKindDir: cur[name].oid else: ""
        let subRes = apply_delta(repoDir, batch, subBase, delta.subdirs[name],
            childPrefix, collectChanges, outChanges)
        if subRes.error.len > 0:
            return ("", subRes.error)
        if subRes.oid.len == 0:
            if cur.hasKey(name) and cur[name].kind == TreeKindDir:
                cur.del(name)
        else:
            if delta.leaves.hasKey(name) and delta.leaves[name].action == actionAdd:
                return ("", "path conflicts with directory: " & childPrefix)
            if cur.hasKey(name) and cur[name].kind != TreeKindDir:
                return ("", "path conflicts with file ancestor: " & childPrefix)
            cur[name] = TreeEntry(kind: TreeKindDir, name: name, oid: subRes.oid)

    # Step C: insert added/updated leaf entries
    for name in leafNames:
        let entry = delta.leaves[name]
        if entry.action != actionAdd:
            continue
        let childPrefix = join_key(prefix, name)
        if cur.hasKey(name) and cur[name].kind == TreeKindDir:
            return ("", "path conflicts with directory: " & childPrefix)
        let hadPrev = cur.hasKey(name) and cur[name].kind != TreeKindDir
        let prevOid = if hadPrev: cur[name].oid else: ""
        let prevMode = if hadPrev: entry_mode(cur[name].kind) else: ""
        let newMode = normalize_mode(entry.mode)
        cur[name] = TreeEntry(kind: mode_to_kind(newMode), name: name, oid: entry.oid)
        if collectChanges:
            outChanges.add(AppliedTreeLeaf(path: childPrefix, action: actionAdd,
                prevFound: hadPrev, prevOid: prevOid, prevMode: prevMode,
                newOid: entry.oid, newMode: newMode))

    if cur.len == 0:
        return ("", "")

    var nextEntries = newSeqOfCap[TreeEntry](cur.len)
    for e in cur.values:
        nextEntries.add(e)
    try:
        (write_tree_node(batch, nextEntries), "")
    except CatchableError as e:
        ("", e.msg)

proc apply_index_to_tree*(repoDir: string, batch: var TreeWriteBatch,
        baseTreeOid: string, index: Table[string, IndexEntry],
        collectChanges: bool = true): tuple[oid, error: string, changes: seq[AppliedTreeLeaf]] {.gcsafe.} =
    ## Applies staged additions and deletions to `baseTreeOid` in O(|index| * depth),
    ## returning each leaf's previous `(found, oid, mode)` directly from loaded tree nodes.
    var changes: seq[AppliedTreeLeaf] = @[]
    if index.len == 0:
        if baseTreeOid.len > 0:
            return (baseTreeOid, "", changes)
        return (write_tree_node(batch, @[]), "", changes)
    let root = TreeDeltaNode(
        leaves: initTable[string, IndexEntry](),
        subdirs: initTable[string, TreeDeltaNode]())
    for rawPath, entry in index.pairs:
        let segs = split_repo_key(rawPath)
        if segs.len == 0:
            return ("", "path is invalid: " & rawPath, @[])
        for seg in segs:
            if not is_valid_tree_name(seg):
                return ("", "path is invalid: " & rawPath, @[])
        insert_delta(root, segs, entry)
    if collectChanges:
        changes = newSeqOfCap[AppliedTreeLeaf](index.len)
    let res = apply_delta(repoDir, batch, baseTreeOid, root, "", collectChanges, changes)
    if res.error.len > 0:
        return ("", res.error, @[])
    if res.oid.len == 0:
        return (write_tree_node(batch, @[]), "", changes)
    (res.oid, "", changes)

proc build_tree_from_v1_commit*(repoDir: string, batch: var TreeWriteBatch,
        c: COMMIT): tuple[oid, error: string] {.gcsafe.} =
    ## Materializes a Merkle tree for a legacy v1 commit (used when committing v2 on a v1 parent).
    if c.treeOid.len > 0:
        return (c.treeOid, "")
    var idx = initTable[string, IndexEntry](max(16, c.commitContent.len))
    for path, hist in c.commitContent.pairs:
        if hist.len > 0:
            idx[path] = IndexEntry(action: actionAdd, oid: hist[^1], mode: commit_mode_of(c, path))
    let res = apply_index_to_tree(repoDir, batch, "", idx, collectChanges = false)
    (res.oid, res.error)

proc lookup_tree_entry*(repoDir, treeOid, key: string): tuple[found: bool, oid, mode: string] {.gcsafe.} =
    if treeOid.len == 0:
        return (false, "", "")
    let segs = split_repo_key(key)
    if segs.len == 0:
        return (false, "", "")
    var curTree = treeOid
    for i in 0 ..< segs.len:
        var entries: seq[TreeEntry]
        try:
            entries = load_tree_node(repoDir, curTree)
        except CatchableError:
            return (false, "", "")
        let idx = find_entry_idx(entries, segs[i])
        if idx < 0:
            return (false, "", "")
        let e = entries[idx]
        if i == segs.len - 1:
            if e.kind == TreeKindDir:
                return (false, "", "")
            return (true, e.oid, entry_mode(e.kind))
        if e.kind != TreeKindDir:
            return (false, "", "")
        curTree = e.oid
    (false, "", "")

proc lookup_commit_entry*(repoDir: string, c: COMMIT, key: string): tuple[found: bool, oid, mode: string] {.gcsafe.} =
    if c.treeOid.len > 0:
        return lookup_tree_entry(repoDir, c.treeOid, key)
    if c.commitContent.hasKey(key) and c.commitContent[key].len > 0:
        return (true, c.commitContent[key][^1], commit_mode_of(c, key))
    (false, "", "")

proc list_tree_dir*(repoDir, treeOid, dirKey: string): tuple[found: bool, entries: seq[TreeEntry]] {.gcsafe.} =
    if treeOid.len == 0:
        return (false, @[])
    let segs = split_repo_key(dirKey)
    var curTree = treeOid
    for seg in segs:
        var entries: seq[TreeEntry]
        try:
            entries = load_tree_node(repoDir, curTree)
        except CatchableError:
            return (false, @[])
        let idx = find_entry_idx(entries, seg)
        if idx < 0 or entries[idx].kind != TreeKindDir:
            return (false, @[])
        curTree = entries[idx].oid
    try:
        (true, load_tree_node(repoDir, curTree))
    except CatchableError:
        (false, @[])

proc list_commit_dir*(repoDir: string, c: COMMIT, dirKey: string): tuple[found: bool, entries: seq[TreeEntry]] {.gcsafe.} =
    if c.treeOid.len > 0:
        return list_tree_dir(repoDir, c.treeOid, dirKey)
    let segs = split_repo_key(dirKey)
    let dirPrefix = if segs.len > 0: segs.join("/") & "/" else: ""
    var seen = initTable[string, TreeEntry]()
    for k, hist in c.commitContent.pairs:
        if hist.len == 0:
            continue
        let rel = if k.startsWith("./"): k[2 .. ^1] else: k
        var sub = rel
        if dirPrefix.len > 0:
            if not rel.startsWith(dirPrefix):
                continue
            sub = rel[dirPrefix.len .. ^1]
        if sub.len == 0:
            continue
        let slash = sub.find('/')
        if slash >= 0:
            let dName = sub[0 ..< slash]
            if not seen.hasKey(dName):
                seen[dName] = TreeEntry(kind: TreeKindDir, name: dName, oid: "")
        else:
            seen[sub] = TreeEntry(kind: mode_to_kind(commit_mode_of(c, k)), name: sub, oid: hist[^1])
    if segs.len > 0 and seen.len == 0:
        return (false, @[])
    result.found = true
    for e in seen.values:
        result.entries.add(e)
    result.entries.sort(proc(a, b: TreeEntry): int = cmp(a.name, b.name))

proc filter_matches*(filters: seq[string], pathKey: string): bool {.gcsafe.} =
    if filters.len == 0:
        return true
    for fk in filters:
        if path_is_under(fk, pathKey):
            return true
    false

proc filter_may_descend*(filters: seq[string], dirKey: string): bool {.gcsafe.} =
    if filters.len == 0:
        return true
    for fk in filters:
        if path_is_under(fk, dirKey) or path_is_under(dirKey, fk):
            return true
    false

proc walk_tree_rec(repoDir, treeOid, prefix: string, filters: seq[string],
        outLeaves: var seq[TreeLeaf]) {.gcsafe.} =
    if treeOid.len == 0:
        return
    let entries = load_tree_node(repoDir, treeOid)
    for e in entries:
        let childKey = join_key(prefix, e.name)
        if e.kind == TreeKindDir:
            if filter_may_descend(filters, childKey):
                walk_tree_rec(repoDir, e.oid, childKey, filters, outLeaves)
        else:
            if filter_matches(filters, childKey):
                outLeaves.add(TreeLeaf(path: childKey, oid: e.oid, mode: entry_mode(e.kind)))

proc walk_tree_entries*(repoDir, treeOid: string, filters: seq[string] = @[]): seq[TreeLeaf] {.gcsafe.} =
    result = @[]
    if treeOid.len == 0:
        return
    walk_tree_rec(repoDir, treeOid, "", filters, result)

proc walk_commit_entries*(repoDir: string, c: COMMIT, filters: seq[string] = @[]): seq[TreeLeaf] {.gcsafe.} =
    if c.treeOid.len > 0:
        return walk_tree_entries(repoDir, c.treeOid, filters)
    result = @[]
    var keys = newSeqOfCap[string](c.commitContent.len)
    for k, hist in c.commitContent.pairs:
        if hist.len > 0 and filter_matches(filters, k):
            keys.add(k)
    keys.sort()
    for k in keys:
        result.add(TreeLeaf(path: k, oid: c.commitContent[k][^1], mode: commit_mode_of(c, k)))

proc commit_tips_and_modes*(repoDir: string, c: COMMIT,
        filters: seq[string] = @[]): tuple[tips, modes: Table[string, string]] {.gcsafe.} =
    let leaves = walk_commit_entries(repoDir, c, filters)
    result.tips = initTable[string, string](max(16, leaves.len))
    result.modes = initTable[string, string]()
    for leaf in leaves:
        result.tips[leaf.path] = leaf.oid
        if is_symlink_mode(leaf.mode):
            result.modes[leaf.path] = modeSymlink

proc load_commit_raw*(repoDir, oid: string): tuple[ok: bool, commit: COMMIT] {.gcsafe.} =
    if oid.len == 0:
        return (false, COMMIT())
    try:
        let raw = read_sharded_kind(resolve_repo_dir(repoDir), "commits", oid).strip()
        if raw.len == 0:
            return (false, COMMIT())
        if raw[0] == '[':
            let old = raw.fromJson(tuple[commitMessage: string, commitContent: Table[string, seq[string]], changes: Table[string, seq[string]]])
            return (true, COMMIT(
                commitMessage: old.commitMessage,
                commitContent: old.commitContent,
                changes: old.changes,
                modes: initTable[string, string](),
                parents: @[]))
        (true, raw.fromJson(COMMIT))
    except CatchableError:
        (false, COMMIT())

proc load_head_commit_raw*(repoDir: string): tuple[ok: bool, oid: string, commit: COMMIT] {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let headOid = current_commit_oid(dir)
    if headOid.len == 0:
        return (false, "", COMMIT())
    let loaded = load_commit_raw(dir, headOid)
    (loaded.ok, headOid, loaded.commit)
