import std/[algorithm, os, strutils, tables]

import jsony

import ../TYPEDEFS/[commitObj, indexObj]
import filehasher, indexcodec, objectcodec, repopath, serializeinteractions

const
    FrtMagic* = "FRT1"
    FrtMinRecordLen = 38      # kind(1) + oidRaw(32) + nameLen(4) + >=1 char
    TreeKindDir* = 'D'
    TreeKindFile* = 'F'
    TreeKindLink* = 'L'

type
    TreeEntry* = object
        kind*: char
        name*, oid*: string

    TreeLeaf* = object
        path*, oid*, mode*: string

    AppliedTreeLeaf* = object
        path*, action*: string
        prevFound*: bool
        prevOid*, prevMode*, newOid*, newMode*: string

    TreeWriteBatch* = object
        repoDir*, treesDir*: string
        compressOn*: bool
        ensuredShards*: set[uint8]
        pid*: int

    TreeDeltaNode = ref object
        leaves: Table[string, IndexEntry]
        subdirs: Table[string, TreeDeltaNode]

proc is_valid_tree_name*(name: string): bool {.gcsafe.} =
    if name.len == 0 or name == "." or name == ".." or is_reserved_vcs_segment(name):
        return false
    for ch in name:
        if ch == '\0' or ch == '/' or ch == '\\':
            return false
    true

proc entry_mode*(kind: char): string {.inline, gcsafe.} =
    if kind == TreeKindLink: modeSymlink else: modeRegular

proc entry_mode_byte*(kind: char): uint8 {.inline, gcsafe.} =
    if kind == TreeKindLink: ModeByteSymlink else: ModeByteRegular

proc mode_to_kind*(mode: string): char {.inline, gcsafe.} =
    if is_symlink_mode(mode): TreeKindLink else: TreeKindFile

proc split_repo_key*(key: string): seq[string] {.gcsafe.} =
    result = @[]
    var s = if '\\' in key: key.replace('\\', '/') else: key
    if s == "." or s == "./" or s.len == 0:
        return
    if s.startsWith("./"):
        s = s[2 .. ^1]
    for seg in s.split('/'):
        if seg.len == 0 or seg == ".":
            continue
        result.add(seg)

proc encode_sorted_tree(ordered: openArray[TreeEntry]): string {.gcsafe.} =
    result = newStringOfCap(8 + ordered.len * 48)
    result.add(FrtMagic)
    put_u32(result, uint32(ordered.len))
    for i, e in ordered:
        if e.kind notin {TreeKindDir, TreeKindFile, TreeKindLink}:
            raise newException(ValueError, "invalid tree entry kind")
        if not is_valid_tree_name(e.name):
            raise newException(ValueError, "invalid tree entry name: " & e.name)
        if i > 0 and cmp(ordered[i - 1].name, e.name) >= 0:
            raise newException(ValueError, "duplicate tree entry name: " & e.name)
        var raw32: array[32, uint8]
        if not hex_to_raw32(e.oid, raw32):
            raise newException(ValueError, "invalid tree entry oid: " & e.oid)
        put_u8(result, uint8(ord(e.kind)))
        put_raw32(result, raw32)
        put_str_u32(result, e.name)

proc encode_tree_node*(entries: openArray[TreeEntry]): string {.gcsafe.} =
    var ordered = newSeqOfCap[TreeEntry](entries.len)
    for e in entries:
        ordered.add(e)
    ordered.sort(proc(a, b: TreeEntry): int = cmp(a.name, b.name))
    encode_sorted_tree(ordered)

iterator iter_tree_raw(raw: string, outCount: var int): tuple[
        kind: char, oidRaw: array[32, uint8], name: string] =
    if raw.len < 8 or not has_magic4(raw, FrtMagic):
        raise newException(ValueError, "invalid tree object magic")
    var pos = 4
    let count = int(read_u32(raw, pos))
    if count < 0 or uint64(count) * uint64(FrtMinRecordLen) > uint64(raw.len - pos):
        raise newException(ValueError, "invalid tree entry count")
    outCount = count
    var prev = ""
    for i in 0 ..< count:
        let kind = chr(read_u8(raw, pos))
        if kind notin {TreeKindDir, TreeKindFile, TreeKindLink}:
            raise newException(ValueError, "invalid tree entry kind")
        let raw32 = read_raw32(raw, pos, "truncated tree entry oid")
        let name = read_str_u32(raw, pos)
        if not is_valid_tree_name(name):
            raise newException(ValueError, "invalid tree entry name: " & name)
        if i > 0 and cmp(prev, name) >= 0:
            raise newException(ValueError, "unsorted or duplicate tree entry: " & name)
        prev = name
        yield (kind, raw32, name)
    if pos != raw.len:
        raise newException(ValueError, "trailing bytes in tree object")

