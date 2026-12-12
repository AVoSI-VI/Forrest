import std/[os, strutils]

import ../TYPEDEFS/indexObj
import binio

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
        if seg == ".." or is_reserved_vcs_segment(seg):
            return ""
        parts.add(seg)
    if parts.len == 0:
        return "."
    "./" & parts.join("/")

proc has_symlink_ancestor*(worktree, key: string): bool =
    ## True when any intermediate directory component strictly inside `worktree`
    ## before the final segment of `key` is a symlink.
    var rel = if '\\' in key: key.replace('\\', '/') else: key
    let startPos = if rel.len >= 2 and rel[0] == '.' and rel[1] == '/': 2 else: 0
    if rel.len - startPos <= 1:
        return false
    var cur = worktree
    var i = startPos
    while i < rel.len:
        var j = i
        while j < rel.len and rel[j] != '/':
            inc j
        if j >= rel.len:
            break
        if j > i and not (j - i == 1 and rel[i] == '.'):
            cur = cur / rel[i ..< j]
            if symlinkExists(cur):
                return true
        i = j + 1
    false

proc map_to_root(lexAbs, root, rawRoot: string): string =
    ## Maps a lexically normalized absolute path into `root` without dereferencing
    ## symlinks inside `root`, while still resolving external aliases to `root`.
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

proc classify_with_roots(raw, root, rawRoot, rootDrive, cwd: string): tuple[kind: PathClass, key: string] =
    if raw.len == 0 or '\0' in raw:
        return (pathInvalid, "")
    let unified = if '\\' in raw: raw.replace('\\', '/') else: raw
    if '\0' in unified:
        return (pathInvalid, "")
    let rawDrive = drive_prefix(unified)
    if rawDrive.len > 0 and rawDrive != rootDrive:
        return (pathInvalid, "")
    let lexAbs = if is_abs_unified(unified): normalizedPath(unified)
                 else: normalizedPath(cwd / unified)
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

proc classify_repo_path*(raw: string, worktree: string = ""): tuple[kind: PathClass, key: string] =
    ## Maps a user path to a `./relative/path` key using forward slashes.
    if raw.len == 0 or '\0' in raw:
        return (pathInvalid, "")
    let rawRoot = normalizedPath(absolutePath(if worktree.len == 0: getCurrentDir() else: worktree))
    let root = canonical_path(rawRoot)
    let rootDrive = drive_prefix(root.replace('\\', '/'))
    let cwd = if is_abs_unified(if '\\' in raw: raw.replace('\\', '/') else: raw): ""
              else: canonical_path(getCurrentDir())
    classify_with_roots(raw, root, rawRoot, rootDrive, cwd)

proc normalize_repo_path*(raw: string, worktree: string = ""): string =
    let classed = classify_repo_path(raw, worktree)
    if classed.kind == pathOk: classed.key else: ""

proc worktree_file*(worktree, key: string): string =
    ## Filesystem path for a stored repo key. "" when the key escapes the worktree.
    let rel = if '\\' in key: key.replace('\\', '/') else: key
    let off = if rel.len >= 2 and rel[0] == '.' and rel[1] == '/': 2 else: 0
    let rem = rel.len - off
    if rem == 0 or (rem == 1 and rel[off] == '.'):
        return worktree
    result = worktree
    var i = off
    while i < rel.len:
        var j = i
        while j < rel.len and rel[j] != '/':
            inc j
        let segLen = j - i
        if segLen > 0 and not (segLen == 1 and rel[i] == '.'):
            if segLen == 2 and rel[i] == '.' and rel[i + 1] == '.':
                return ""
            result = result / rel[i ..< j]
        i = j + 1

proc worktree_entry_exists*(worktree, key: string): bool =
    if has_symlink_ancestor(worktree, key):
        return false
    let native = worktree_file(worktree, key)
    native.len > 0 and entry_exists(native)

