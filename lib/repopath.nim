import std/[os, strutils]

import ../TYPEDEFS/indexObj

when defined(windows):
    import std/widestrs

    proc getLongPathNameW(lpszShortPath, lpszLongPath: WideCString,
            cchBuffer: int32): int32 {.stdcall, dynlib: "kernel32",
            importc: "GetLongPathNameW", sideEffect.}

    proc removeDirectoryW(lpPathName: WideCString): int32 {.stdcall,
            dynlib: "kernel32", importc: "RemoveDirectoryW", sideEffect.}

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

    WalkItem* = object
        path*: string
        isDir*: bool

    WalkEntry* = object
        key*: string
        native*: string
        mode*: string

    WalkDirEntry* = object
        key*: string
        native*: string

    WalkResult* = object
        entries*: seq[WalkEntry]
        dirs*: seq[WalkDirEntry]
        errors*: seq[string]

proc entry_exists*(path: string): bool =
    ## True for regular files and any symlink (file, directory, or dangling); false for real dirs.
    symlinkExists(path) or fileExists(path)

proc is_real_dir*(path: string): bool =
    ## True only for real directories, never for symlinks to directories.
    (not symlinkExists(path)) and dirExists(path)

proc remove_worktree_entry*(path: string) =
    ## Removes a regular file or symlink (including directory and dangling symlinks)
    ## without recursing into or touching any symlink target.
    when defined(windows):
        if symlinkExists(path):
            if dirExists(path):
                if removeDirectoryW(newWideCString(path)) != 0'i32:
                    return
            try:
                removeFile(path)
                return
            except CatchableError:
                if removeDirectoryW(newWideCString(path)) != 0'i32:
                    return
                raise
    removeFile(path)

proc remove_dir_safe*(dir: string) =
    ## Recursively removes a real directory while unlinking any nested symlinks
    ## (including directory symlinks) without descending into symlink targets.
    if symlinkExists(dir):
        remove_worktree_entry(dir)
        return
    if not dirExists(dir):
        return
    for kind, path in walkDir(dir):
        if kind == pcDir and not symlinkExists(path):
            remove_dir_safe(path)
        else:
            remove_worktree_entry(path)
    removeDir(dir)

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
    createDir(repoDir / "trees")
    createDir(repoDir / "histories")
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

proc is_abs_unified(unified: string): bool =
    if unified.len == 0:
        return false
    if unified[0] == '/':
        return true
    drive_prefix(unified).len > 0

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

proc has_symlink_ancestor*(worktree, key: string): bool =
    ## True when any intermediate directory component strictly inside `worktree`
    ## before the final segment of `key` is a symlink.
    var rel = key.replace('\\', '/')
    if rel.startsWith("./"):
        rel = rel[2 .. ^1]
    if rel.len == 0 or rel == ".":
        return false
    let parts = rel.split('/')
    if parts.len <= 1:
        return false
    var cur = worktree
    for i in 0 ..< parts.len - 1:
        let seg = parts[i]
        if seg.len == 0 or seg == ".":
            continue
        cur = cur / seg
        if symlinkExists(cur):
            return true
    false

proc map_to_root(lexAbs, root, rawRoot: string): string =
    ## Maps a lexically normalized absolute path into `root` without dereferencing
    ## symlinks inside `root`, while still resolving external aliases to `root`
    ## (such as macOS `/var -> /private/var` or a symlinked worktree root).
    if inside_worktree(lexAbs, root):
        return lexAbs
    if rawRoot != root and inside_worktree(lexAbs, rawRoot):
        let rel = relativePath(lexAbs, rawRoot, '/').replace('\\', '/')
        return if rel == ".": root else: normalizedPath(root / rel)
    var cur = lexAbs
    var tail: seq[string] = @[]
    var bestTailLen = -1
    while cur.len > 0:
        if dirExists(cur) and canonical_path(cur) == root:
            bestTailLen = tail.len
        let (head, name) = splitPath(cur)
        if head.len == 0 or head == cur:
            break
        if name.len > 0:
            tail.add(name)
        when defined(windows):
            if head.len == 2 and head[1] == ':':
                if dirExists(head & "\\") and canonical_path(head & "\\") == root:
                    bestTailLen = tail.len
                break
        cur = head
    if bestTailLen < 0:
        return ""
    var mapped = root
    for i in countdown(bestTailLen - 1, 0):
        mapped = mapped / tail[i]
    normalizedPath(mapped)

