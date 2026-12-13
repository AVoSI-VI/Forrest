import std/tables

import ../TYPEDEFS/indexObj
import binio, headcodec, headread, lmdbabi, lmdbstore, lmdbtxn, oidstore, repopath, treestore

export HeadTree, HeadTreeDelta, HeadTreeEntry, HeadRootKey
export headread

type
    HeadWork = object
        kind: int
        repo, treeOid: string
        maxKey: int
        expectFound, append: bool
        expectRoot, newRoot: array[32, uint8]
        deltas: seq[HeadTreeDelta]
        touched: int

const
    kindDelta = 1
    kindRebuild = 2
    HeadFillRoom = 32'u64 * 1024 * 1024

var
    work {.threadvar.}: HeadWork
    builtTree {.threadvar.}: HeadTree
    putLast {.threadvar.}: string
    lastHeadTouched {.threadvar.}: int

proc head_rows_touched*(): int {.inline, gcsafe.} =
    ## Headtree keys written by the last successful publish on this thread.
    lastHeadTouched

proc is_unscoped_filters*(filters: openArray[string]): bool {.inline, gcsafe.} =
    if filters.len == 0:
        return true
    for fk in filters:
        if fk == "." or fk == "./":
            return true
    false

proc headtree_entry_oid*(e: HeadTreeEntry): string {.inline, gcsafe.} =
    raw32_to_hex(e.oidRaw)

proc headtree_entry_mode*(e: HeadTreeEntry): string {.inline, gcsafe.} =
    byte_to_mode(e.modeByte)

proc headtree_entry_matches*(e: HeadTreeEntry, oidHex, mode: string): bool {.inline, gcsafe.} =
    if e.modeByte != mode_to_byte(mode):
        return false
    var raw: array[32, uint8]
    hex_to_raw32(oidHex, raw) and e.oidRaw == raw

proc find_headtree_entry*(ht: HeadTree, path: string): int {.inline, gcsafe.} =
    find_sorted_index(ht.entries, path, it.path)

proc store_root(view: LmdbView): string {.gcsafe.} =
    if view.writeState != nil and map_full_or_resized(view.writeState.rc):
        return ""
    var val = newString(32)
    copyMem(addr val[0], unsafeAddr work.newRoot[0], 32)
    let rc = view_put(view, dbMeta, HeadRootKey, val, 0)
    if map_full_or_resized(rc):
        return ""
    if rc != MDB_SUCCESS:
        return lmdb_error(rc)


proc halted(view: LmdbView): bool {.inline, gcsafe.} =
    view.writeState != nil and map_full_or_resized(view.writeState.rc)

proc put_key(view: LmdbView, key, val: string, appendOk: bool): string {.gcsafe.} =
    if halted(view):
        return ""
    var flags: cuint = 0
    if appendOk and (putLast.len == 0 or cmp(putLast, key) < 0):
        flags = MDB_APPEND
    var rc = view_put(view, dbHeadtree, key, val, flags)
    if rc == MDB_KEYEXIST and flags == MDB_APPEND:
        rc = view_put(view, dbHeadtree, key, val, 0)
    if halted(view) or map_full_or_resized(rc):
        return ""
    if rc != MDB_SUCCESS:
        return lmdb_error(rc)
    if key != putLast:
        inc work.touched
        putLast = key

proc del_key(view: LmdbView, key: string): string {.gcsafe.} =
    if halted(view):
        return ""
    let rc = view_del(view, dbHeadtree, key)
    if halted(view) or map_full_or_resized(rc):
        return ""
    if rc == MDB_NOTFOUND:
        return ""
    if rc != MDB_SUCCESS:
        return lmdb_error(rc)
    inc work.touched
    if key == putLast:
        putLast = ""

proc write_members(view: LmdbView, key: string, members: seq[HeadTreeEntry],
        appendOk: bool): string {.gcsafe.} =
    if members.len == 0:
        return del_key(view, key)
    put_key(view, key, encode_head_group(members), appendOk)

proc load_members(view: LmdbView, key: string): tuple[entries: seq[HeadTreeEntry], err: string] {.gcsafe.} =
    let got = view_fetch(view, dbHeadtree, key)
    if got.err.len > 0:
        return (@[], got.err)
    if not got.found:
        return
    decode_head_group(got.val, key)

proc apply_one(view: LmdbView, d: HeadTreeDelta): string {.gcsafe.} =
    let maxKey = work.maxKey
    if not head_inline(d.path, maxKey):
        let key = head_storage_key(d.path, maxKey)
        let loaded = load_members(view, key)
        if loaded.err.len > 0:
            return loaded.err
        var members = loaded.entries
        if d.present:
            upsert_head_member(members, HeadTreeEntry(
                path: d.path, oidRaw: d.oidRaw, modeByte: d.modeByte))
        else:
            discard remove_head_member(members, d.path)
        return write_members(view, key, members, work.append)
    if not d.present:
        return del_key(view, d.path)
    put_key(view, d.path, encode_mode_oid(d.modeByte, d.oidRaw), work.append)

