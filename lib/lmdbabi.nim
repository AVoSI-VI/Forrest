## Low-level importc binding for vendored LMDB 0.9.36.
## `mdb.c` and `midl.c` compile into the binary; nothing loads liblmdb at runtime.

import std/os

const LmdbDir = currentSourcePath().parentDir().parentDir() / "vendor" / "lmdb"

when defined(windows):
    {.passC: "-I" & LmdbDir.}
    {.passC: "-D_CRT_SECURE_NO_WARNINGS".}
else:
    {.passC: "-I" & LmdbDir.}
    {.passC: "-pthread".}
    {.passL: "-pthread".}

{.compile: LmdbDir / "mdb.c".}
{.compile: LmdbDir / "midl.c".}

type
    MdbVal* {.importc: "MDB_val", header: "lmdb.h", bycopy.} = object
        mv_size*: csize_t
        mv_data*: pointer

    MdbStat* {.importc: "MDB_stat", header: "lmdb.h", bycopy.} = object
        ms_psize*: cuint
        ms_depth*: cuint
        ms_branch_pages*: csize_t
        ms_leaf_pages*: csize_t
        ms_overflow_pages*: csize_t
        ms_entries*: csize_t

    MdbEnvInfo* {.importc: "MDB_envinfo", header: "lmdb.h", bycopy.} = object
        me_mapaddr*: pointer
        me_mapsize*: csize_t
        me_last_pgno*: csize_t
        me_last_txnid*: csize_t
        me_maxreaders*: cuint
        me_numreaders*: cuint

const
    # Values from vendored lmdb.h 0.9.36. Macros do not import cleanly.
    MDB_SUCCESS* = 0.cint
    MDB_KEYEXIST* = -30799.cint
    MDB_NOTFOUND* = -30798.cint
    MDB_MAP_FULL* = -30792.cint
    MDB_MAP_RESIZED* = -30785.cint
    MDB_RDONLY* = 0x20000.cuint
    MDB_CREATE* = 0x40000.cuint
    MDB_RESERVE* = 0x10000.cuint
    MDB_NOOVERWRITE* = 0x10.cuint
    # Same numeric value as MDB_RDONLY, but this flag is only for mdb_put.
    MDB_APPEND* = 0x20000.cuint
    MDB_BAD_VALSIZE* = -30781.cint
    MDB_FIRST* = 0.cint
    MDB_NEXT* = 8.cint
    MDB_SET_RANGE* = 17.cint

proc mdb_version*(major, minor, patch: ptr cint): cstring {.importc, cdecl, header: "lmdb.h".}
proc mdb_strerror*(err: cint): cstring {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_create*(env: ptr pointer): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_set_mapsize*(env: pointer, size: csize_t): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_set_maxdbs*(env: pointer, dbs: cuint): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_open*(env: pointer, path: cstring, flags: cuint, mode: cuint): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_close*(env: pointer) {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_copy*(env: pointer, path: cstring): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_stat*(env: pointer, stat: ptr MdbStat): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_stat*(txn: pointer, dbi: cuint, stat: ptr MdbStat): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_info*(env: pointer, info: ptr MdbEnvInfo): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_env_get_maxkeysize*(env: pointer): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_txn_begin*(env, parent: pointer, flags: cuint, txn: ptr pointer): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_txn_commit*(txn: pointer): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_txn_abort*(txn: pointer) {.importc, cdecl, header: "lmdb.h".}
proc mdb_dbi_open*(txn: pointer, name: cstring, flags: cuint, dbi: ptr cuint): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_drop*(txn: pointer, dbi: cuint, del: cint): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_get*(txn: pointer, dbi: cuint, key, data: ptr MdbVal): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_put*(txn: pointer, dbi: cuint, key, data: ptr MdbVal, flags: cuint): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_del*(txn: pointer, dbi: cuint, key, data: ptr MdbVal): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_cursor_open*(txn: pointer, dbi: cuint, cursor: ptr pointer): cint {.importc, cdecl, header: "lmdb.h".}
proc mdb_cursor_close*(cursor: pointer) {.importc, cdecl, header: "lmdb.h".}
proc mdb_cursor_get*(cursor: pointer, key, data: ptr MdbVal, op: cint): cint {.importc, cdecl, header: "lmdb.h".}

proc lmdb_error*(rc: cint): string {.gcsafe.} =
    if rc == MDB_SUCCESS:
        return ""
    let msg = mdb_strerror(rc)
    if msg.isNil or msg.len == 0: "lmdb error " & $rc else: $msg

proc lmdb_checked_version*() {.gcsafe.} =
    var major, minor, patch: cint
    discard mdb_version(addr major, addr minor, addr patch)
    doAssert major == 0 and minor == 9 and patch == 36, "vendored LMDB is not 0.9.36"
