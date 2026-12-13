## Read side of the LMDB HEAD cache. A hit requires the meta root in the same transaction.

import std/algorithm

import binio, headcodec, lmdbscan, lmdbstore, lmdbtxn, oidstore, repopath, treestore

const
    lkNone = 0
    lkHit* = 1
    lkMiss* = 2
    lkIo* = 3

type
    ProbeBox = ref object
        kind: int
        tree: HeadTree
        err: string

    ScanBox = ref object
        entries: seq[HeadTreeEntry]
        prev: string

var
    scanMax {.threadvar.}: int
    scanBox {.threadvar.}: ScanBox
    probeOid {.threadvar.}: string
    probeScan {.threadvar.}: bool
    probeBox {.threadvar.}: ProbeBox
    lookPath {.threadvar.}: string
    lookHit {.threadvar.}: bool
    lookEntry {.threadvar.}: HeadTreeEntry

proc build_headtree_from_tree*(repoDir, treeOid: string): HeadTree {.gcsafe.} =
    var rootRaw: array[32, uint8]
    if not hex_to_raw32(treeOid, rootRaw):
        return HeadTree()
    var entries = walk_tree_entries_raw(repoDir, treeOid)
    entries.sort(proc(a, b: HeadTreeEntry): int = cmp(a.path, b.path))
    HeadTree(rootOid: rootRaw, hasRoot: true, entries: entries)

proc open_storage*(repoDir: string): tuple[dir, err: string] {.gcsafe.} =
    result.dir = resolve_repo_dir(repoDir)
    if lookup_env(result.dir) == nil:
        result.err = repo_support_error(result.dir)

proc read_root*(view: LmdbView): tuple[found: bool, raw: array[32, uint8], err: string] {.gcsafe.} =
    let got = view_fetch(view, dbMeta, HeadRootKey)
    if got.err.len > 0:
        return (false, default(array[32, uint8]), got.err)
    if not got.found:
        return
    if got.val.len != 32:
        return (false, default(array[32, uint8]), HeadRootMismatch)
    copyMem(addr result.raw[0], unsafeAddr got.val[0], 32)
    result.found = true

proc take_head_row(key, val: string): string {.gcsafe.} =
    if scanBox == nil:
        return "corrupt head row"
    var batch: seq[HeadTreeEntry] = @[]
    if val.len == InlineLen:
        if key.len == 0 or key.len >= scanMax:
            return "corrupt head row"
        let one = decode_head_inline(key, val)
        if one.err.len > 0:
            return one.err
        batch.add(one.entry)
    else:
        if key.len != scanMax:
            return "corrupt head row"
        let group = decode_head_group(val, key)
        if group.err.len > 0:
            return group.err
        batch = group.entries
    for e in batch:
        if scanBox.prev.len > 0 and cmp(scanBox.prev, e.path) >= 0:
            return "corrupt head row"
        scanBox.entries.add(e)
        scanBox.prev = e.path

proc run_probe(view: LmdbView): string {.gcsafe.} =
    if probeBox == nil:
        return "corrupt head row"
    var want: array[32, uint8]
    if not hex_to_raw32(probeOid, want):
        probeBox.kind = lkMiss
        return ""
    let root = read_root(view)
    if root.err.len > 0 and root.err != HeadRootMismatch:
        probeBox.kind = lkIo
        probeBox.err = root.err
        return ""
    if not root.found or root.raw != want:
        probeBox.kind = lkMiss
        return ""
    if not probeScan:
        probeBox.kind = lkHit
        probeBox.tree = HeadTree(rootOid: want, hasRoot: true)
        return ""
    scanMax = if view.env != nil and view.env.maxKey >= 2: view.env.maxKey else: 511
    scanBox = ScanBox()
    let walkErr = view_each(view, dbHeadtree, take_head_row)
    if walkErr == "corrupt head row" or walkErr == "corrupt head group":
        probeBox.kind = lkMiss
        return ""
    if walkErr.len > 0:
        probeBox.kind = lkIo
        probeBox.err = walkErr
        return ""
    probeBox.kind = lkHit
    probeBox.tree = HeadTree(rootOid: want, hasRoot: true, entries: scanBox.entries)

