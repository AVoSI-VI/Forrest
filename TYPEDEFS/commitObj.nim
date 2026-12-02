import std/tables

type
    COMMIT* = object
        commitMessage*: string
        authorName*: string
        authorEmail*: string
        timestamp*: string
        commitContent*: Table[string, seq[string]]
        changes*: Table[string, seq[string]]
        parents*: seq[string]
