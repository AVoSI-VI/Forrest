## Low-level importc binding for vendored oxydb ABI 0.2.0.
## The selected liboxydb archive is linked statically; nothing loads oxydb at runtime.

import std/os

const
    OxyRoot = currentSourcePath().parentDir().parentDir() / "vendor" / "oxydb"
    OxyInclude = OxyRoot / "include"
    OxyTargetLib = OxyRoot / "target" / "abi" / "liboxydb.a"
    OxyHostSlug = when defined(windows) and defined(amd64): "windows-amd64"
                  elif defined(macosx) and defined(arm64): "macos-arm64"
                  elif defined(linux) and defined(amd64): "linux-amd64"
                  else: ""
    OxyStagedLib = OxyRoot / "abi" / OxyHostSlug / "liboxydb.a"

static:
    doAssert OxyHostSlug.len > 0, "unsupported oxydb host; expected linux-amd64, macos-arm64, or windows-amd64"

{.passC: "-I" & OxyInclude.}

when fileExists(OxyTargetLib):
    {.passL: OxyTargetLib.}
else:
    {.passL: OxyStagedLib.}

when not defined(windows):
    {.passC: "-pthread".}
    {.passL: "-pthread".}

when defined(windows):
    {.passL: "-lws2_32 -luserenv -lbcrypt -lntdll".}
elif defined(macosx):
    {.passL: "-lpthread -lm".}
elif defined(linux):
    {.passL: "-lpthread -ldl -lm".}

type
    OxydbBytes* {.importc: "oxydb_bytes", header: "oxydb.h", bycopy.} = object
        data*: ptr uint8
        len*: csize_t

    OxydbConfig* {.importc: "oxydb_config", header: "oxydb.h", bycopy, completeStruct.} = object
        struct_size*: uint32
        page_size*: uint32
        pool_capacity_bytes*: uint64
        tx_dirty_limit_bytes*: uint64
        growth_step_bytes*: uint64
        max_db_bytes*: uint64
        max_eager_value_bytes*: uint64
        inline_threshold*: uint32
        max_readers*: uint32
        flags*: uint32
        reserved*: uint32

    OxydbStats* {.importc: "oxydb_stats", header: "oxydb.h", bycopy, completeStruct.} = object
        struct_size*: uint32
        page_size*: uint32
        depth*: uint32
        active_readers*: uint32
        branch_pages*: uint64
        leaf_pages*: uint64
        overflow_pages*: uint64
        entries*: uint64
        total_pages*: uint64
        free_pages*: uint64
        pool_capacity_bytes*: uint64
        pool_used_bytes*: uint64
        pool_hits*: uint64
        pool_misses*: uint64
        committed_tx_id*: uint64
        oldest_reader_tx_id*: uint64

    OxydbCmpFn* {.importc: "oxydb_cmp_fn", header: "oxydb.h".} =
        proc(a, b: ptr OxydbBytes): int32 {.cdecl.}

    OxydbEnvHandle* {.importc: "oxydb_env", header: "oxydb.h", pure.} = object
    OxydbTxHandle* {.importc: "oxydb_tx", header: "oxydb.h", pure.} = object
    OxydbCursorHandle* {.importc: "oxydb_cursor", header: "oxydb.h", pure.} = object
    OxydbBlobReaderHandle* {.importc: "oxydb_blob_reader", header: "oxydb.h", pure.} = object
    OxydbBlobWriterHandle* {.importc: "oxydb_blob_writer", header: "oxydb.h", pure.} = object

    OxydbEnvPtr* = ptr OxydbEnvHandle
    OxydbTxPtr* = ptr OxydbTxHandle
    OxydbCursorPtr* = ptr OxydbCursorHandle
    OxydbBlobReaderPtr* = ptr OxydbBlobReaderHandle
    OxydbBlobWriterPtr* = ptr OxydbBlobWriterHandle

    OxydbDbi* {.importc: "oxydb_dbi", header: "oxydb.h".} = uint32

static:
    doAssert sizeof(OxydbConfig) == 64, "oxydb_config layout does not match ABI 0.2.0"
    doAssert sizeof(OxydbStats) == 112, "oxydb_stats layout does not match ABI 0.2.0"

