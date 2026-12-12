type
    IndexEntry* = object
        action*: string
        oid*: string
        mode*: string

const
    actionAdd* = "add"
    actionDelete* = "delete"
    modeRegular* = "100644"
    modeSymlink* = "120000"

proc normalize_mode*(mode: string): string {.gcsafe.} =
    if mode == modeSymlink:
        return modeSymlink
    modeRegular

proc is_symlink_mode*(mode: string): bool {.gcsafe.} =
    mode == modeSymlink
