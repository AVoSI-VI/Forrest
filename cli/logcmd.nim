import std/[algorithm, sets, strutils, tables]

import diffcmd, commitbase
import ../lib/[repopath, serializeinteractions]
import ../TYPEDEFS/[commitObj, tagObj]

type
    WalkNode = object
        commit: COMMIT

proc touches(commit: COMMIT, key: string): bool =
    if key.len == 0:
        return true
    for path in commit.changes.keys:
        if path_is_under(key, path):
            return true
    false

proc load_graph(start, repo: string): tuple[nodes: Table[string, WalkNode], error: string] =
    result.nodes = initTable[string, WalkNode]()
    var pending = @[start]
    while pending.len > 0:
        let oid = pending.pop()
        if oid.len == 0 or result.nodes.hasKey(oid):
            continue
        let loaded = load_commit(oid, repo)
        if loaded.error.len > 0:
            return (result.nodes, loaded.error)
        result.nodes[oid] = WalkNode(commit: loaded.commit)
        for parent in loaded.commit.parents:
            pending.add(parent)

proc take_ready(ready: var seq[string], nodes: Table[string, WalkNode]): string =
    var best = 0
    for i in 1 ..< ready.len:
        let ts = nodes[ready[i]].commit.timestamp
        let bestTs = nodes[ready[best]].commit.timestamp
        if ts > bestTs:
            best = i
    result = ready[best]
    ready.delete(best)

proc under_limit(count, limit: int): bool =
    limit == 0 or count < limit

proc walk_commits(start, repo, pathKey: string, limit: int): tuple[items: seq[tuple[oid: string, commit: COMMIT]], error: string] =
    ## Children before parents. Among ready commits, the newest timestamp is next.
    let graph = load_graph(start, repo)
    if graph.error.len > 0:
        return (@[], graph.error)
    var childCount = initTable[string, int]()
    for oid in graph.nodes.keys:
        childCount[oid] = 0
    for node in graph.nodes.values:
        for parent in node.commit.parents:
            if childCount.hasKey(parent):
                childCount[parent] += 1
    var ready: seq[string] = @[]
    for oid, count in childCount.pairs:
        if count == 0:
            ready.add(oid)
    var emitted = initHashSet[string]()
    while ready.len > 0 and under_limit(result.items.len, limit):
        let oid = take_ready(ready, graph.nodes)
        if oid in emitted:
            continue
        emitted.incl(oid)
        if touches(graph.nodes[oid].commit, pathKey):
            result.items.add((oid, graph.nodes[oid].commit))
        for parent in graph.nodes[oid].commit.parents:
            if not childCount.hasKey(parent):
                continue
            childCount[parent] -= 1
            if childCount[parent] == 0:
                ready.add(parent)
    if under_limit(result.items.len, limit) and emitted.len < graph.nodes.len:
        var rest: seq[string] = @[]
        for oid in graph.nodes.keys:
            if oid notin emitted:
                rest.add(oid)
        rest.sort(proc (a, b: string): int =
            cmp(graph.nodes[b].commit.timestamp, graph.nodes[a].commit.timestamp))
        for oid in rest:
            if not under_limit(result.items.len, limit):
                break
            if touches(graph.nodes[oid].commit, pathKey):
                result.items.add((oid, graph.nodes[oid].commit))

proc subject_of(message: string): string =
    let trimmed = message.strip()
    if trimmed.len == 0:
        return ""
    trimmed.splitLines()[0].strip()

proc short_oid(oid: string): string =
    if oid.len > 8: oid[0 .. 7] else: oid

proc oneline_line(oid: string, commit: COMMIT): string =
    let subject = subject_of(commit.commitMessage)
    if subject.len == 0:
        short_oid(oid) & "\n"
    else:
        short_oid(oid) & " " & subject & "\n"

proc format_message(message: string): string =
    let lines = message.splitLines()
    if lines.len == 0:
        return "\n"
    for line in lines:
        result.add("    ")
        result.add(line)
        result.add("\n")
    result.add("\n")

proc format_header(oid: string, commit: COMMIT): string =
    result = "commit " & oid & "\n"
    result.add("Author: " & commit.authorName & " <" & commit.authorEmail & ">\n")
    result.add("Date:   " & commit.timestamp & "\n")
    if commit.parents.len == 0:
        result.add("Parents: (none)\n")
    else:
        result.add("Parents: " & commit.parents.join(" ") & "\n")
    result.add("\n")
    result.add(format_message(commit.commitMessage))

proc fail(message: string) =
    echo message
    quit(QuitFailure)

proc run_log*(oid: string, limit: int, oneline, stat: bool, path: string) =
    if limit < 0:
        fail("invalid limit")
    let repo = open_repo()
    let key = user_path_key(path, worktree_root(repo))
    if key.error.len > 0:
        fail(key.error)
    let loaded = load_ref(oid, repo)
    if loaded.error == "no commits":
        echo "no commits"
        return
    if loaded.error.len > 0:
        fail(loaded.error)
    let walked = walk_commits(loaded.oid, repo, key.key, limit)
    if walked.error.len > 0:
        fail(walked.error)
    var filters: seq[string] = @[]
    if key.key.len > 0:
        filters.add(key.key)
    for item in walked.items:
        if oneline:
            stdout.write(oneline_line(item.oid, item.commit))
        else:
            stdout.write(format_header(item.oid, item.commit))
        if stat:
            let rendered = render_commit(repo, item.commit, filters)
            if rendered.stat.len > 0:
                stdout.write(rendered.stat)
                stdout.write("\n")

proc format_tag_header(name: string, tag: TagObj): string =
    result = "tag " & name & "\n"
    result.add("Tagger: " & tag.tagger & "\n")
    result.add("Date:   " & tag.timestamp & "\n\n")
    result.add(format_message(tag.message))

proc run_show*(oid: string) =
    let repo = open_repo()
    let loaded = load_ref(oid, repo)
    if loaded.error.len > 0:
        fail(loaded.error)
    let trimmed = oid.strip()
    if trimmed.len > 0:
        let tags = return_tags_as_table(repo)
        if tags.hasKey(trimmed) and tags[trimmed].annotated:
            stdout.write(format_tag_header(trimmed, tags[trimmed]))
    stdout.write(format_header(loaded.oid, loaded.commit))
    let rendered = render_commit(repo, loaded.commit, @[])
    if rendered.body.len > 0:
        stdout.write(rendered.body)