const
    # Numeric values from vendored oxydb.h 0.2.0; macros do not import cleanly.
    OXYDB_ABI_MAJOR* = 0'u32
    OXYDB_ABI_MINOR* = 2'u32
    OXYDB_ABI_PATCH* = 0'u32
    OXYDB_ABI_VERSION* = 0x000200'u32

    OXYDB_OK* = 0'i32
    OXYDB_ERR_NOT_FOUND* = -1'i32
    OXYDB_ERR_KEY_EXISTS* = -2'i32
    OXYDB_ERR_CONFLICT* = -3'i32
    OXYDB_ERR_READONLY* = -4'i32
    OXYDB_ERR_INVALID_ARG* = -5'i32
    OXYDB_ERR_KEY_TOO_LARGE* = -6'i32
    OXYDB_ERR_VALUE_TOO_LARGE* = -7'i32
    OXYDB_ERR_POOL_EXHAUSTED* = -8'i32
    OXYDB_ERR_DB_FULL* = -9'i32
    OXYDB_ERR_CORRUPT* = -10'i32
    OXYDB_ERR_IO* = -11'i32
    OXYDB_ERR_LOCKED* = -12'i32
    OXYDB_ERR_BUSY* = -13'i32
    OXYDB_ERR_READERS_FULL* = -14'i32
    OXYDB_ERR_INCOMPATIBLE* = -15'i32
    OXYDB_ERR_BAD_TX* = -16'i32
    OXYDB_ERR_CURSOR_EOF* = -17'i32
    OXYDB_ERR_PANIC* = -99'i32

    OXYDB_ENV_RDONLY* = 0x01'u32
    OXYDB_ENV_NOSYNC* = 0x02'u32
    OXYDB_ENV_NOMETASYNC* = 0x04'u32
    OXYDB_ENV_NO_CHECKSUM_VERIFY* = 0x08'u32
    OXYDB_ENV_AUTO_SHRINK* = 0x10'u32

    OXYDB_TX_RDWR* = 0'u32
    OXYDB_TX_RDONLY* = 0x01'u32
    OXYDB_TX_EXCLUSIVE* = 0x02'u32

    OXYDB_DB_CREATE* = 0x01'u32
    OXYDB_DB_DUPSORT* = 0x02'u32
    OXYDB_DB_DUPFIXED* = 0x04'u32
    OXYDB_DB_REVERSEKEY* = 0x08'u32
    OXYDB_DB_INTEGERKEY* = 0x10'u32
    OXYDB_DB_INTEGERDUP* = 0x20'u32
    OXYDB_DB_REVERSEDUP* = 0x40'u32

    OXYDB_PUT_NOOVERWRITE* = 0x01'u32
    OXYDB_PUT_NODUPDATA* = 0x02'u32
    OXYDB_PUT_APPEND* = 0x04'u32
    OXYDB_PUT_APPENDDUP* = 0x08'u32
    OXYDB_PUT_IF_ABSENT* = 0x10'u32

    OXYDB_CUR_FIRST* = 0'u32
    OXYDB_CUR_LAST* = 1'u32
    OXYDB_CUR_NEXT* = 2'u32
    OXYDB_CUR_PREV* = 3'u32
    OXYDB_CUR_GET_CURRENT* = 4'u32
    OXYDB_CUR_SET* = 5'u32
    OXYDB_CUR_SET_KEY* = 6'u32
    OXYDB_CUR_SET_RANGE* = 7'u32
    OXYDB_CUR_FIRST_DUP* = 8'u32
    OXYDB_CUR_LAST_DUP* = 9'u32
    OXYDB_CUR_NEXT_DUP* = 10'u32
    OXYDB_CUR_PREV_DUP* = 11'u32
    OXYDB_CUR_NEXT_NODUP* = 12'u32
    OXYDB_CUR_PREV_NODUP* = 13'u32
    OXYDB_CUR_GET_BOTH* = 14'u32
    OXYDB_CUR_GET_BOTH_RANGE* = 15'u32

proc oxydb_abi_version*(): uint32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_version_str*(): cstring {.importc, cdecl, header: "oxydb.h".}
proc oxydb_errstr*(code: int32): cstring {.importc, cdecl, header: "oxydb.h".}
proc oxydb_last_error*(out_msg: ptr OxydbBytes): int32 {.importc, cdecl, header: "oxydb.h".}

