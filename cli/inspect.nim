import std/[algorithm, os, strutils, tables]

import commitbase, data
import ../lib/[diffengine, linematch, repopath]
import ../TYPEDEFS/[commitObj, indexObj]

type
    FileVersion = object
        text: string
        commitOid: string
        authorName: string
        authorEmail: string
        timestamp: string

    BlameLine* = object
        commitOid*: string
        authorName*: string
        authorEmail*: string
        timestamp*: string
        lineNo*: int
        text*: string

    BlameResult* = object
        path*: string
        refOid*: string
        binary*: bool
        lines*: seq[BlameLine]
        error*: string

    GrepMatch* = object
        path*: string
        lineNo*: int
        text*: string

    GrepResult* = object
        refOid*: string
        matches*: seq[GrepMatch]
        binaryPaths*: seq[string]
        error*: string

proc fail_cli(message: string) =
    echo message
    quit(QuitFailure)

proc tip_of(snapshot: Table[string, seq[string]], path: string): string =
    if (not snapshot.hasKey(path)) or snapshot[path].len == 0:
        return ""
    snapshot[path][^1]

proc text_lines(text: string): seq[string] =
    result = @[]
    for change in diff_lines("", text):
        if change.kind == lineAdded:
            result.add(change.text)

proc file_versions(repo, startOid, path: string): tuple[versions: seq[FileVersion], error: string] =
    result.versions = @[]
    var chain: seq[string] = @[]
    var cur = startOid
    var seen: seq[string] = @[]
    while cur.len > 0 and cur notin seen and chain.len < 100000:
        seen.add(cur)
        chain.add(cur)
        let loaded = load_commit(cur, repo)
        if loaded.error.len > 0:
            return (@[], loaded.error)
        if loaded.commit.parents.len == 0 or loaded.commit.parents[0].len == 0:
            break
        cur = loaded.commit.parents[0]
    var prevTip = ""
    for i in countdown(chain.high, 0):
        let loaded = load_commit(chain[i], repo)
        if loaded.error.len > 0:
            return (@[], loaded.error)
        let tip = tip_of(loaded.commit.commitContent, path)
        if tip.len == 0:
            prevTip = ""
            continue
        if tip == prevTip:
            continue
        var text = ""
        try:
            text = data.get_object(tip, repo)
        except CatchableError:
            return (@[], "blob not found: " & tip)
        result.versions.add(FileVersion(
            text: text,
            commitOid: chain[i],
            authorName: loaded.commit.authorName,
            authorEmail: loaded.commit.authorEmail,
            timestamp: loaded.commit.timestamp))
        prevTip = tip

proc attribute(versions: seq[FileVersion]): seq[tuple[origin: int, text: string]] =
    if versions.len == 0:
        return @[]
    let newest = versions.high
    let lines = text_lines(versions[newest].text)
    var origin = newSeq[int](lines.len)
    var at = newSeq[int](lines.len)
    for i in 0 .. lines.high:
        origin[i] = newest
        at[i] = i
    var fromVer = newest
    for older in countdown(newest - 1, 0):
        let edits = diff_lines(versions[older].text, versions[fromVer].text)
        var newToOld: seq[int] = @[]
        var oldIdx = 0
        for edit in edits:
            case edit.kind
            of lineSame:
                newToOld.add(oldIdx)
                inc oldIdx
            of lineAdded:
                newToOld.add(-1)
            of lineRemoved:
                inc oldIdx
        for i in 0 .. at.high:
            if at[i] < 0 or at[i] >= newToOld.len:
                at[i] = -1
                continue
            let src = newToOld[at[i]]
            if src >= 0:
                at[i] = src
                origin[i] = older
            else:
                at[i] = -1
        fromVer = older
    for i, text in lines:
        result.add((origin[i], text))

proc get_blame*(repoDir, rawPath, refName: string): BlameResult =
    ## Line blame for one tracked path at `refName` (empty means HEAD).
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if repo.len == 0 or not dirExists(repo):
        return BlameResult(error: "not a Forrest repository")
    let selected = repo_path_key(rawPath, repo)
    if selected.error.len > 0:
        return BlameResult(error: selected.error)
    if selected.key.len == 0 or selected.key == ".":
        return BlameResult(error: "path is invalid: " & rawPath)
    let loaded = load_ref(refName, repo)
    if loaded.error.len > 0:
        return BlameResult(error: loaded.error)
    result.path = selected.key
    result.refOid = loaded.oid
    if tip_of(loaded.commit.commitContent, selected.key).len == 0:
        return BlameResult(path: selected.key, refOid: loaded.oid,
            error: "path not found: " & selected.key)
    let history = file_versions(repo, loaded.oid, selected.key)
    if history.error.len > 0:
        return BlameResult(path: selected.key, refOid: loaded.oid, error: history.error)
    if history.versions.len == 0:
        return BlameResult(path: selected.key, refOid: loaded.oid,
            error: "path not found: " & selected.key)
    let finalText = history.versions[^1].text
    if is_binary(finalText):
        result.binary = true
        return
    let blamed = attribute(history.versions)
    var lineNo = 1
    for row in blamed:
        let ver = history.versions[row.origin]
        result.lines.add(BlameLine(
            commitOid: ver.commitOid,
            authorName: ver.authorName,
            authorEmail: ver.authorEmail,
            timestamp: ver.timestamp,
            lineNo: lineNo,
            text: row.text))
        inc lineNo

