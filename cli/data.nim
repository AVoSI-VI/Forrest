import std/[os, strutils, tables]

import jsony

import ../lib/[filehasher, objectcodec, repopath, serializeinteractions]
import ../TYPEDEFS/[commitObj, indexObj]
import configcmd

export oid_shard_byte, shard_hex_name, write_object_atomic

type
    ObjectWriteBatch* = object
        repoDir*: string
        objectsDir*: string
        compressOn*: bool
        ensuredShards*: set[uint8]
        allShardsEnsured*: bool
        pid*: int
        seqNo*: int

proc object_sharded_path*(objectsDir, oid: string): string {.inline, gcsafe.} =
    kind_sharded_path(objectsDir, oid)

proc object_legacy_path*(objectsDir, oid: string): string {.inline, gcsafe.} =
    kind_legacy_path(objectsDir, oid)

proc batch_has_object*(objectsDir, oid: string): bool {.inline, gcsafe.} =
    has_sharded_in(objectsDir, oid)

proc init_object_write_batch*(repoDir: string = ""): ObjectWriteBatch =
    let dir = resolve_repo_dir(repoDir)
    ObjectWriteBatch(
        repoDir: dir,
        objectsDir: dir / "objects",
        compressOn: compression_enabled(dir),
        ensuredShards: {},
        allShardsEnsured: false,
        pid: getCurrentProcessId(),
        seqNo: 0)

proc ensure_object_shard*(ctx: var ObjectWriteBatch, oid: string) =
    if ctx.allShardsEnsured:
        return
    let sb = oid_shard_byte(oid)
    if sb >= 0:
        let b = uint8(sb)
        if b notin ctx.ensuredShards:
            createDir(ctx.objectsDir / oid[0 .. 1])
            ctx.ensuredShards.incl(b)
    else:
        createDir(ctx.objectsDir)

proc ensure_all_object_shards*(ctx: var ObjectWriteBatch) =
    if ctx.allShardsEnsured:
        return
    createDir(ctx.objectsDir)
    for i in 0 .. 255:
        let b = uint8(i)
        if b notin ctx.ensuredShards:
            createDir(ctx.objectsDir / shard_hex_name(b))
            ctx.ensuredShards.incl(b)
    ctx.allShardsEnsured = true

proc write_object_direct*(objectsDir, oid, raw: string, compressOn: bool,
        pid, workerId, seqNo: int) {.gcsafe.} =
    ## Writes a sharded object assuming its parent shard directory already exists.
    ## Skips compression and disk I/O when the OID is already stored.
    if batch_has_object(objectsDir, oid):
        return
    let dest = if oid.len >= 3: object_sharded_path(objectsDir, oid)
               else: object_legacy_path(objectsDir, oid)
    write_object_atomic(dest, encode_object(raw, compressOn), pid, workerId, seqNo)

proc batch_write_object*(ctx: var ObjectWriteBatch, oid, raw: string, workerId: int = 0) =
    if batch_has_object(ctx.objectsDir, oid):
        return
    ensure_object_shard(ctx, oid)
    inc ctx.seqNo
    let dest = if oid.len >= 3: object_sharded_path(ctx.objectsDir, oid)
               else: object_legacy_path(ctx.objectsDir, oid)
    write_object_atomic(dest, encode_object(raw, ctx.compressOn), ctx.pid, workerId, ctx.seqNo)

proc repo_exists*(repoDir: string = ""): bool =
    let dir = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    dir.len > 0 and dirExists(dir)

proc initialize_repo*(repoDir: string = "", bare: bool = false, defaultBranch: string = "") =
    let dir = if repoDir.len > 0: absolutePath(repoDir) else: absolutePath(getCurrentDir()) / ".Forrest"
    let branch = if defaultBranch.len > 0: defaultBranch else: default_branch_name(dir)
    init_bare_or_work_repo(dir, bare = bare)
    if not bare:
        ensure_staging_files(dir)
    ensure_head_and_main(dir, branch)

proc read_kind(repoDir, kind, oid: string): string =
    read_sharded_kind(resolve_repo_dir(repoDir), kind, oid)

proc write_kind(repoDir, kind, oid, raw: string) =
    let dir = resolve_repo_dir(repoDir)
    write_sharded_kind(dir, kind, oid, raw, compression_enabled(dir))

proc openable_path*(raw: string): string =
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
    ## Hashes a regular file (100644) or symlink target text (120000) and stores its blob.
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

proc has_object*(oid: string, repoDir: string = ""): bool =
    has_sharded_kind(resolve_repo_dir(repoDir), "objects", oid)

proc has_commit*(oid: string, repoDir: string = ""): bool =
    has_sharded_kind(resolve_repo_dir(repoDir), "commits", oid)

proc has_tree*(oid: string, repoDir: string = ""): bool =
    has_sharded_kind(resolve_repo_dir(repoDir), "trees", oid)

proc write_object_raw*(oid, raw: string, repoDir: string = "") =
    write_kind(repoDir, "objects", oid, raw)

proc write_commit_raw*(oid, raw: string, repoDir: string = "") =
    write_kind(repoDir, "commits", oid, raw)

proc write_tree_raw*(oid, raw: string, repoDir: string = "") =
    write_kind(repoDir, "trees", oid, raw)

proc get_object*(oid: string, repoDir: string = ""): string =
    read_kind(repoDir, "objects", oid)

proc get_tree_raw*(oid: string, repoDir: string = ""): string =
    read_kind(repoDir, "trees", oid)

proc write_commit_objects*(data: string, repoDir: string = ""): string =
    result = hash_contents_for_OID(data)
    try:
        write_kind(repoDir, "commits", result, data)
    except CatchableError as e:
        echo e.msg

proc get_commit_objects*(oid: string, repoDir: string = ""): string =
    read_kind(repoDir, "commits", oid)

proc load_commit_obj*(oid: string, repoDir: string = ""): COMMIT =
    ## Loads a commit. Missing `authorName`, `authorEmail`, `timestamp`, `treeOid`,
    ## `changedCount`, `modes`, and `parents` stay empty/zero so older commits still load.
    let raw = get_commit_objects(oid, repoDir).strip()
    if raw.len == 0:
        raise newException(ValueError, "commit not found: " & oid)
    if raw[0] == '[':
        let old = raw.fromJson(tuple[commitMessage: string, commitContent: Table[string, seq[string]], changes: Table[string, seq[string]]])
        return COMMIT(
            commitMessage: old.commitMessage,
            authorName: "",
            authorEmail: "",
            timestamp: "",
            treeOid: "",
            changedCount: 0,
            commitContent: old.commitContent,
            changes: old.changes,
            modes: initTable[string, string](),
            parents: @[])
    raw.fromJson(COMMIT)