proc clear_head(view: LmdbView): string {.gcsafe.} =
    if halted(view):
        return ""
    let rc = view_clear(view, dbHeadtree)
    if halted(view) or map_full_or_resized(rc):
        return ""
    if rc != MDB_SUCCESS:
        return lmdb_error(rc)
    putLast = ""

proc capture_tree() {.gcsafe.} =
    builtTree = build_headtree_from_tree(work.repo, work.treeOid)

proc head_fill(view: LmdbView): string {.gcsafe.} =
    work.touched = 0
    putLast = ""
    let root = read_root(view)
    if root.err.len > 0 and root.err != HeadRootMismatch:
        return root.err
    if work.kind == kindRebuild:
        let cleared = clear_head(view)
        if cleared.len > 0 or halted(view):
            return cleared
        let borrowed = borrow_record_view(view, capture_tree)
        if borrowed.len > 0:
            return borrowed
        if not builtTree.hasRoot:
            return "invalid head root"
        let packed = pack_head_entries(builtTree.entries, work.maxKey)
        if packed.err.len > 0:
            return packed.err
        for row in packed.rows:
            let err = put_key(view, row.key, row.val, true)
            if err.len > 0 or halted(view):
                return err
        return store_root(view)
    if work.expectFound:
        if not root.found or root.err.len > 0 or root.raw != work.expectRoot:
            return HeadRootMismatch
    elif root.found or root.err == HeadRootMismatch:
        return HeadRootMismatch
    if not work.expectFound:
        let cleared = clear_head(view)
        if cleared.len > 0 or halted(view):
            return cleared
    for d in work.deltas:
        let err = apply_one(view, d)
        if err.len > 0 or halted(view):
            return err
    store_root(view)

proc run_fill(dir: string, pending: uint64): tuple[err: string, wrote: bool] {.gcsafe.} =
    let filled = lmdb_fill(dir, pending, head_fill)
    if filled.err.len == 0 and filled.wrote:
        lastHeadTouched = work.touched
    (filled.err, filled.wrote)

proc publish_rebuild(dir, treeOid: string): string {.gcsafe.} =
    var raw: array[32, uint8]
    if not hex_to_raw32(treeOid, raw):
        return "invalid head root"
    work = HeadWork()
    work.kind = kindRebuild
    work.repo = dir
    work.treeOid = treeOid
    work.newRoot = raw
    work.maxKey = lmdb_max_key(dir)
    work.append = true
    run_fill(dir, HeadFillRoom).err

proc cache_miss_needs_rebuild(err: string): bool {.inline, gcsafe.} =
    err == HeadRootMismatch or err == "corrupt head row" or err == "corrupt head group" or
        err == "unsorted head path" or err == "unsorted head key" or
        err == "invalid head mode" or err == "invalid head path"

proc load_or_build_headtree*(repoDir, treeOid: string): HeadTree {.gcsafe.} =
    if treeOid.len == 0:
        return
    if is_bare_repo(repoDir):
        return build_headtree_from_tree(repoDir, treeOid)
    let opened = open_storage(repoDir)
    if opened.err.len > 0:
        return build_headtree_from_tree(repoDir, treeOid)
    let probed = probe(opened.dir, treeOid, true)
    if probed.kind == lkHit:
        return probed.tree
    if probed.kind == lkIo or record_read_active():
        return build_headtree_from_tree(repoDir, treeOid)
    let err = publish_rebuild(opened.dir, treeOid)
    if err.len > 0:
        return build_headtree_from_tree(repoDir, treeOid)
    let again = probe(opened.dir, treeOid, true)
    if again.kind == lkHit:
        return again.tree
    build_headtree_from_tree(repoDir, treeOid)

proc append_headtree_delta*(deltas: var seq[HeadTreeDelta], path: string, present: bool,
        oidHex, mode: string): bool {.gcsafe.} =
    if not present:
        deltas.add(HeadTreeDelta(path: path, present: false))
        return true
    var oidRaw: array[32, uint8]
    if not hex_to_raw32(oidHex, oidRaw):
        return false
    deltas.add(HeadTreeDelta(
        path: path, present: true, oidRaw: oidRaw, modeByte: mode_to_byte(mode)))
    true

proc delta_ok(d: HeadTreeDelta): bool {.inline, gcsafe.} =
    d.path.len > 0 and (not d.present or
        d.modeByte == ModeByteRegular or d.modeByte == ModeByteSymlink)

