import std/[os, strutils, tables]

import jsony

import ../TYPEDEFS/configObj
import ../lib/repopath

proc global_config_path*(): string =
    let override = getEnv("FORREST_GLOBAL_CONFIG")
    if override.len > 0:
        return override
    getHomeDir() / ".forrestconfig.json"

proc local_config_path*(repoDir: string): string =
    resolve_repo_dir(repoDir) / "config.json"

proc read_config_file*(path: string): tuple[ok: bool, values: Table[string, string], error: string] =
    result.values = initTable[string, string]()
    result.ok = true
    if not fileExists(path):
        return
    let text = readFile(path).strip()
    if text.len == 0:
        return
    try:
        result.values = text.fromJson(Table[string, string])
    except CatchableError as e:
        result.ok = false
        result.error = "unable to read config: " & e.msg

proc write_config_file*(path: string, values: Table[string, string]): string =
    try:
        let parent = parentDir(path)
        if parent.len > 0:
            createDir(parent)
        writeFile(path, values.toJson() & "\n")
    except CatchableError as e:
        return "unable to write config: " & e.msg
    ""

proc effective_value*(key: string, repoDir: string = "", globalOnly: bool = false): string =
    if not globalOnly and repoDir.len > 0 and dirExists(repoDir):
        let local = read_config_file(local_config_path(repoDir))
        if local.ok and local.values.hasKey(key):
            return local.values[key]
    let glob = read_config_file(global_config_path())
    if glob.ok and glob.values.hasKey(key):
        return glob.values[key]
    default_config_value(key)

proc author_name*(repoDir: string): string =
    ## `FORREST_AUTHOR_NAME` when set, otherwise `user.name`.
    let override = getEnv("FORREST_AUTHOR_NAME")
    if override.len > 0:
        return override
    effective_value(configUserName, repoDir)

proc author_email*(repoDir: string): string =
    ## `FORREST_AUTHOR_EMAIL` when set, otherwise `user.email`.
    let override = getEnv("FORREST_AUTHOR_EMAIL")
    if override.len > 0:
        return override
    effective_value(configUserEmail, repoDir)

proc compression_enabled*(repoDir: string = ""): bool =
    let dir = if repoDir.len > 0: repoDir else: find_repo_dir()
    compression_from_value(effective_value(configCompress, dir, globalOnly = false))

proc default_branch_name*(repoDir: string = ""): string =
    let dir = if repoDir.len > 0: repoDir else: find_repo_dir()
    let name = effective_value(configDefaultBranch, dir, globalOnly = false)
    if name.len == 0:
        return "main"
    name

proc auth_token*(repoDir: string = ""): string =
    ## `FORREST_TOKEN` when set, otherwise `auth.token` from local or global config.
    let override = getEnv("FORREST_TOKEN").strip()
    if override.len > 0:
        return override
    let dir = if repoDir.len > 0: repoDir else: find_repo_dir()
    effective_value(configAuthToken, dir, globalOnly = false).strip()

proc set_config_value*(key, value: string, repoDir: string = "", globalOnly: bool = false): string =
    let invalid = config_value_error(key, value)
    if invalid.len > 0:
        return invalid
    var path: string
    if globalOnly:
        path = global_config_path()
    else:
        if repoDir.len == 0 or not dirExists(repoDir):
            return "not a Forrest repository"
        path = local_config_path(repoDir)
    let current = read_config_file(path)
    if not current.ok:
        return current.error
    var values = current.values
    values[key] = value
    write_config_file(path, values)

proc run_config*(args: seq[string], doGet, doSet, doList, doGlobal: bool) =
    var mode = 0
    if doGet: inc mode
    if doSet: inc mode
    if doList: inc mode
    if mode > 1:
        echo "choose one of --get, --set, or --list"
        quit(QuitFailure)
    var get = doGet
    var setKey = doSet
    if mode == 0:
        if args.len == 1:
            get = true
        elif args.len >= 2:
            setKey = true
        else:
            echo "requires --get, --set, or --list"
            quit(QuitFailure)
    let repo = find_repo_dir()
    if doList or (mode == 0 and not get and not setKey):
        for key in configKeys:
            echo key & "=" & effective_value(key, repo, doGlobal)
        return
    if get:
        if args.len != 1:
            echo "--get requires a key"
            quit(QuitFailure)
        if not is_config_key(args[0]):
            echo "unknown config key: " & args[0]
            quit(QuitFailure)
        echo effective_value(args[0], repo, doGlobal)
        return
    if args.len != 2:
        echo "--set requires a key and a value"
        quit(QuitFailure)
    let err = set_config_value(args[0], args[1], repo, doGlobal)
    if err.len > 0:
        echo err
        quit(QuitFailure)
