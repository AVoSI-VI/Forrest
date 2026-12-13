import std/[os, strutils]

import ../lib/[blobstore, filehasher, lmdbstore, lmdbtxn, oidstore, repopath, serializeinteractions, treestore]
import ../TYPEDEFS/[commitObj, indexObj]
import configcmd

type
    ObjectWriteBatch* = object
        repoDir*: string
        compressOn*: bool
        records*: RecordBatch

    SyncWriteBatch* = object
        repoDir*: string
        compressOn*: bool
        records*: RecordBatch

proc init_object_write_batch*(repoDir: string = ""): ObjectWriteBatch =
    let dir = resolve_repo_dir(repoDir)
    ObjectWriteBatch(
        repoDir: dir, compressOn: compression_enabled(dir),
        records: init_record_batch(dir))

proc init_sync_write_batch*(repoDir: string = ""): SyncWriteBatch {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    SyncWriteBatch(
        repoDir: dir, compressOn: compression_enabled(dir),
        records: init_record_batch(dir))

proc stage_object*(ctx: var ObjectWriteBatch, oid, raw: string) {.gcsafe.} =
    stage_logical(ctx.records, oid, raw, ctx.compressOn)

proc stage_encoded_object*(ctx: var ObjectWriteBatch, oidRaw: array[32, uint8],
        encoded: string) {.gcsafe.} =
    stage_encoded(ctx.records, oidRaw, encoded)

proc flush_object_batch*(ctx: var ObjectWriteBatch): string {.inline, gcsafe.} =
    flush_record_batch(ctx.records)

proc write_sync_blob*(b: var SyncWriteBatch, oid, wire, raw: string) {.gcsafe.} =
    stage_payload(b.records, oid, wire, raw, b.compressOn)

proc write_sync_tree*(b: var SyncWriteBatch, oid, wire, raw: string) {.gcsafe.} =
    remember_payload(b.records, dbTrees, oid, wire, raw, b.compressOn)

proc write_sync_commit*(b: var SyncWriteBatch, oid, wire, raw: string) {.gcsafe.} =
    remember_payload(b.records, dbCommits, oid, wire, raw, b.compressOn)

proc batch_has_tree*(b: SyncWriteBatch, oid: string): bool {.inline, gcsafe.} =
    batch_has(b.records, dbTrees, oid)

proc batch_has_commit*(b: SyncWriteBatch, oid: string): bool {.inline, gcsafe.} =
    batch_has(b.records, dbCommits, oid)

proc sync_has_blob*(b: SyncWriteBatch, oid: string): bool {.inline, gcsafe.} =
    batch_has(b.records, dbObjects, oid)

proc flush_sync_batch*(b: var SyncWriteBatch): string {.inline, gcsafe.} =
    flush_record_batch(b.records)

proc repo_exists*(repoDir: string = ""): bool =
    let dir = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    dir.len > 0 and dirExists(dir)

proc require_repo*(): string =
    ## Resolves the current repository and refuses a non-v2 layout without writing.
    result = find_repo_dir()
    if result.len == 0:
        echo "not a Forrest repository"
        return
    let err = repo_support_error(result)
    if err.len > 0:
        echo err
        result = ""

proc initialize_repo*(repoDir: string = "", bare: bool = false, defaultBranch: string = "") =
    let raw = if repoDir.len > 0: absolutePath(repoDir) else: absolutePath(getCurrentDir()) / ".Forrest"
    let dir = canonical_path(raw)
    let err = prepare_v2_repo(dir)
    if err.len > 0:
        raise newException(ValueError, err)
    let branch = if defaultBranch.len > 0: defaultBranch else: default_branch_name(dir)
    init_bare_or_work_repo(dir, bare = bare)
    if not bare:
        ensure_staging_files(dir)
    ensure_head_and_main(dir, branch)

proc read_kind(repoDir, kind, oid: string): string {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    if kind == "trees":
        return get_tree_raw(dir, oid)
    if kind == "commits":
        return get_commit_raw(dir, oid)
    if kind == "objects":
        return get_blob(dir, oid)
    raise newException(IOError, "cannot open: " & oid)

proc write_kind(repoDir, kind, oid, raw: string) {.gcsafe.} =
    let dir = resolve_repo_dir(repoDir)
    let compressOn = compression_enabled(dir)
    if kind == "objects":
        let err = put_blob(dir, oid, raw, compressOn)
        if err.len > 0:
            raise newException(IOError, err)
        return
    let db = if kind == "trees": dbTrees else: dbCommits
    let err = put_logical(dir, db, oid, raw, compressOn)
    if err.len > 0:
        raise newException(IOError, err)

proc openable_path*(raw: string): string {.gcsafe.} =
    if symlinkExists(raw) or fileExists(raw) or dirExists(raw):
        return raw
    let forward = raw.replace('\\', '/')
    if symlinkExists(forward) or fileExists(forward) or dirExists(forward):
        return forward
    when defined(windows):
        let native = raw.replace('/', '\\')
        if symlinkExists(native) or fileExists(native) or dirExists(native):
            return native
    raw

proc hash_entry_object*(filename: string, repoDir: string = ""): tuple[oid, mode, error: string] =
    let target = openable_path(filename)
    var contents = ""
    var mode = modeRegular
    try:
        let entry = read_worktree_entry_bytes(target)
        contents = entry.data
        mode = entry.mode
    except CatchableError as e:
        return ("", "", "cannot read " & filename & ": " & e.msg)
    let oid = hash_contents_for_OID(contents)
    let dir = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if dir.len == 0:
        return (oid, mode, "not a Forrest repository")
    try:
        write_kind(dir, "objects", oid, contents)
    except CatchableError as e:
        return (oid, mode, e.msg)
    (oid, mode, "")

proc hash_object*(filename: string, repoDir: string = ""): string =
    let res = hash_entry_object(filename, repoDir)
    if res.error.len > 0:
        echo res.error
    res.oid

proc has_object*(oid: string, repoDir: string = ""): bool {.gcsafe.} =
    has_blob(resolve_repo_dir(repoDir), oid)

proc forget_object*(oid, repoDir: string): string {.inline, gcsafe.} =
    forget_blob(repoDir, oid)

proc get_stored_object*(oid, repoDir: string): string {.inline, gcsafe.} =
    get_stored_blob(repoDir, oid)

proc has_commit*(oid: string, repoDir: string = ""): bool {.inline, gcsafe.} =
    oidstore.has_commit(resolve_repo_dir(repoDir), oid)

proc has_tree*(oid: string, repoDir: string = ""): bool {.inline, gcsafe.} =
    oidstore.has_tree(resolve_repo_dir(repoDir), oid)

proc write_object_raw*(oid, raw: string, repoDir: string = "") {.gcsafe.} =
    write_kind(repoDir, "objects", oid, raw)

proc write_commit_raw*(oid, raw: string, repoDir: string = "") {.gcsafe.} =
    write_kind(repoDir, "commits", oid, raw)

proc write_tree_raw*(oid, raw: string, repoDir: string = "") {.gcsafe.} =
    write_kind(repoDir, "trees", oid, raw)

proc get_object*(oid: string, repoDir: string = ""): string {.gcsafe.} =
    read_kind(repoDir, "objects", oid)

proc get_tree_raw*(oid: string, repoDir: string = ""): string {.gcsafe.} =
    read_kind(repoDir, "trees", oid)

proc get_commit_objects*(oid: string, repoDir: string = ""): string {.gcsafe.} =
    read_kind(repoDir, "commits", oid)

proc get_wire_object*(oid: string, repoDir: string = ""): string {.gcsafe.} =
    get_wire_blob(resolve_repo_dir(repoDir), oid)

proc get_wire_tree*(oid: string, repoDir: string = ""): string {.inline, gcsafe.} =
    oidstore.get_wire_tree(resolve_repo_dir(repoDir), oid)

proc get_wire_commit*(oid: string, repoDir: string = ""): string {.inline, gcsafe.} =
    oidstore.get_wire_commit(resolve_repo_dir(repoDir), oid)

proc write_commit_objects*(data: string, repoDir: string = ""): string =
    ## Raises `IOError` when the commit row cannot be stored. Does not echo.
    result = hash_contents_for_OID(data)
    write_kind(repoDir, "commits", result, data)

proc load_commit_obj*(oid: string, repoDir: string = ""): COMMIT {.gcsafe.} =
    let loaded = load_commit_raw(repoDir, oid)
    if not loaded.ok:
        raise newException(ValueError, "commit not found: " & oid)
    loaded.commit
