import std/[os, strutils, tables]

import jsony

import ../TYPEDEFS/[indexObj, stashObj, tagObj]
import indexcodec, repopath

proc repo_file(repoDir, tail: string): string =
    resolve_repo_dir(repoDir) / tail

proc read_json_table[T](path: string, fallback: T): T =
    if not fileExists(path):
        return fallback
    let contents = readFile(path).strip()
    if contents.len == 0:
        return fallback
    contents.fromJson(T)

proc write_json[T](path: string, value: T, label: string) =
    try:
        let parent = parentDir(path)
        if parent.len > 0:
            createDir(parent)
        writeFile(path, value.toJson() & "\n")
    except CatchableError as e:
        echo "unable to write serialized " & label
        echo ""
        echo e.msg

proc return_forrest_as_table*(repoDir: string = ""): Table[string, seq[string]] =
    read_json_table(repo_file(repoDir, "serialized" / "Forrest.json"), initTable[string, seq[string]]())

proc return_remotes_as_table*(repoDir: string = ""): Table[string, string] =
    read_json_table(repo_file(repoDir, "serialized" / "remotes.json"), initTable[string, string]())

proc serialize_and_write_forrest*(objectMap: Table[string, seq[string]], repoDir: string = "") =
    write_json(repo_file(repoDir, "serialized" / "Forrest.json"), objectMap, "Forrest.json file")

proc merge_forrest_histories*(repoDir: string, snapshot: Table[string, seq[string]]) =
    ## Merges per-file OID histories from `snapshot` into `serialized/Forrest.json` without dropping existing OIDs.
    var objectMap = return_forrest_as_table(repoDir)
    for path, history in snapshot.pairs:
        if history.len == 0:
            continue
        if not objectMap.hasKey(path):
            objectMap[path] = history
        else:
            var cur = objectMap[path]
            for oid in history:
                if oid notin cur:
                    cur.add(oid)
            objectMap[path] = cur
    serialize_and_write_forrest(objectMap, repoDir)

proc serialize_and_write_remote*(remoteMap: Table[string, string], repoDir: string = "") =
    write_json(repo_file(repoDir, "serialized" / "remotes.json"), remoteMap, "remotes.json file")

proc return_remote_refs_as_table*(repoDir: string = ""): Table[string, Table[string, string]] =
    read_json_table(repo_file(repoDir, "serialized" / "remote_refs.json"),
        initTable[string, Table[string, string]]())

proc serialize_and_write_remote_refs*(refs: Table[string, Table[string, string]], repoDir: string = "") =
    write_json(repo_file(repoDir, "serialized" / "remote_refs.json"), refs, "remote_refs.json file")

proc return_index_as_table*(repoDir: string = ""): Table[string, IndexEntry] =
    try:
        read_index_file(resolve_repo_dir(repoDir))
    except CatchableError:
        initTable[string, IndexEntry]()

proc return_deleted*(repoDir: string = ""): seq[string] =
    read_json_table(repo_file(repoDir, "serialized" / "deleted.json"), newSeq[string]())

proc serialize_and_write_index*(index: Table[string, IndexEntry], repoDir: string = "") =
    try:
        write_index_file(resolve_repo_dir(repoDir), index)
    except CatchableError as e:
        echo "unable to write serialized index.bin file"
        echo ""
        echo e.msg

proc serialize_and_write_deleted*(deleted: seq[string], repoDir: string = "") =
    write_json(repo_file(repoDir, "serialized" / "deleted.json"), deleted, "deleted.json file")

proc ensure_staging_files*(repoDir: string = "") =
    let dir = resolve_repo_dir(repoDir)
    if not fileExists(index_bin_path(dir)) and not fileExists(index_json_path(dir)):
        serialize_and_write_index(initTable[string, IndexEntry](), dir)
    if not fileExists(dir / "serialized" / "deleted.json"):
        serialize_and_write_deleted(@[], dir)

proc return_branches_as_table*(repoDir: string = ""): Table[string, string] =
    read_json_table(repo_file(repoDir, "branches" / "branches.json"), initTable[string, string]())

