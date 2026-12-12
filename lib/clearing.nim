import std/[os, sets, strutils, tables]

import binio, headcache, repopath, serializeinteractions, treestore
import ../TYPEDEFS/indexObj

const
    MaxGlobSteps = 10_000

type
    Rule = object
        negated: bool
        dirOnly: bool
        segments: seq[string]
    ClearingMatcher* = object
        rules: seq[Rule]
        tracked: HashSet[string]
        trackedDirs*: HashSet[string]
        hasNegation*: bool

proc strip_dot_slash(path: string): string =
    var p = if '\\' in path: path.replace('\\', '/') else: path
    if p == "." or p == "./":
        return ""
    if p.startsWith("./"):
        return p[2 .. ^1]
    p

proc has_builtin(path: string): bool {.inline.} =
    var i = 0
    while i < path.len:
        var j = i
        while j < path.len and path[j] != '/' and path[j] != '\\':
            inc j
        let segLen = j - i
        if segLen in {4, 8} and path[i] == '.':
            if is_reserved_vcs_segment(path[i ..< j]):
                return true
        i = j + 1
    false

proc trim_rule(line: string): string =
    var i = line.len - 1
    while i >= 0 and line[i] in {' ', '\t', '\r'}:
        var slashes = 0
        var j = i - 1
        while j >= 0 and line[j] == '\\':
            inc slashes
            dec j
        if (slashes mod 2) == 1:
            break
        dec i
    if i < 0:
        return ""
    line[0 .. i]

proc has_unescaped_slash(body: string): bool =
    var i = 0
    while i < body.len:
        if body[i] == '\\' and i + 1 < body.len:
            i += 2
            continue
        if body[i] == '/':
            return true
        inc i
    false

proc split_pattern(body: string): seq[string] =
    result = @[]
    var current = ""
    var i = 0
    while i < body.len:
        if body[i] == '\\' and i + 1 < body.len:
            current.add('\\')
            current.add(body[i + 1])
            i += 2
            continue
        if body[i] == '/':
            result.add(current)
            current = ""
            inc i
            continue
        current.add(body[i])
        inc i
    result.add(current)

proc parse_rule(raw: string): tuple[ok: bool, rule: Rule] =
    let line = trim_rule(raw)
    if line.len == 0 or line[0] == '#':
        return (false, Rule())
    var body = line
    var negated = false
    if body[0] == '!':
        negated = true
        body = if body.len == 1: "" else: body[1 .. ^1]
    if body.len == 0:
        return (false, Rule())
    var dirOnly = false
    if body[^1] == '/':
        var slashes = 0
        var j = body.len - 2
        while j >= 0 and body[j] == '\\':
            inc slashes
            dec j
        if (slashes mod 2) == 0:
            dirOnly = true
            body = if body.len == 1: "" else: body[0 .. ^2]
    if body.len == 0:
        return (false, Rule())
    var anchored = false
    if body[0] == '/':
        anchored = true
        body = if body.len == 1: "" else: body[1 .. ^1]
    elif has_unescaped_slash(body):
        anchored = true
    if body.len == 0:
        return (false, Rule())
    var segments = split_pattern(body)
    if not anchored:
        segments = @["**"] & segments
    (true, Rule(negated: negated, dirOnly: dirOnly, segments: segments))

proc load_rules(path: string): seq[Rule] =
    result = @[]
    if not fileExists(path):
        return
    for raw in readFile(path).splitLines():
        let parsed = parse_rule(raw)
        if parsed.ok:
            result.add(parsed.rule)

proc build_tracked_dirs*(tracked: HashSet[string]): HashSet[string] =
    ## Builds the set of all ancestor directory keys (`"."`, `"./a"`, `"./a/b"`, ...)
    ## containing at least one tracked entry.
    result = initHashSet[string]()
    result.incl(".")
    for key in tracked:
        let cur = strip_dot_slash(key)
        var i = 0
        while i < cur.len:
            if cur[i] == '/' and i > 0:
                result.incl("./" & cur[0 ..< i])
            inc i

proc build_tracked_dirs*(tracked: openArray[string]): HashSet[string] =
    var s = initHashSet[string](max(16, tracked.len))
    for key in tracked:
        s.incl(key)
    build_tracked_dirs(s)

proc has_clearing_file*(repoDir: string): bool =
    fileExists(parentDir(resolve_repo_dir(repoDir)) / ".clearing")

proc load_clearing_from*(repoDir: string, trackedKeys: HashSet[string]): ClearingMatcher =
    ## Builds a `.clearing` matcher from a preloaded set of tracked `./...` keys
    ## without re-reading `index.bin`, `Forrest.json`, or `deleted.json`.
    result.rules = load_rules(parentDir(resolve_repo_dir(repoDir)) / ".clearing")
    result.hasNegation = false
    if result.rules.len == 0:
        return
    for r in result.rules:
        if r.negated:
            result.hasNegation = true
            break
    result.tracked = initHashSet[string](max(16, trackedKeys.len))
    for key in trackedKeys:
        let s = strip_dot_slash(key)
        if s.len > 0:
            result.tracked.incl(s)
    result.trackedDirs = build_tracked_dirs(trackedKeys)

