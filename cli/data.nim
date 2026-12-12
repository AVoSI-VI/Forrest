import std/[atomics, os, strutils, tables]

import jsony

import ../lib/[filehasher, objectcodec, repopath, serializeinteractions]
import ../TYPEDEFS/[commitObj, indexObj]
import configcmd

const
    ShardHexDigits = "0123456789abcdef"

type
    ObjectWriteBatch* = object
        repoDir*: string
        objectsDir*: string
        compressOn*: bool
        ensuredShards*: set[uint8]
        allShardsEnsured*: bool
        pid*: int
        seqNo*: int

var atomicTmpSeq: Atomic[int]

proc next_tmp_seq(): int {.inline, gcsafe.} =
    atomicTmpSeq.fetchAdd(1)

proc hex_nibble_byte(ch: char): int {.inline, gcsafe.} =
    if ch >= '0' and ch <= '9':
        return ord(ch) - ord('0')
    if ch >= 'a' and ch <= 'f':
        return ord(ch) - ord('a') + 10
    -1

proc oid_shard_byte*(oid: string): int {.inline, gcsafe.} =
    if oid.len < 3:
        return -1
    let hi = hex_nibble_byte(oid[0])
    let lo = hex_nibble_byte(oid[1])
    if hi < 0 or lo < 0:
        return -1
    (hi shl 4) or lo

proc shard_hex_name*(b: uint8): string {.inline, gcsafe.} =
    result = newString(2)
    result[0] = ShardHexDigits[int(b shr 4)]
    result[1] = ShardHexDigits[int(b and 0x0f'u8)]

proc object_sharded_path*(objectsDir, oid: string): string {.inline, gcsafe.} =
    if oid.len >= 3:
        return objectsDir / oid[0 .. 1] / oid[2 .. ^1]
    ""

proc object_legacy_path*(objectsDir, oid: string): string {.inline, gcsafe.} =
    objectsDir / oid

proc batch_has_object*(objectsDir, oid: string): bool {.inline, gcsafe.} =
    if oid.len == 0:
        return false
    if oid.len >= 3 and fileExists(objectsDir / oid[0 .. 1] / oid[2 .. ^1]):
        return true
    fileExists(objectsDir / oid)

proc write_object_atomic*(dest, payload: string, pid, workerId, seqNo: int) {.gcsafe.} =
    ## Writes an immutable content-addressed object via unique temp-and-rename so
    ## concurrent writers hashing identical blobs never race or corrupt the object.
    let tmp = dest & ".tmp." & $pid & "." & $workerId & "." & $seqNo
    try:
        writeFile(tmp, payload)
    except CatchableError:
        if fileExists(tmp):
            try:
                removeFile(tmp)
            except CatchableError:
                discard
        raise
    try:
        moveFile(tmp, dest)
    except CatchableError:
        if fileExists(tmp):
            try:
                removeFile(tmp)
            except CatchableError:
                discard
        if not fileExists(dest):
            raise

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

proc kind_paths(repoDir, kind, oid: string): tuple[sharded, legacy: string] =
    result.legacy = repoDir / kind / oid
    if oid.len >= 3:
        result.sharded = repoDir / kind / oid[0 .. 1] / oid[2 .. ^1]

proc read_kind(repoDir, kind, oid: string): string =
    let dir = resolve_repo_dir(repoDir)
    let paths = kind_paths(dir, kind, oid)
    if paths.sharded.len > 0 and fileExists(paths.sharded):
        return decode_object(readFile(paths.sharded))
    if fileExists(paths.legacy):
        return decode_object(readFile(paths.legacy))
    raise newException(IOError, "cannot open: " & oid)

proc write_kind(repoDir, kind, oid, raw: string) =
    let dir = resolve_repo_dir(repoDir)
    let paths = kind_paths(dir, kind, oid)
    if (paths.sharded.len > 0 and fileExists(paths.sharded)) or fileExists(paths.legacy):
        return
    let dest = if paths.sharded.len > 0: paths.sharded else: paths.legacy
    createDir(parentDir(dest))
    write_object_atomic(dest, encode_object(raw, compression_enabled(dir)),
        getCurrentProcessId(), 0, next_tmp_seq())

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

proc has_kind(repoDir, kind, oid: string): bool =
    if oid.len == 0:
        return false
    let dir = resolve_repo_dir(repoDir)
    let paths = kind_paths(dir, kind, oid)
    (paths.sharded.len > 0 and fileExists(paths.sharded)) or fileExists(paths.legacy)

proc has_object*(oid: string, repoDir: string = ""): bool =
    has_kind(repoDir, "objects", oid)

proc has_commit*(oid: string, repoDir: string = ""): bool =
    has_kind(repoDir, "commits", oid)

proc write_object_raw*(oid, raw: string, repoDir: string = "") =
    write_kind(repoDir, "objects", oid, raw)

proc write_commit_raw*(oid, raw: string, repoDir: string = "") =
    write_kind(repoDir, "commits", oid, raw)

proc get_object*(oid: string, repoDir: string = ""): string =
    read_kind(repoDir, "objects", oid)

proc write_commit_objects*(data: string, repoDir: string = ""): string =
    result = hash_contents_for_OID(data)
    try:
        write_kind(repoDir, "commits", result, data)
    except CatchableError as e:
        echo e.msg

proc get_commit_objects*(oid: string, repoDir: string = ""): string =
    read_kind(repoDir, "commits", oid)

proc load_commit_obj*(oid: string, repoDir: string = ""): COMMIT =
    ## Loads a commit. Missing `authorName`, `authorEmail`, `timestamp`, `modes`, and
    ## `parents` stay empty so commits written before those fields existed still load.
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
            commitContent: old.commitContent,
            changes: old.changes,
            modes: initTable[string, string](),
            parents: @[])
    raw.fromJson(COMMIT)