proc serialize_and_write_branch*(branchMap: Table[string, string], repoDir: string = "") =
    write_json(repo_file(repoDir, "branches" / "branches.json"), branchMap, "branches.json file")

proc return_tags_as_table*(repoDir: string = ""): Table[string, TagObj] =
    read_json_table(repo_file(repoDir, "tags" / "tags.json"), initTable[string, TagObj]())

proc serialize_and_write_tags*(tagMap: Table[string, TagObj], repoDir: string = "") =
    write_json(repo_file(repoDir, "tags" / "tags.json"), tagMap, "tags.json file")

proc return_stashes*(repoDir: string = ""): seq[StashObj] =
    read_json_table(repo_file(repoDir, "stashes" / "stashes.json"), newSeq[StashObj]())

proc serialize_and_write_stashes*(stashes: seq[StashObj], repoDir: string = "") =
    write_json(repo_file(repoDir, "stashes" / "stashes.json"), stashes, "stashes.json file")

proc is_oid_hex*(value: string): bool =
    if value.len != 64:
        return false
    for c in value:
        if c notin {'0' .. '9', 'a' .. 'f'}:
            return false
    true

proc read_head*(repoDir: string = ""): string =
    let path = repo_file(repoDir, "HEAD")
    if fileExists(path):
        let name = readFile(path).strip()
        if name.len > 0:
            return name
    "main"

proc write_head*(name: string, repoDir: string = "") =
    writeFile(repo_file(repoDir, "HEAD"), name & "\n")

proc is_detached_head*(repoDir: string = ""): bool =
    let dir = resolve_repo_dir(repoDir)
    let branches = return_branches_as_table(dir)
    let name = read_head(dir)
    (not branches.hasKey(name)) and is_oid_hex(name)

proc current_ref_label*(repoDir: string = ""): string =
    let dir = resolve_repo_dir(repoDir)
    if is_detached_head(dir):
        return "HEAD"
    read_head(dir)

proc ensure_head_and_main*(repoDir: string = "", branchName: string = "main") =
    let dir = resolve_repo_dir(repoDir)
    if not fileExists(dir / "HEAD"):
        write_head(branchName, dir)
    if not fileExists(dir / "branches" / "branches.json"):
        var branches = initTable[string, string]()
        branches[branchName] = ""
        serialize_and_write_branch(branches, dir)

proc current_commit_oid*(repoDir: string = ""): string =
    let dir = resolve_repo_dir(repoDir)
    let branches = return_branches_as_table(dir)
    let name = read_head(dir)
    if branches.hasKey(name):
        return branches[name]
    if is_oid_hex(name):
        return name
    ""

proc point_branch*(name, oid: string, repoDir: string = "") =
    let dir = resolve_repo_dir(repoDir)
    var branches = return_branches_as_table(dir)
    branches[name] = oid
    serialize_and_write_branch(branches, dir)

proc update_head_oid*(oid: string, repoDir: string = "") =
    ## Advances the current branch pointer, or updates detached HEAD directly.
    let dir = resolve_repo_dir(repoDir)
    if is_detached_head(dir):
        write_head(oid, dir)
    else:
        point_branch(read_head(dir), oid, dir)

proc read_merge_head*(repoDir: string = ""): string =
    let path = repo_file(repoDir, "MERGE_HEAD")
    if fileExists(path):
        return readFile(path).strip()
    ""

proc write_merge_head*(oid: string, repoDir: string = "") =
    writeFile(repo_file(repoDir, "MERGE_HEAD"), oid & "\n")

proc read_merge_conflicts*(repoDir: string = ""): seq[string] =
    read_json_table(repo_file(repoDir, "MERGE_CONFLICTS"), newSeq[string]())

proc write_merge_conflicts*(paths: seq[string], repoDir: string = "") =
    writeFile(repo_file(repoDir, "MERGE_CONFLICTS"), paths.toJson() & "\n")

proc clear_merge_state*(repoDir: string = "") =
    let dir = resolve_repo_dir(repoDir)
    let head = dir / "MERGE_HEAD"
    if fileExists(head):
        removeFile(head)
    let conflicts = dir / "MERGE_CONFLICTS"
    if fileExists(conflicts):
        removeFile(conflicts)