proc load_clearing*(repoDir: string): ClearingMatcher =
    ## One matcher for one repository. No process-wide cache, so callers stay thread-safe.
    if not has_clearing_file(repoDir):
        return ClearingMatcher()
    let index = return_index_as_table(repoDir)
    var trackedKeys = initHashSet[string]()
    let head = load_head_commit_raw(repoDir)
    if head.ok:
        if head.commit.treeOid.len > 0:
            let ht = load_or_build_headtree(repoDir, head.commit.treeOid)
            trackedKeys = initHashSet[string](max(16, ht.entries.len + index.len))
            for e in ht.entries:
                if index.hasKey(e.path) and index[e.path].action == actionDelete:
                    continue
                trackedKeys.incl(e.path)
        else:
            for leaf in walk_commit_entries(repoDir, head.commit):
                if index.hasKey(leaf.path) and index[leaf.path].action == actionDelete:
                    continue
                trackedKeys.incl(leaf.path)
    else:
        let deleted = toHashSet(return_deleted(repoDir))
        for key in return_forrest_as_table(repoDir).keys():
            if key in deleted:
                continue
            if index.hasKey(key) and index[key].action == actionDelete:
                continue
            trackedKeys.incl(key)
    for key, entry in index.pairs:
        if entry.action == actionAdd:
            trackedKeys.incl(key)
    load_clearing_from(repoDir, trackedKeys)

proc class_matches(pat: string, start: int, ch: char): tuple[parsed: bool, matched: bool, next: int] =
    var i = start + 1
    if i >= pat.len:
        return (false, false, start)
    var negated = false
    if pat[i] == '!' or pat[i] == '^':
        negated = true
        inc i
    var matched = false
    var saw = false
    while i < pat.len and pat[i] != ']':
        var lo = pat[i]
        if lo == '\\' and i + 1 < pat.len:
            lo = pat[i + 1]
            i += 2
        else:
            inc i
        if i < pat.len and pat[i] == '-' and i + 1 < pat.len and pat[i + 1] != ']':
            var hi = pat[i + 1]
            if hi == '\\' and i + 2 < pat.len:
                hi = pat[i + 2]
                i += 3
            else:
                i += 2
            if ch >= lo and ch <= hi:
                matched = true
            saw = true
        else:
            if ch == lo:
                matched = true
            saw = true
    if i >= pat.len or pat[i] != ']' or not saw:
        return (false, false, start)
    if negated:
        matched = not matched
    (true, matched, i + 1)

proc match_one(pat, text: string, pi, ti: int, steps: var int): bool =
    inc steps
    if steps > MaxGlobSteps:
        return false
    if pi == pat.len:
        return ti == text.len
    if pat[pi] == '\\':
        if pi + 1 >= pat.len:
            return false
        if ti < text.len and text[ti] == pat[pi + 1]:
            return match_one(pat, text, pi + 2, ti + 1, steps)
        return false
    if pat[pi] == '*':
        var nextPi = pi + 1
        while nextPi < pat.len and pat[nextPi] == '*':
            inc nextPi
        if match_one(pat, text, nextPi, ti, steps):
            return true
        if ti < text.len and match_one(pat, text, pi, ti + 1, steps):
            return true
        return false
    if ti == text.len:
        return false
    if pat[pi] == '?':
        return match_one(pat, text, pi + 1, ti + 1, steps)
    if pat[pi] == '[':
        let cls = class_matches(pat, pi, text[ti])
        if not cls.parsed:
            if text[ti] == '[':
                return match_one(pat, text, pi + 1, ti + 1, steps)
            return false
        if not cls.matched:
            return false
        return match_one(pat, text, cls.next, ti + 1, steps)
    if text[ti] == pat[pi]:
        return match_one(pat, text, pi + 1, ti + 1, steps)
    false

proc match_segments(pats: seq[string], segs: openArray[string], pi, si: int, steps: var int): bool =
    inc steps
    if steps > MaxGlobSteps:
        return false
    if pi == pats.len:
        return si == segs.len
    if pats[pi] == "**":
        if match_segments(pats, segs, pi + 1, si, steps):
            return true
        if si < segs.len and match_segments(pats, segs, pi, si + 1, steps):
            return true
        return false
    if si == segs.len:
        return false
    var segSteps = 0
    if not match_one(pats[pi], segs[si], 0, 0, segSteps):
        return false
    match_segments(pats, segs, pi + 1, si + 1, steps)

proc rules_ignore(rules: seq[Rule], segs: openArray[string], isDir: bool): bool =
    # Evaluate from last rule to first so the winning rule short-circuits immediately.
    for r in countdown(rules.high, 0):
        let rule = rules[r]
        if rule.dirOnly and not isDir:
            continue
        var steps = 0
        if match_segments(rule.segments, segs, 0, 0, steps):
            return not rule.negated
    false

proc is_ignored*(matcher: ClearingMatcher, path: string, isDir: bool): bool =
    if has_builtin(path):
        return true
    if matcher.rules.len == 0:
        return false
    let stripped = strip_dot_slash(path)
    if stripped.len == 0 or stripped in matcher.tracked:
        return false
    let segs = stripped.split('/')
    if segs.len > 1:
        for i in 0 ..< segs.len - 1:
            if rules_ignore(matcher.rules, segs.toOpenArray(0, i), true):
                return true
    rules_ignore(matcher.rules, segs, isDir)

proc should_prune_dir*(matcher: ClearingMatcher, dirKey: string): bool =
    ## True when an entire directory subtree can be skipped during worktree walk.
    if matcher.rules.len == 0 or matcher.hasNegation:
        return false
    if dirKey.len == 0 or dirKey == "." or dirKey == "./":
        return false
    if dirKey in matcher.trackedDirs:
        return false
    is_ignored(matcher, dirKey, true)