proc classify_repo_path*(raw: string, worktree: string = ""): tuple[kind: PathClass, key: string] =
    ## Maps a user path to a `./relative/path` key using forward slashes.
    ##
    ## Canonicalizes only the worktree root and resolves candidate paths lexically
    ## without dereferencing trailing symlinks, rejecting any path that traverses
    ## an intermediate in-repo symlink.
    if raw.len == 0 or '\0' in raw:
        return (pathInvalid, "")
    let rawRoot = normalizedPath(absolutePath(if worktree.len == 0: getCurrentDir() else: worktree))
    let root = canonical_path(rawRoot)
    let unified = raw.replace('\\', '/')
    if '\0' in unified:
        return (pathInvalid, "")
    let rawDrive = drive_prefix(unified)
    let rootDrive = drive_prefix(root.replace('\\', '/'))
    if rawDrive.len > 0 and rawDrive != rootDrive:
        return (pathInvalid, "")
    let lexAbs =
        if is_abs_unified(unified):
            normalizedPath(unified)
        else:
            let cwd = canonical_path(getCurrentDir())
            normalizedPath(cwd / unified)
    let mapped = map_to_root(lexAbs, root, rawRoot)
    if mapped.len == 0 or not inside_worktree(mapped, root):
        return (pathOutside, "")
    let rel = relativePath(mapped, root, '/').replace('\\', '/')
    let key = key_from_relative(rel)
    if key.len == 0:
        return (pathInvalid, "")
    if key != "." and has_symlink_ancestor(root, key):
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

proc worktree_entry_exists*(worktree, key: string): bool =
    ## True when `key` exists as a regular file or symlink in `worktree` without
    ## traversing any intermediate symlink.
    if has_symlink_ancestor(worktree, key):
        return false
    let native = worktree_file(worktree, key)
    native.len > 0 and entry_exists(native)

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

proc remove_empty_parents*(worktree, filePath: string) =
    ## Removes empty parent directories of `filePath` strictly inside `worktree`
    ## without dereferencing `filePath` or traversing symlinks.
    let rawRoot = normalizedPath(absolutePath(worktree))
    let root = canonical_path(rawRoot)
    let parentLex = parentDir(normalizedPath(absolutePath(filePath)))
    var dir = map_to_root(parentLex, root, rawRoot)
    while dir.len > 0 and dir != root and isRelativeTo(dir, root):
        if symlinkExists(dir) or not dirExists(dir):
            break
        var hasEntry = false
        try:
            for kind, path in walkDir(dir):
                discard kind
                discard path
                hasEntry = true
                break
        except CatchableError:
            break
        if hasEntry:
            break
        try:
            removeDir(dir)
        except CatchableError:
            break
        dir = parentDir(dir)

proc walk_worktree_entries*(root: string, startKey: string = ".",
        pruneDir: proc(dirKey: string): bool = nil): WalkResult =
    ## Walks real directories under `root` (starting at `startKey`), yielding
    ## normalized `./...` keys directly without per-file `canonical_path` calls.
    ## File, directory, and dangling symlinks are yielded as leaf `120000` entries
    ## without descending into symlink targets.
    let startNative = worktree_file(root, startKey)
    if startNative.len == 0 or not is_real_dir(startNative):
        return
    var pending = @[(native: startNative, key: startKey)]
    while pending.len > 0:
        let cur = pending.pop()
        if not is_real_dir(cur.native):
            continue
        try:
            for kind, path in walkDir(cur.native):
                let base = extractFilename(path)
                if base == ".Forrest" or base == ".git":
                    continue
                let entryKey = if cur.key == ".": "./" & base else: cur.key & "/" & base
                when defined(posix):
                    if kind == pcDir:
                        if pruneDir != nil and pruneDir(entryKey):
                            continue
                        result.dirs.add(WalkDirEntry(key: entryKey, native: path))
                        pending.add((native: path, key: entryKey))
                    elif kind in {pcLinkToFile, pcLinkToDir}:
                        result.entries.add(WalkEntry(key: entryKey, native: path, mode: modeSymlink))
                    else:
                        result.entries.add(WalkEntry(key: entryKey, native: path, mode: modeRegular))
                else:
                    if kind == pcDir and not symlinkExists(path):
                        if pruneDir != nil and pruneDir(entryKey):
                            continue
                        result.dirs.add(WalkDirEntry(key: entryKey, native: path))
                        pending.add((native: path, key: entryKey))
                    elif kind in {pcLinkToFile, pcLinkToDir} or symlinkExists(path):
                        result.entries.add(WalkEntry(key: entryKey, native: path, mode: modeSymlink))
                    else:
                        result.entries.add(WalkEntry(key: entryKey, native: path, mode: modeRegular))
        except CatchableError as e:
            result.errors.add("cannot read directory " & cur.key & ": " & e.msg)

proc walk_worktree*(root: string): tuple[files, dirs: seq[string]] =
    ## Compatibility wrapper over `walk_worktree_entries`.
    let walked = walk_worktree_entries(root)
    for item in walked.entries:
        result.files.add(item.native)
    for d in walked.dirs:
        result.dirs.add(d.native)
