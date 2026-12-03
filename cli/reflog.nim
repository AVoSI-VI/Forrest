import std/[os, strutils, times]

import jsony

import ../lib/repopath

const
    MaxReflogEntries* = 1000

type
    ReflogEntry* = object
        oldOid*: string
        newOid*: string
        refName*: string
        action*: string
        timestamp*: string

proc reflog_path(repoDir: string): string =
    resolve_repo_dir(repoDir) / "reflog.json"

proc read_reflog*(repoDir: string = ""): seq[ReflogEntry] =
    let path = reflog_path(repoDir)
    if not fileExists(path):
        return @[]
    let raw = readFile(path).strip()
    if raw.len == 0:
        return @[]
    raw.fromJson(seq[ReflogEntry])

proc write_reflog(entries: seq[ReflogEntry], repoDir: string) =
    let path = reflog_path(repoDir)
    let parent = parentDir(path)
    if parent.len > 0:
        createDir(parent)
    writeFile(path, entries.toJson() & "\n")

proc record_reflog*(oldOid, newOid, refName, action: string, repoDir: string = "") =
    ## Appends a reflog entry to `<repoDir>/reflog.json`, keeping the newest `MaxReflogEntries`.
    let repo = resolve_repo_dir(repoDir)
    var entries = read_reflog(repo)
    let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
    entries.add(ReflogEntry(
        oldOid: oldOid,
        newOid: newOid,
        refName: refName,
        action: action,
        timestamp: ts))
    if entries.len > MaxReflogEntries:
        entries = entries[entries.len - MaxReflogEntries .. ^1]
    write_reflog(entries, repo)

proc resolve_reflog_index*(spec, repoDir: string): tuple[oid, error: string] =
    ## Resolves `HEAD@{n}` where `n = 0` is the most recent reflog entry.
    let s = spec.strip()
    if not (s.startsWith("HEAD@{") and s.endsWith("}")):
        return ("", "")
    let inner = s[6 .. ^2]
    var idx: int
    try:
        idx = parseInt(inner)
    except ValueError:
        return ("", "invalid reflog selector: " & spec)
    let entries = read_reflog(repoDir)
    if idx < 0 or idx >= entries.len:
        return ("", "reflog entry not found: " & spec)
    let entry = entries[entries.len - 1 - idx]
    if entry.newOid.len == 0:
        return ("", "reflog entry has no commit: " & spec)
    (entry.newOid, "")

proc short_reflog_oid(oid: string): string =
    if oid.len == 0:
        return "00000000"
    if oid.len > 8:
        return oid[0 .. 7]
    oid

proc run_reflog*(limit: int = 0) =
    if limit < 0:
        echo "invalid limit"
        quit(QuitFailure)
    let repo = find_repo_dir()
    if repo.len == 0:
        echo "not a Forrest repository"
        quit(QuitFailure)
    let entries = read_reflog(repo)
    if entries.len == 0:
        echo "no reflog entries"
        return
    let total = entries.len
    let count = if limit > 0 and limit < total: limit else: total
    for i in 0 ..< count:
        let entry = entries[total - 1 - i]
        echo short_reflog_oid(entry.newOid) & " HEAD@{" & $i & "} " &
            entry.refName & ": " & entry.action & " (" & entry.timestamp & ")"
