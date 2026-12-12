import std/tables

import indexObj

const
    MaxInlineCommitChanges* = 1024

type
    COMMIT* = object
        commitMessage*: string
        authorName*: string
        authorEmail*: string
        timestamp*: string
        treeOid*: string
        changedCount*: int
        commitContent*: Table[string, seq[string]]
        changes*: Table[string, seq[string]]
        modes*: Table[string, string]
        parents*: seq[string]

proc is_v2_commit*(c: COMMIT): bool {.inline, gcsafe.} =
    c.treeOid.len > 0

proc commit_changed_count*(c: COMMIT): int {.inline, gcsafe.} =
    if c.changes.len > 0: c.changes.len else: c.changedCount

proc mode_of*(modes: Table[string, string], path: string): string {.gcsafe.} =
    if modes.hasKey(path):
        return normalize_mode(modes[path])
    modeRegular

proc commit_mode_of*(c: COMMIT, path: string): string {.gcsafe.} =
    mode_of(c.modes, path)
