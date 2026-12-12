import std/[os, strutils, tables]

import jsony

import ../lib/[filehasher, objectcodec, repopath, serializeinteractions]
import ../TYPEDEFS/[commitObj, indexObj]
import configcmd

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
    writeFile(dest, encode_object(raw, compression_enabled(dir)))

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
