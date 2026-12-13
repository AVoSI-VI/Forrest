## Test-only pause points. Inactive unless `FORREST_CRASH_AT` is set.
## A timed benchmark never sets it, so the hot path is one cached flag.

import std/os

type
    CrashAt* = enum
        caNone, caBeforeCommit, caAfterBatch, caAfterRef, caDuringGrowth

var
    crashLoaded = false
    crashOn = false
    crashFired = false
    crashArmed = caNone
    crashSentinel = ""

proc load_crash() =
    crashLoaded = true
    crashSentinel = getEnv("FORREST_CRASH_SENTINEL")
    case getEnv("FORREST_CRASH_AT")
    of "before-commit":
        crashArmed = caBeforeCommit
        crashOn = true
    of "after-batch":
        crashArmed = caAfterBatch
        crashOn = true
    of "after-ref":
        crashArmed = caAfterRef
        crashOn = true
    of "during-growth":
        crashArmed = caDuringGrowth
        crashOn = true
    else:
        discard

proc crash_label(point: CrashAt): string =
    case point
    of caBeforeCommit: "before-commit"
    of caAfterBatch: "after-batch"
    of caAfterRef: "after-ref"
    of caDuringGrowth: "during-growth"
    of caNone: ""

proc pause_crash*(point: CrashAt) {.gcsafe.} =
    ## Writes `FORREST_CRASH_SENTINEL` and sleeps so a parent can `SIGKILL` this process.
    ## Fires once. Unset, this returns after a single cached flag check.
    {.cast(gcsafe).}:
        if not crashLoaded:
            load_crash()
        if not crashOn or crashFired or crashArmed != point or point == caNone:
            return
        crashFired = true
        if crashSentinel.len > 0:
            try:
                writeFile(crashSentinel, crash_label(point) & "\n")
            except CatchableError:
                discard
        sleep(30_000)
