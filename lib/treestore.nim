import std/[algorithm, strutils, tables]

import jsony

import ../TYPEDEFS/[commitObj, indexObj]
import filehasher, indexcodec, oidstore, repopath, serializeinteractions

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

proc append_frt_record*(buf: var string, kind: char, oidRaw: array[32, uint8], name: string) {.gcsafe.} =
    if kind notin {TreeKindDir, TreeKindFile, TreeKindLink}:
        raise newException(ValueError, "invalid tree entry kind")
    if not is_valid_tree_name(name):
        raise newException(ValueError, "invalid tree entry name: " & name)
    put_u8(buf, uint8(ord(kind)))
    put_raw32(buf, oidRaw)
    put_str_u32(buf, name)

proc encode_sorted_tree*(ordered: openArray[TreeEntry]): string {.gcsafe.} =
    result = newStringOfCap(8 + ordered.len * 48)
    result.add(FrtMagic)
    put_u32(result, uint32(ordered.len))
    for i, e in ordered:
        if i > 0 and cmp(ordered[i - 1].name, e.name) >= 0:
            raise newException(ValueError, "duplicate tree entry name: " & e.name)
        var raw32: array[32, uint8]
        if not hex_to_raw32(e.oid, raw32):
            raise newException(ValueError, "invalid tree entry oid: " & e.oid)
        append_frt_record(result, e.kind, raw32, e.name)

proc encode_tree_node*(entries: openArray[TreeEntry]): string {.gcsafe.} =
    var ordered = newSeqOfCap[TreeEntry](entries.len)
    for e in entries:
        ordered.add(e)
    ordered.sort(proc(a, b: TreeEntry): int = cmp(a.name, b.name))
    encode_sorted_tree(ordered)

iterator iter_tree_raw*(raw: string, outCount: var int): tuple[
        kind: char, oidRaw: array[32, uint8], name: string, recStart, recEnd: int] =
    if raw.len < 8 or not has_magic4(raw, FrtMagic):
        raise newException(ValueError, "invalid tree object magic")
    var pos = 4
    let count = int(read_u32(raw, pos))
    if count < 0 or uint64(count) * uint64(FrtMinRecordLen) > uint64(raw.len - pos):
        raise newException(ValueError, "invalid tree entry count")
    outCount = count
    var prev = ""
    for i in 0 ..< count:
        let recStart = pos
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
        yield (kind, raw32, name, recStart, pos)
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

proc has_tree_obj*(repoDir, treeOid: string): bool {.inline, gcsafe.} =
    has_tree(repoDir, treeOid)

proc load_tree_node*(repoDir, treeOid: string): seq[TreeEntry] {.gcsafe.} =
    if treeOid.len == 0:
        return @[]
    decode_tree_node(get_tree_raw(repoDir, treeOid))

proc find_entry_idx(entries: seq[TreeEntry], name: string): int {.inline, gcsafe.} =
    find_sorted_index(entries, name, it.name)

type LookupBag = ref object
    found: bool
    oid, mode: string

proc lookup_tree_entry*(repoDir, treeOid, key: string): tuple[found: bool, oid, mode: string] {.gcsafe.} =
    if not record_read_active():
        let bag = LookupBag()
        discard with_record_read(repoDir, proc() {.gcsafe.} =
            let got = lookup_tree_entry(repoDir, treeOid, key)
            bag.found = got.found
            bag.oid = got.oid
            bag.mode = got.mode)
        return (bag.found, bag.oid, bag.mode)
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

type DirBag = ref object
    found: bool
    entries: seq[TreeEntry]

proc list_tree_dir*(repoDir, treeOid, dirKey: string): tuple[found: bool, entries: seq[TreeEntry]] {.gcsafe.} =
    if not record_read_active():
        let bag = DirBag()
        discard with_record_read(repoDir, proc() {.gcsafe.} =
            let got = list_tree_dir(repoDir, treeOid, dirKey)
            bag.found = got.found
            bag.entries = got.entries)
        return (bag.found, bag.entries)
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

type LeafBag = ref object
    leaves: seq[TreeLeaf]

proc walk_tree_entries*(repoDir, treeOid: string, filters: seq[string] = @[]): seq[TreeLeaf] {.gcsafe.} =
    if not record_read_active():
        let bag = LeafBag()
        discard with_record_read(repoDir, proc() {.gcsafe.} =
            bag.leaves = walk_tree_entries(repoDir, treeOid, filters))
        return bag.leaves
    result = @[]
    if treeOid.len == 0:
        return
    walk_tree_rec(resolve_repo_dir(repoDir), treeOid, "", filters, result)

proc walk_tree_raw_rec(repoDir, treeOid, prefix: string, outEntries: var seq[HeadTreeEntry]) {.gcsafe.} =
    if treeOid.len == 0:
        return
    let raw = get_tree_raw(repoDir, treeOid)
    var count = 0
    for rec in iter_tree_raw(raw, count):
        let childKey = join_repo_key(prefix, rec.name)
        if rec.kind == TreeKindDir:
            walk_tree_raw_rec(repoDir, raw32_to_hex(rec.oidRaw), childKey, outEntries)
        else:
            outEntries.add(HeadTreeEntry(
                path: childKey, oidRaw: rec.oidRaw, modeByte: entry_mode_byte(rec.kind)))

type RawLeafBag = ref object
    entries: seq[HeadTreeEntry]

proc walk_tree_entries_raw*(repoDir, treeOid: string): seq[HeadTreeEntry] {.gcsafe.} =
    if not record_read_active():
        let bag = RawLeafBag()
        discard with_record_read(repoDir, proc() {.gcsafe.} =
            bag.entries = walk_tree_entries_raw(repoDir, treeOid))
        return bag.entries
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

proc parse_commit_text*(raw: string): tuple[ok: bool, commit: COMMIT] {.gcsafe.} =
    let text = raw.strip()
    if text.len == 0:
        return (false, COMMIT())
    try:
        if text[0] == '[':
            let old = text.fromJson(tuple[commitMessage: string, commitContent: Table[string, seq[string]], changes: Table[string, seq[string]]])
            return (true, COMMIT(
                commitMessage: old.commitMessage, commitContent: old.commitContent,
                changes: old.changes, modes: initTable[string, string](), parents: @[]))
        (true, text.fromJson(COMMIT))
    except CatchableError:
        (false, COMMIT())

proc load_commit_raw*(repoDir, oid: string): tuple[ok: bool, commit: COMMIT] {.gcsafe.} =
    if oid.len == 0:
        return (false, COMMIT())
    try:
        parse_commit_text(get_commit_raw(repoDir, oid))
    except CatchableError:
        (false, COMMIT())

proc load_head_commit_raw*(repoDir: string): tuple[ok: bool, oid: string, commit: COMMIT] {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let headOid = current_commit_oid(dir)
    if headOid.len == 0:
        return (false, "", COMMIT())
    let loaded = load_commit_raw(dir, headOid)
    (loaded.ok, headOid, loaded.commit)

import treeapply
export treeapply