proc with_storage_read(dir: string, body: proc(view: LmdbView): string {.gcsafe.}): string {.gcsafe.} =
    if record_read_active():
        return body(current_record_view())
    lmdb_with_read(dir, body)

proc probe*(dir, treeOid: string, doScan: bool): tuple[kind: int, tree: HeadTree, err: string] {.gcsafe.} =
    probeOid = treeOid
    probeScan = doScan
    probeBox = ProbeBox()
    let err = with_storage_read(dir, run_probe)
    if err.len > 0 and probeBox.kind == lkNone:
        return (lkIo, HeadTree(), err)
    (probeBox.kind, probeBox.tree, probeBox.err)

proc headtree_header_matches*(repoDir, treeOid: string): bool {.gcsafe.} =
    let opened = open_storage(repoDir)
    if opened.err.len > 0 or treeOid.len != 64:
        return false
    probeOid = treeOid
    probeScan = false
    probeBox = ProbeBox()
    if with_storage_read(opened.dir, run_probe).len > 0:
        return false
    probeBox.kind == lkHit

proc try_load_headtree*(repoDir, treeOid: string): tuple[hit: bool, tree: HeadTree] {.gcsafe.} =
    if treeOid.len == 0 or is_bare_repo(repoDir):
        return
    let opened = open_storage(repoDir)
    if opened.err.len > 0:
        return
    let got = probe(opened.dir, treeOid, true)
    if got.kind == lkHit:
        return (true, got.tree)

proc find_in_view(view: LmdbView, path: string, maxKey: int): tuple[
        hit: bool, entry: HeadTreeEntry, err: string] {.gcsafe.} =
    if path.len == 0:
        return
    if head_inline(path, maxKey):
        let got = view_fetch(view, dbHeadtree, path)
        if got.err.len > 0 or not got.found:
            return (false, HeadTreeEntry(), got.err)
        let one = decode_head_inline(path, got.val)
        if one.err.len > 0:
            return (false, HeadTreeEntry(), one.err)
        return (true, one.entry, "")
    let key = head_storage_key(path, maxKey)
    let got = view_fetch(view, dbHeadtree, key)
    if got.err.len > 0 or not got.found:
        return (false, HeadTreeEntry(), got.err)
    let group = decode_head_group(got.val, key)
    if group.err.len > 0:
        return (false, HeadTreeEntry(), group.err)
    for e in group.entries:
        if e.path == path:
            return (true, e, "")

proc run_lookup(view: LmdbView): string {.gcsafe.} =
    var want: array[32, uint8]
    if not hex_to_raw32(probeOid, want):
        return ""
    let root = read_root(view)
    if root.err.len > 0 and root.err != HeadRootMismatch:
        return root.err
    if not root.found or root.raw != want:
        return ""
    let maxKey = if view.env != nil and view.env.maxKey >= 2: view.env.maxKey else: 511
    let found = find_in_view(view, lookPath, maxKey)
    if found.err.len > 0:
        return ""
    lookHit = found.hit
    lookEntry = found.entry

proc lookup_head_entry*(repoDir, treeOid, path: string): tuple[hit: bool, entry: HeadTreeEntry] {.gcsafe.} =
    ## Point lookup. A root mismatch is a miss and does not publish.
    if treeOid.len == 0 or path.len == 0 or is_bare_repo(repoDir):
        return
    let opened = open_storage(repoDir)
    if opened.err.len > 0:
        return
    probeOid = treeOid
    lookPath = path
    lookHit = false
    lookEntry = HeadTreeEntry()
    if with_storage_read(opened.dir, run_lookup).len > 0:
        return
    (lookHit, lookEntry)
