import std/tables

import indexObj

type
    StashObj* = object
        id*: string
        message*: string
        branch*: string
        baseOid*: string
        timestamp*: string
        index*: Table[string, IndexEntry]
        worktreeFiles*: Table[string, string]
        worktreeModes*: Table[string, string]
        worktreeDeleted*: seq[string]
        untrackedFiles*: Table[string, string]
        untrackedModes*: Table[string, string]