proc oxydb_config_init*(cfg: ptr OxydbConfig): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_env_open*(path: cstring, cfg: ptr OxydbConfig, out_handle: ptr OxydbEnvPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_env_open_mem*(cfg: ptr OxydbConfig, out_handle: ptr OxydbEnvPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_env_sync*(env: OxydbEnvPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_env_stat*(env: OxydbEnvPtr, out_handle: ptr OxydbStats): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_env_compact*(env: OxydbEnvPtr, out_freed_bytes: ptr uint64): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_env_copy*(env: OxydbEnvPtr, dst_path: cstring): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_env_close*(env: OxydbEnvPtr): int32 {.importc, cdecl, header: "oxydb.h".}

proc oxydb_tx_begin*(env: OxydbEnvPtr, flags: uint32, out_handle: ptr OxydbTxPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_tx_id*(tx: OxydbTxPtr, out_id: ptr uint64): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_tx_commit*(tx: OxydbTxPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_tx_abort*(tx: OxydbTxPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_tx_reset*(tx: OxydbTxPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_tx_renew*(tx: OxydbTxPtr): int32 {.importc, cdecl, header: "oxydb.h".}

proc oxydb_dbi_open*(tx: OxydbTxPtr, name: ptr OxydbBytes, flags: uint32, out_dbi: ptr OxydbDbi): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_dbi_set_cmp*(tx: OxydbTxPtr, dbi: OxydbDbi, cmp, dup_cmp: OxydbCmpFn): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_dbi_stat*(tx: OxydbTxPtr, dbi: OxydbDbi, out_handle: ptr OxydbStats): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_dbi_drop*(tx: OxydbTxPtr, dbi: OxydbDbi, delete_db: int32): int32 {.importc, cdecl, header: "oxydb.h".}

proc oxydb_get*(tx: OxydbTxPtr, dbi: OxydbDbi, key: ptr OxydbBytes, out_val: ptr OxydbBytes): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_get_into*(tx: OxydbTxPtr, dbi: OxydbDbi, key: ptr OxydbBytes, val_offset: uint64, buf: ptr uint8, buf_cap: csize_t, out_total_len: ptr uint64, out_copied: ptr csize_t): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_exists*(tx: OxydbTxPtr, dbi: OxydbDbi, key: ptr OxydbBytes, out_exists: ptr int32): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_val_len*(tx: OxydbTxPtr, dbi: OxydbDbi, key: ptr OxydbBytes, out_len: ptr uint64): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_put*(tx: OxydbTxPtr, dbi: OxydbDbi, key, val: ptr OxydbBytes, flags: uint32): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_del*(tx: OxydbTxPtr, dbi: OxydbDbi, key, dup_val: ptr OxydbBytes): int32 {.importc, cdecl, header: "oxydb.h".}

proc oxydb_cursor_open*(tx: OxydbTxPtr, dbi: OxydbDbi, out_handle: ptr OxydbCursorPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_cursor_get*(cur: OxydbCursorPtr, op: uint32, inout_key, inout_val: ptr OxydbBytes): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_cursor_put*(cur: OxydbCursorPtr, key, val: ptr OxydbBytes, flags: uint32): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_cursor_del*(cur: OxydbCursorPtr, flags: uint32): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_cursor_count*(cur: OxydbCursorPtr, out_count: ptr uint64): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_cursor_close*(cur: OxydbCursorPtr): int32 {.importc, cdecl, header: "oxydb.h".}

proc oxydb_blob_open_write*(tx: OxydbTxPtr, dbi: OxydbDbi, key: ptr OxydbBytes, size_hint: uint64, flags: uint32, out_handle: ptr OxydbBlobWriterPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_blob_write*(w: OxydbBlobWriterPtr, buf: ptr uint8, len: csize_t): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_blob_finish*(w: OxydbBlobWriterPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_blob_abort*(w: OxydbBlobWriterPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_blob_open_read*(tx: OxydbTxPtr, dbi: OxydbDbi, key: ptr OxydbBytes, out_handle: ptr OxydbBlobReaderPtr): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_blob_len*(r: OxydbBlobReaderPtr, out_len: ptr uint64): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_blob_seek*(r: OxydbBlobReaderPtr, offset: uint64): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_blob_read*(r: OxydbBlobReaderPtr, buf: ptr uint8, cap: csize_t, out_read: ptr csize_t): int32 {.importc, cdecl, header: "oxydb.h".}
proc oxydb_blob_close*(r: OxydbBlobReaderPtr): int32 {.importc, cdecl, header: "oxydb.h".}

proc oxydb_error*(rc: int32): string {.gcsafe.} =
    if rc == OXYDB_OK:
        return ""
    let msg = oxydb_errstr(rc)
    if msg.isNil or msg.len == 0: "oxydb error " & $rc else: $msg

proc oxydb_checked_abi*() {.gcsafe.} =
    doAssert oxydb_abi_version() >= 0x000200'u32, "vendored oxydb ABI is older than 0.2.0"
