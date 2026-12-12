import std/[sets, strutils, tables]

import diffcmd, commitbase, treediff
import ../lib/[repopath, serializeinteractions]
import ../TYPEDEFS/[commitObj, tagObj]

type
    FrontierItem = object
        oid: string
        commit: COMMIT

proc take_newest(frontier: var seq[FrontierItem]): FrontierItem {.gcsafe.} =
    var best = 0
    for i in 1 ..< frontier.len:
        if frontier[i].commit.timestamp > frontier[best].commit.timestamp:
            best = i
    result = frontier[best]
    frontier.delete(best)

proc under_limit(count, limit: int): bool {.inline, gcsafe.} =
    limit == 0 or count < limit

proc walk_commits*(start, repo, pathKey: string, limit: int): tuple[items: seq[tuple[oid: string, commit: COMMIT]], error: string] {.gcsafe.} =
    ## Lazily streams commits reachable from `start` up to `limit` without loading the
    ## entire ancestor graph upfront. Children are emitted before their parents, picking
    ## the newest timestamp among ready frontier commits.
    let first = load_commit(start, repo)
    if first.error.len > 0:
        return (@[], first.error)
    var frontier = @[FrontierItem(oid: start, commit: first.commit)]
    var seen = initHashSet[string]()
    seen.incl(start)
    while frontier.len > 0 and under_limit(result.items.len, limit):
        let cur = take_newest(frontier)
        if tree_touches_path(repo, cur.commit, pathKey):
            result.items.add((cur.oid, cur.commit))
            if not under_limit(result.items.len, limit):
                break
        for parent in cur.commit.parents:
            if parent.len == 0 or parent in seen:
                continue
            seen.incl(parent)
            let pLoaded = load_commit(parent, repo)
            if pLoaded.error.len > 0:
                return (result.items, pLoaded.error)
            frontier.add(FrontierItem(oid: parent, commit: pLoaded.commit))

proc short_oid(oid: string): string =
    if oid.len > 8: oid[0 .. 7] else: oid

proc oneline_line(oid: string, commit: COMMIT): string =
    let subject = commit_subject(commit.commitMessage)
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
