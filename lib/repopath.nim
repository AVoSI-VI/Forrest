import std/[os, strutils]

when defined(windows):
    import std/widestrs

    proc getLongPathNameW(lpszShortPath, lpszLongPath: WideCString,
            cchBuffer: int32): int32 {.stdcall, dynlib: "kernel32",
            importc: "GetLongPathNameW", sideEffect.}

    proc expand_win_long(path: string): string =
        let src = newWideCString(path)
        let needed = getLongPathNameW(src, nil, 0'i32)
        if needed <= 0'i32:
            return path
        var buf = newWideCString(needed)
        let written = getLongPathNameW(src, buf, needed)
        if written <= 0'i32:
            return path
        buf $ written

type
    PathClass* = enum
        pathOk
        pathInvalid
        pathOutside

proc expand_existing(path: string): string =
    try:
        result = expandFilename(path)
        when defined(windows):
            result = expand_win_long(result)
    except CatchableError:
        result = path

proc canonical_path*(path: string): string =
    ## Resolves symlinks (e.g. macOS /var -> /private/var) and Windows 8.3
    ## short names on the deepest existing ancestor of `path`.
    var cur = normalizedPath(path)
    var tail: seq[string] = @[]
    while not (fileExists(cur) or dirExists(cur)):
        let (head, name) = splitPath(cur)
        if head.len == 0 or head == cur:
            return normalizedPath(path)
        if name.len > 0:
            tail.add(name)
        when defined(windows):
            if head.len == 2 and head[1] == ':':
                cur = head & "\\"
                break
        cur = head
    var resolved = expand_existing(cur)
    for i in countdown(tail.len - 1, 0):
        resolved = resolved / tail[i]
    normalizedPath(resolved)

proc find_repo_dir*(start: string = ""): string =
    ## Absolute `.Forrest` directory, walking upward from `start` or the cwd.
    var current = absolutePath(if start.len == 0: getCurrentDir() else: start)
    while true:
        let candidate = current / ".Forrest"
        if dirExists(candidate):
            return candidate
        let parent = parentDir(current)
        if parent.len == 0 or parent == current:
            return ""
        current = parent

proc resolve_repo_dir*(repoDir: string = ""): string =
    ## Uses an explicit `.Forrest` path, otherwise `find_repo_dir`.
    if repoDir.len > 0:
        return absolutePath(repoDir)
    let found = find_repo_dir()
    if found.len > 0:
        return found
    absolutePath(getCurrentDir()) / ".Forrest"

proc worktree_root*(repoDir: string): string =
    parentDir(resolve_repo_dir(repoDir))

proc init_bare_or_work_repo*(repoDir: string, bare: bool = false) =
    ## Creates the `.Forrest` directory layout. `repoDir` is the `.Forrest` path.
    createDir(repoDir)
    createDir(repoDir / "objects")
    createDir(repoDir / "serialized")
    createDir(repoDir / "commits")
    createDir(repoDir / "branches")
    createDir(repoDir / "tags")
    if bare:
        writeFile(repoDir / "bare", "\n")

proc is_valid_ref_name*(name: string): bool =
    ## Rejects empty names, whitespace, control characters, path traversal, and `HEAD`.
    if name.len == 0 or name == "HEAD":
        return false
    if name[0] in {'-', '/', '.'} or name[^1] in {'/', '.'}:
        return false
    if ".." in name or "//" in name or "\\" in name or "@{" in name:
        return false
    for ch in name:
        if ord(ch) <= 32 or ord(ch) == 127 or ch in {'~', '^', ':', '?', '*', '['}:
            return false
    true

proc is_bare_repo*(repoDir: string): bool =
    fileExists(resolve_repo_dir(repoDir) / "bare")

proc drive_prefix(path: string): string =
    let p = path.replace('\\', '/')
    if p.len >= 2 and p[0].isAlphaAscii and p[1] == ':':
        return p[0 .. 1].toLowerAscii
    ""

proc inside_worktree(abs, root: string): bool =
    if drive_prefix(abs) != drive_prefix(root):
        return false
    if abs == root:
        return true
    isRelativeTo(abs, root)

proc key_from_relative(rel: string): string =
    if rel == ".":
        return "."
    var parts: seq[string] = @[]
    for seg in rel.split('/'):
        if seg.len == 0 or seg == ".":
            continue
        if seg == ".." or seg == ".Forrest" or seg == ".git":
            return ""
        parts.add(seg)
    if parts.len == 0:
        return "."
    "./" & parts.join("/")

proc classify_repo_path*(raw: string, worktree: string = ""): tuple[kind: PathClass, key: string] =
    ## Maps a user path to a `./relative/path` key using forward slashes.
    ##
    ## Relative inputs resolve from the cwd, then must stay inside the worktree.
    ## Backslashes are separators on every OS so Windows paths stay stable in tests.
    if raw.len == 0 or '\0' in raw:
        return (pathInvalid, "")
    let root = canonical_path(absolutePath(if worktree.len == 0: getCurrentDir() else: worktree))
    let unified = raw.replace('\\', '/')
    if '\0' in unified:
        return (pathInvalid, "")
    let rawDrive = drive_prefix(unified)
    let rootDrive = drive_prefix(root.replace('\\', '/'))
    if rawDrive.len > 0 and rawDrive != rootDrive:
        return (pathInvalid, "")
    let abs = canonical_path(absolutePath(unified))
    if not inside_worktree(abs, root):
        return (pathOutside, "")
    let rel = relativePath(abs, root, '/').replace('\\', '/')
    let key = key_from_relative(rel)
    if key.len == 0:
        return (pathInvalid, "")
    (pathOk, key)

proc normalize_repo_path*(raw: string, worktree: string = ""): string =
    ## Repo key, or "" when the path is invalid or outside the worktree.
    let classed = classify_repo_path(raw, worktree)
    if classed.kind == pathOk:
        classed.key
    else:
        ""

proc worktree_file*(worktree, key: string): string =
    ## Filesystem path for a stored repo key. "" when the key escapes the worktree.
    var rel = key.replace('\\', '/')
    if rel.startsWith("./"):
        rel = rel[2 .. ^1]
    if rel.len == 0 or rel == ".":
        return worktree
    result = worktree
    for part in rel.split('/'):
        if part.len == 0 or part == ".":
            continue
        if part == "..":
            return ""
        result = result / part

proc normalize_bare_repo_path*(raw: string): tuple[kind: PathClass, key: string] =
    ## Pure, CWD-independent repo-relative path validator for bare repos and HTTP APIs.
    ## Rejects NUL bytes, absolute prefixes, drive letters, `..`, `.Forrest`, and `.git`.
    if '\0' in raw:
        return (pathInvalid, "")
    let unified = raw.replace('\\', '/')
    if unified.len == 0 or unified == "." or unified == "./":
        return (pathOk, ".")
    if unified[0] == '/' or drive_prefix(unified).len > 0:
        return (pathInvalid, "")
    var parts: seq[string] = @[]
    for seg in unified.split('/'):
        if seg.len == 0 or seg == ".":
            continue
        let low = seg.toLowerAscii
        if seg == ".." or low == ".forrest" or low == ".git":
            return (pathInvalid, "")
        parts.add(seg)
    if parts.len == 0:
        return (pathOk, ".")
    (pathOk, "./" & parts.join("/"))

proc user_path_key*(raw, worktree: string): tuple[key, error: string] =
    ## Maps one CLI path to a repo key. An empty raw path is no filter.
    if raw.len == 0:
        return ("", "")
    let classed = classify_repo_path(raw, worktree)
    if classed.kind == pathInvalid:
        return ("", "path is invalid: " & raw)
    if classed.kind == pathOutside:
        return ("", "path is outside the repository: " & raw)
    (classed.key, "")

proc repo_path_key*(raw, repoDir: string): tuple[key, error: string] =
    ## Maps a path to a repo key using bare-relative rules for bare repos and worktree rules otherwise.
    if raw.len == 0:
        return ("", "")
    if is_bare_repo(repoDir):
        let classed = normalize_bare_repo_path(raw)
        if classed.kind != pathOk:
            return ("", "path is invalid: " & raw)
        return (classed.key, "")
    user_path_key(raw, worktree_root(repoDir))

proc user_path_keys*(raws: seq[string], worktree: string): tuple[keys: seq[string], error: string] =
    result.keys = @[]
    for raw in raws:
        let one = user_path_key(raw, worktree)
        if one.error.len > 0:
            return (@[], one.error)
        if one.key.len > 0:
            result.keys.add(one.key)

proc repo_path_keys*(raws: seq[string], repoDir: string): tuple[keys: seq[string], error: string] =
    result.keys = @[]
    for raw in raws:
        let one = repo_path_key(raw, repoDir)
        if one.error.len > 0:
            return (@[], one.error)
        if one.key.len > 0:
            result.keys.add(one.key)

proc path_is_under*(dir, path: string): bool =
    if dir == "." or dir == "./":
        return true
    var d = dir.replace('\\', '/')
    var p = path.replace('\\', '/')
    if d.startsWith("./"):
        d = d[2 .. ^1]
    if p.startsWith("./"):
        p = p[2 .. ^1]
    p == d or p.startsWith(d & "/")

proc resolve_repo_path*(objectMapKeys: seq[string], raw: string, worktree: string): string =
    let norm = normalize_repo_path(raw, worktree)
    if norm.len > 0 and norm in objectMapKeys:
        return norm
    let slash = raw.replace('\\', '/')
    if slash in objectMapKeys:
        return slash
    if raw in objectMapKeys:
        return raw
    if norm.len > 0:
        return norm
    slash

type
    WalkItem* = object
        path*: string
        isDir*: bool

proc remove_empty_parents*(worktree, filePath: string) =
    ## Removes empty parent directories of `filePath` strictly inside `worktree`.
    let root = canonical_path(worktree)
    var dir = parentDir(canonical_path(filePath))
    while dir.len > 0 and dir != root and isRelativeTo(dir, root):
        if not dirExists(dir):
            break
        var hasEntry = false
        for kind, path in walkDir(dir):
            discard kind
            discard path
            hasEntry = true
            break
        if hasEntry:
            break
        try:
            removeDir(dir)
        except CatchableError:
            break
        dir = parentDir(dir)

proc walk_worktree*(root: string): tuple[files, dirs: seq[string]] =
    ## Files and directories under `root`, not descending into `.Forrest` or `.git`.
    var pending = @[root]
    while pending.len > 0:
        let dir = pending.pop()
        if not dirExists(dir):
            continue
        for kind, path in walkDir(dir):
            let base = extractFilename(path)
            if base == ".Forrest" or base == ".git":
                continue
            if kind == pcDir:
                result.dirs.add(path)
                pending.add(path)
            else:
                result.files.add(path)