proc normalize_bare_repo_path*(raw: string): tuple[kind: PathClass, key: string] =
    ## Pure, CWD-independent repo-relative path validator for bare repos and HTTP APIs.
    if '\0' in raw:
        return (pathInvalid, "")
    let unified = if '\\' in raw: raw.replace('\\', '/') else: raw
    if unified.len == 0 or unified == "." or unified == "./":
        return (pathOk, ".")
    if unified[0] == '/' or drive_prefix(unified).len > 0:
        return (pathInvalid, "")
    let key = key_from_relative(unified)
    if key.len == 0: (pathInvalid, "") else: (pathOk, key)

proc classed_to_key_err(classed: tuple[kind: PathClass, key: string],
        raw: string): tuple[key, error: string] {.inline.} =
    if classed.kind == pathInvalid: ("", "path is invalid: " & raw)
    elif classed.kind == pathOutside: ("", "path is outside the repository: " & raw)
    else: (classed.key, "")

proc user_path_key*(raw, worktree: string): tuple[key, error: string] =
    if raw.len == 0: ("", "") else: classed_to_key_err(classify_repo_path(raw, worktree), raw)

proc repo_path_key*(raw, repoDir: string): tuple[key, error: string] =
    if raw.len == 0:
        return ("", "")
    if is_bare_repo(repoDir):
        return classed_to_key_err(normalize_bare_repo_path(raw), raw)
    user_path_key(raw, worktree_root(repoDir))

proc user_path_keys*(raws: seq[string], worktree: string): tuple[keys: seq[string], error: string] =
    result.keys = @[]
    if raws.len == 0:
        return
    let rawRoot = normalizedPath(absolutePath(if worktree.len == 0: getCurrentDir() else: worktree))
    let root = canonical_path(rawRoot)
    let rootDrive = drive_prefix(root.replace('\\', '/'))
    let cwd = canonical_path(getCurrentDir())
    for raw in raws:
        if raw.len == 0: continue
        let one = classed_to_key_err(classify_with_roots(raw, root, rawRoot, rootDrive, cwd), raw)
        if one.error.len > 0: return (@[], one.error)
        if one.key.len > 0: result.keys.add(one.key)

proc repo_path_keys*(raws: seq[string], repoDir: string): tuple[keys: seq[string], error: string] =
    if is_bare_repo(repoDir):
        result.keys = @[]
        for raw in raws:
            if raw.len == 0: continue
            let one = classed_to_key_err(normalize_bare_repo_path(raw), raw)
            if one.error.len > 0: return (@[], one.error)
            if one.key.len > 0: result.keys.add(one.key)
        return
    user_path_keys(raws, worktree_root(repoDir))

proc path_is_under*(dir, path: string): bool {.gcsafe.} =
    if dir == "." or dir == "./":
        return true
    if '\\' notin dir and '\\' notin path:
        let dOff = if dir.len >= 2 and dir[0] == '.' and dir[1] == '/': 2 else: 0
        let dLen = dir.len - dOff
        if dLen == 0 or (dLen == 1 and dir[dOff] == '.'):
            return true
        let pOff = if path.len >= 2 and path[0] == '.' and path[1] == '/': 2 else: 0
        let pLen = path.len - pOff
        if pLen < dLen:
            return false
        if not equalMem(unsafeAddr dir[dOff], unsafeAddr path[pOff], dLen):
            return false
        return pLen == dLen or path[pOff + dLen] == '/'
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
                discard kind; discard path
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
    let startNative = worktree_file(root, startKey)
    if startNative.len == 0 or not is_real_dir(startNative):
        return
    var pending = @[(native: startNative, key: startKey)]
    while pending.len > 0:
        let cur = pending.pop()
        try:
            for kind, path in walkDir(cur.native):
                let base = extractFilename(path)
                if is_reserved_vcs_segment(base):
                    continue
                let entryKey = join_repo_key(cur.key, base)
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
    let walked = walk_worktree_entries(root)
    for item in walked.entries:
        result.files.add(item.native)
    for d in walked.dirs:
        result.dirs.add(d.native)