proc stream_update_headtree_from_deltas*(repoDir, oldTreeOid, newTreeOid: string,
        deltas: openArray[HeadTreeDelta], oldWasEmpty: bool = false) {.gcsafe.} =
    ## Publishes sorted path rows for `newTreeOid`. Does not decode entries.
    ## A failed compare rebuilds from the Merkle tree. An injected write leaves the old root.
    if newTreeOid.len == 0 or is_bare_repo(repoDir):
        return
    var newRoot: array[32, uint8]
    if not hex_to_raw32(newTreeOid, newRoot):
        return
    let opened = open_storage(repoDir)
    if opened.err.len > 0 or record_read_active():
        return
    if oldTreeOid.len > 0 and oldTreeOid == newTreeOid:
        if probe(opened.dir, newTreeOid, false).kind != lkHit:
            discard publish_rebuild(opened.dir, newTreeOid)
        return
    let sortedDeltas = sort_dedup_by_path(deltas)
    for d in sortedDeltas:
        if not delta_ok(d):
            discard publish_rebuild(opened.dir, newTreeOid)
            return
    var expect: array[32, uint8]
    if not oldWasEmpty:
        if oldTreeOid.len == 0 or not hex_to_raw32(oldTreeOid, expect):
            discard publish_rebuild(opened.dir, newTreeOid)
            return
    work = HeadWork()
    work.kind = kindDelta
    work.repo = opened.dir
    work.treeOid = newTreeOid
    work.maxKey = lmdb_max_key(opened.dir)
    work.expectFound = not oldWasEmpty
    work.expectRoot = expect
    work.newRoot = newRoot
    work.deltas = sortedDeltas
    work.append = oldWasEmpty
    let ran = run_fill(opened.dir, uint64(max(sortedDeltas.len, 1)) * 512'u64 + DefaultPage)
    if cache_miss_needs_rebuild(ran.err):
        discard publish_rebuild(opened.dir, newTreeOid)

proc update_headtree_from_deltas*(repoDir, oldTreeOid, newTreeOid: string,
        deltas: openArray[HeadTreeDelta], oldWasEmpty: bool = false,
        materialize: bool = true): HeadTree {.discardable, gcsafe.} =
    stream_update_headtree_from_deltas(repoDir, oldTreeOid, newTreeOid, deltas, oldWasEmpty)
    if materialize and newTreeOid.len > 0:
        result = load_or_build_headtree(repoDir, newTreeOid)

proc stream_update_headtree_from_changes*(repoDir, oldTreeOid, newTreeOid: string,
        changes: openArray[AppliedTreeLeaf], oldWasEmpty: bool = false) {.gcsafe.} =
    var deltas = newSeqOfCap[HeadTreeDelta](changes.len)
    for ch in changes:
        if ch.action != actionDelete and ch.action != actionAdd:
            continue
        let present = ch.action == actionAdd
        if not append_headtree_delta(deltas, ch.path, present,
                if present: ch.newOid else: "", if present: ch.newMode else: ""):
            if not is_bare_repo(repoDir) and not record_read_active():
                let opened = open_storage(repoDir)
                if opened.err.len == 0:
                    discard publish_rebuild(opened.dir, newTreeOid)
            return
    stream_update_headtree_from_deltas(repoDir, oldTreeOid, newTreeOid, deltas, oldWasEmpty)

proc update_headtree_from_changes*(repoDir, oldTreeOid, newTreeOid: string,
        changes: openArray[AppliedTreeLeaf], oldWasEmpty: bool = false,
        materialize: bool = true): HeadTree {.discardable, gcsafe.} =
    stream_update_headtree_from_changes(repoDir, oldTreeOid, newTreeOid, changes, oldWasEmpty)
    if materialize and newTreeOid.len > 0:
        result = load_or_build_headtree(repoDir, newTreeOid)

proc headtree_to_tips_and_modes*(ht: HeadTree): tuple[tips, modes: Table[string, string]] {.gcsafe.} =
    result.tips = initTable[string, string](max(16, ht.entries.len))
    result.modes = initTable[string, string]()
    for e in ht.entries:
        result.tips[e.path] = raw32_to_hex(e.oidRaw)
        if e.modeByte == ModeByteSymlink:
            result.modes[e.path] = modeSymlink

proc headtree_to_leaves*(ht: HeadTree): seq[TreeLeaf] {.gcsafe.} =
    result = newSeqOfCap[TreeLeaf](ht.entries.len)
    for e in ht.entries:
        result.add(TreeLeaf(
            path: e.path, oid: raw32_to_hex(e.oidRaw), mode: byte_to_mode(e.modeByte)))