proc short_oid(oid: string): string =
    if oid.len >= 8: oid[0 .. 7] else: oid

proc format_blame_line*(line: BlameLine): string =
    let author = if line.authorName.len > 0: line.authorName else: "unknown"
    short_oid(line.commitOid) & " (" & author & " " & line.timestamp & " " &
        $line.lineNo & ") " & line.text

proc run_blame*(args: seq[string], refName: string) =
    if args.len != 1:
        fail_cli("blame requires one path")
    let repo = open_repo()
    let blamed = get_blame(repo, args[0], refName)
    if blamed.error.len > 0:
        fail_cli(blamed.error)
    if blamed.binary:
        echo "binary file: " & blamed.path
        return
    for line in blamed.lines:
        echo format_blame_line(line)

proc under_any(filters: seq[string], path: string): bool =
    for filter in filters:
        if path_is_under(filter, path):
            return true
    false

proc line_hit(line, pattern: string, literal, ignoreCase: bool, pat: Pattern): tuple[hit: bool, error: string] =
    if literal:
        if ignoreCase:
            return (toLowerAscii(pattern) in toLowerAscii(line), "")
        return (pattern in line, "")
    let matched = pattern_matches(pat, line)
    (matched.matched, matched.error)

proc run_grep*(repoDir, pattern, refName: string, paths: seq[string] = @[],
        ignoreCase = false, literal = false): GrepResult =
    ## Searches tracked file contents at `refName` (empty means HEAD).
    let repo = if repoDir.len > 0: resolve_repo_dir(repoDir) else: find_repo_dir()
    if repo.len == 0 or not dirExists(repo):
        return GrepResult(error: "not a Forrest repository")
    let loaded = load_ref(refName, repo)
    if loaded.error.len > 0:
        return GrepResult(error: loaded.error)
    result.refOid = loaded.oid
    var filters: seq[string] = @[]
    if paths.len > 0:
        let selected = repo_path_keys(paths, repo)
        if selected.error.len > 0:
            return GrepResult(error: selected.error)
        filters = selected.keys
    var pat: Pattern = nil
    if not literal:
        let compiled = compile_pattern(pattern, ignoreCase)
        if compiled.error.len > 0:
            return GrepResult(error: compiled.error)
        pat = compiled.pat
    var keys: seq[string] = @[]
    for path in loaded.commit.commitContent.keys():
        keys.add(path)
    keys.sort()
    for path in keys:
        if filters.len > 0 and not under_any(filters, path):
            continue
        if is_symlink_mode(commit_mode_of(loaded.commit, path)):
            continue
        let tip = tip_of(loaded.commit.commitContent, path)
        if tip.len == 0:
            continue
        var text = ""
        try:
            text = data.get_object(tip, repo)
        except CatchableError:
            return GrepResult(error: "blob not found: " & tip)
        let lines = text_lines(text)
        if is_binary(text):
            for line in lines:
                let hit = line_hit(line, pattern, literal, ignoreCase, pat)
                if hit.error.len > 0:
                    return GrepResult(error: hit.error)
                if hit.hit:
                    result.binaryPaths.add(path)
                    break
            continue
        var lineNo = 1
        for line in lines:
            let hit = line_hit(line, pattern, literal, ignoreCase, pat)
            if hit.error.len > 0:
                return GrepResult(error: hit.error)
            if hit.hit:
                result.matches.add(GrepMatch(path: path, lineNo: lineNo, text: line))
            inc lineNo
    result.binaryPaths.sort()

proc run_grep_cli*(args: seq[string], ignoreCase, lineNumbers: bool, refName: string, literal: bool) =
    if args.len == 0:
        fail_cli("grep requires a pattern")
    let repo = open_repo()
    let found = run_grep(repo, args[0], refName, args[1 .. ^1], ignoreCase, literal)
    if found.error.len > 0:
        fail_cli(found.error)
    for m in found.matches:
        if lineNumbers:
            echo m.path & ":" & $m.lineNo & ":" & m.text
        else:
            echo m.path & ":" & m.text
    for path in found.binaryPaths:
        echo "Binary file " & path & " matches"