proc decode_tree_node*(raw: string): seq[TreeEntry] {.gcsafe.} =
    var count = 0
    for rec in iter_tree_raw(raw, count):
        if result.len == 0 and count > 0:
            result = newSeqOfCap[TreeEntry](count)
        result.add(TreeEntry(kind: rec.kind, name: rec.name, oid: raw32_to_hex(rec.oidRaw)))

proc empty_tree_raw*(): string {.gcsafe.} =
    encode_sorted_tree([])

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
        repoDir: dir, treesDir: dir / "trees",
        compressOn: compressOn, ensuredShards: {}, pid: getCurrentProcessId())

proc write_sorted_tree(batch: var TreeWriteBatch, ordered: openArray[TreeEntry]): string {.gcsafe.} =
    let raw = encode_sorted_tree(ordered)
    let oid = hash_contents_for_OID(raw)
    if has_sharded_in(batch.treesDir, oid):
        return oid
    ensure_shard_dir(batch.treesDir, oid, batch.ensuredShards)
    let dest = if oid.len >= 3: kind_sharded_path(batch.treesDir, oid)
               else: kind_legacy_path(batch.treesDir, oid)
    write_object_atomic(dest, encode_object(raw, batch.compressOn), batch.pid, 0, next_tmp_seq())
    oid

proc write_tree_node*(batch: var TreeWriteBatch, entries: openArray[TreeEntry]): string {.gcsafe.} =
    var ordered = newSeqOfCap[TreeEntry](entries.len)
    for e in entries:
        ordered.add(e)
    ordered.sort(proc(a, b: TreeEntry): int = cmp(a.name, b.name))
    write_sorted_tree(batch, ordered)

proc find_entry_idx(entries: seq[TreeEntry], name: string): int {.inline, gcsafe.} =
    find_sorted_index(entries, name, it.name)

proc insert_delta(root: TreeDeltaNode, segs: seq[string], entry: IndexEntry) {.gcsafe.} =
    var cur = root
    for i in 0 ..< segs.len - 1:
        let seg = segs[i]
        cur.subdirs.withValue(seg, child):
            cur = child[]
        do:
            let nextNode = TreeDeltaNode(
                leaves: initTable[string, IndexEntry](),
                subdirs: initTable[string, TreeDeltaNode]())
            cur.subdirs[seg] = nextNode
            cur = nextNode
    cur.leaves[segs[^1]] = entry

proc apply_delta(repoDir: string, batch: var TreeWriteBatch, baseTreeOid: string,
        delta: TreeDeltaNode, prefix: string, collectChanges: bool,
        outChanges: var seq[AppliedTreeLeaf]): tuple[oid, error: string] {.gcsafe.} =
    var baseEntries: seq[TreeEntry] = @[]
    if baseTreeOid.len > 0:
        try:
            baseEntries = load_tree_node(repoDir, baseTreeOid)
        except CatchableError as e:
            return ("", "failed to load tree " & baseTreeOid & ": " & e.msg)
    var cur = initTable[string, TreeEntry](max(16, baseEntries.len + delta.leaves.len + delta.subdirs.len))
    for e in baseEntries:
        cur[e.name] = e

    var leafNames = newSeqOfCap[string](delta.leaves.len)
    for name in delta.leaves.keys:
        leafNames.add(name)
    leafNames.sort()

    for name in leafNames:
        let entry = delta.leaves[name]
        if entry.action == actionDelete:
            var hadPrev = false
            var prevOid, prevMode = ""
            cur.withValue(name, existing):
                if existing[].kind != TreeKindDir:
                    hadPrev = true
                    prevOid = existing[].oid
                    prevMode = entry_mode(existing[].kind)
            if hadPrev:
                cur.del(name)
            if collectChanges:
                outChanges.add(AppliedTreeLeaf(path: join_repo_key(prefix, name),
                    action: actionDelete, prevFound: hadPrev, prevOid: prevOid,
                    prevMode: prevMode, newOid: "", newMode: ""))

    var subNames = newSeqOfCap[string](delta.subdirs.len)
    for name in delta.subdirs.keys:
        subNames.add(name)
    subNames.sort()
    for name in subNames:
        let childPrefix = join_repo_key(prefix, name)
        var subBase = ""
        cur.withValue(name, existing):
            if existing[].kind == TreeKindDir:
                subBase = existing[].oid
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

    for name in leafNames:
        let entry = delta.leaves[name]
        if entry.action != actionAdd:
            continue
        let childPrefix = join_repo_key(prefix, name)
        var hadPrev = false
        var prevOid, prevMode = ""
        cur.withValue(name, existing):
            if existing[].kind == TreeKindDir:
                return ("", "path conflicts with directory: " & childPrefix)
            hadPrev = true
            prevOid = existing[].oid
            prevMode = entry_mode(existing[].kind)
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
    nextEntries.sort(proc(a, b: TreeEntry): int = cmp(a.name, b.name))
    try:
        (write_sorted_tree(batch, nextEntries), "")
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
        return (write_sorted_tree(batch, []), "", changes)
    let dir = resolve_repo_dir(repoDir)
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
    let res = apply_delta(dir, batch, baseTreeOid, root, "", collectChanges, changes)
    if res.error.len > 0:
        return ("", res.error, @[])
    if res.oid.len == 0:
        return (write_sorted_tree(batch, []), "", changes)
    (res.oid, "", changes)

