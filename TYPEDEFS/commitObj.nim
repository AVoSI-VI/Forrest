import std/tables

import indexObj

type
    COMMIT* = object
        commitMessage*: string
        authorName*: string
        authorEmail*: string
        timestamp*: string
        commitContent*: Table[string, seq[string]]
        changes*: Table[string, seq[string]]
        modes*: Table[string, string]
        parents*: seq[string]

proc mode_of*(modes: Table[string, string], path: string): string {.gcsafe.} =
    if modes.hasKey(path):
        return normalize_mode(modes[path])
    modeRegular

proc commit_mode_of*(c: COMMIT, path: string): string {.gcsafe.} =
    mode_of(c.modes, path)
