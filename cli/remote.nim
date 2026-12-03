import std/[strutils, tables, uri]

import ../lib/[repopath, serializeinteractions]
import commitbase

proc is_valid_remote_name*(name: string): bool =
    if name.len == 0 or name.len > 64:
        return false
    if name[0] in {'.', '-', '/'} or name[^1] in {'.', '/'}:
        return false
    for ch in name:
        if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '.', '_', '-'}:
            return false
    true

proc is_http_remote*(target: string): bool =
    let low = target.strip().toLowerAscii
    low.startsWith("http://") or low.startsWith("https://")

proc normalize_http_remote*(raw: string): string =
    ## Normalizes an HTTP(S) repository URL to `<scheme>://<host>/api/v1/repos/<owner>/<repo>`.
    var trimmed = raw.strip()
    while trimmed.len > 1 and trimmed.endsWith("/"):
        trimmed.setLen(trimmed.len - 1)
    let syncIdx = trimmed.find("/sync/")
    if syncIdx > 0:
        trimmed = trimmed[0 ..< syncIdx]
    let parsed = parseUri(trimmed)
    var path = parsed.path
    while path.len > 1 and path.endsWith("/"):
        path.setLen(path.len - 1)
    if path.startsWith("/api/v1/repos/"):
        var u = parsed
        u.path = path
        u.query = ""
        u.anchor = ""
        return $u
    let segs = path.strip(chars = {'/'}).split('/')
    if segs.len == 2 and segs[0].len > 0 and segs[1].len > 0:
        var repoSeg = segs[1]
        if repoSeg.toLowerAscii.endsWith(".forrest"):
            repoSeg = repoSeg[0 .. ^9]
        var u = parsed
        u.path = "/api/v1/repos/" & segs[0] & "/" & repoSeg
        u.query = ""
        u.anchor = ""
        return $u
    trimmed

proc set_remote*(name: string, remote: string, repoDir: string = "") =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if repo.len == 0:
        echo "not a Forrest repository"
        quit(QuitFailure)
    var remoteMap: Table[string, string] = return_remotes_as_table(repo)
    remoteMap[name] = remote
    serialize_and_write_remote(remoteMap, repo)

proc list_remotes*(repoDir: string = ""): Table[string, string] =
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if repo.len == 0:
        return initTable[string, string]()
    return_remotes_as_table(repo)

proc remove_remote*(name: string, repoDir: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    var remoteMap = return_remotes_as_table(repo)
    if not remoteMap.hasKey(name):
        return "remote does not exist: " & name
    remoteMap.del(name)
    serialize_and_write_remote(remoteMap, repo)
    var refs = return_remote_refs_as_table(repo)
    if refs.hasKey(name):
        refs.del(name)
        serialize_and_write_remote_refs(refs, repo)
    ""

proc rename_remote*(oldName, newName: string, repoDir: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    if not is_valid_remote_name(newName):
        return "invalid remote name: " & newName
    var remoteMap = return_remotes_as_table(repo)
    if not remoteMap.hasKey(oldName):
        return "remote does not exist: " & oldName
    if remoteMap.hasKey(newName):
        return "remote already exists: " & newName
    remoteMap[newName] = remoteMap[oldName]
    remoteMap.del(oldName)
    serialize_and_write_remote(remoteMap, repo)
    var refs = return_remote_refs_as_table(repo)
    if refs.hasKey(oldName):
        refs[newName] = refs[oldName]
        refs.del(oldName)
        serialize_and_write_remote_refs(refs, repo)
    ""

proc set_remote_url*(name, newUrl: string, repoDir: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    if newUrl.strip().len == 0:
        return "remote URL or path is required"
    var remoteMap = return_remotes_as_table(repo)
    if not remoteMap.hasKey(name):
        return "remote does not exist: " & name
    remoteMap[name] = newUrl.strip()
    serialize_and_write_remote(remoteMap, repo)
    ""

proc run_remove_remote*(args: seq[string], remotename: string = "") =
    let repo = open_repo()
    let name = if remotename.len > 0: remotename elif args.len == 1: args[0] else: ""
    if name.len == 0:
        echo "remove_remote requires a remote name"
        quit(QuitFailure)
    let err = remove_remote(name, repo)
    if err.len > 0:
        echo err
        quit(QuitFailure)
    echo "removed remote " & name

proc run_rename_remote*(args: seq[string], oldname: string = "", newname: string = "") =
    let repo = open_repo()
    let src = if oldname.len > 0: oldname elif args.len >= 1: args[0] else: ""
    let dst = if newname.len > 0: newname elif args.len >= 2: args[1] else: ""
    if src.len == 0 or dst.len == 0:
        echo "rename_remote requires oldname and newname"
        quit(QuitFailure)
    let err = rename_remote(src, dst, repo)
    if err.len > 0:
        echo err
        quit(QuitFailure)
    echo "renamed remote " & src & " to " & dst

proc run_set_remote_url*(args: seq[string], remotename: string = "", remoteorigin: string = "") =
    let repo = open_repo()
    let name = if remotename.len > 0: remotename elif args.len >= 1: args[0] else: ""
    let url = if remoteorigin.len > 0: remoteorigin elif args.len >= 2: args[1] else: ""
    if name.len == 0 or url.len == 0:
        echo "set_remote_url requires remotename and remoteorigin"
        quit(QuitFailure)
    let err = set_remote_url(name, url, repo)
    if err.len > 0:
        echo err
        quit(QuitFailure)
    echo "updated remote " & name & " -> " & url