proc build_tree_from_v1_commit*(repoDir: string, batch: var TreeWriteBatch,
        c: COMMIT): tuple[oid, error: string] {.gcsafe.} =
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
    let dir = resolve_repo_dir(repoDir)
    var curTree = treeOid
    for i in 0 ..< segs.len:
        var entries: seq[TreeEntry]
        try:
            entries = load_tree_node(dir, curTree)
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
    let dir = resolve_repo_dir(repoDir)
    let segs = split_repo_key(dirKey)
    var curTree = treeOid
    for seg in segs:
        var entries: seq[TreeEntry]
        try:
            entries = load_tree_node(dir, curTree)
        except CatchableError:
            return (false, @[])
        let idx = find_entry_idx(entries, seg)
        if idx < 0 or entries[idx].kind != TreeKindDir:
            return (false, @[])
        curTree = entries[idx].oid
    try:
        (true, load_tree_node(dir, curTree))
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
    let unscoped = filters.len == 0
    for e in entries:
        let childKey = join_repo_key(prefix, e.name)
        if e.kind == TreeKindDir:
            if unscoped or filter_may_descend(filters, childKey):
                walk_tree_rec(repoDir, e.oid, childKey, filters, outLeaves)
        else:
            if unscoped or filter_matches(filters, childKey):
                outLeaves.add(TreeLeaf(path: childKey, oid: e.oid, mode: entry_mode(e.kind)))

proc walk_tree_entries*(repoDir, treeOid: string, filters: seq[string] = @[]): seq[TreeLeaf] {.gcsafe.} =
    result = @[]
    if treeOid.len == 0:
        return
    walk_tree_rec(resolve_repo_dir(repoDir), treeOid, "", filters, result)

proc walk_tree_raw_rec(repoDir, treeOid, prefix: string, outEntries: var seq[HeadTreeEntry]) {.gcsafe.} =
    if treeOid.len == 0:
        return
    let raw = read_sharded_kind(repoDir, "trees", treeOid)
    var count = 0
    for rec in iter_tree_raw(raw, count):
        let childKey = join_repo_key(prefix, rec.name)
        if rec.kind == TreeKindDir:
            walk_tree_raw_rec(repoDir, raw32_to_hex(rec.oidRaw), childKey, outEntries)
        else:
            outEntries.add(HeadTreeEntry(
                path: childKey, oidRaw: rec.oidRaw, modeByte: entry_mode_byte(rec.kind)))

proc walk_tree_entries_raw*(repoDir, treeOid: string): seq[HeadTreeEntry] {.gcsafe.} =
    result = @[]
    if treeOid.len == 0:
        return
    walk_tree_raw_rec(resolve_repo_dir(repoDir), treeOid, "", result)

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
                commitMessage: old.commitMessage, commitContent: old.commitContent,
                changes: old.changes, modes: initTable[string, string](), parents: @[]))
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
