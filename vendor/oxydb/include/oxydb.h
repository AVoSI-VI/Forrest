#ifndef OXYDB_H
#define OXYDB_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ABI version: (MAJOR << 16) | (MINOR << 8) | PATCH */
#define OXYDB_ABI_MAJOR 0u
#define OXYDB_ABI_MINOR 2u
#define OXYDB_ABI_PATCH 0u
#define OXYDB_ABI_VERSION \
  (((uint32_t)OXYDB_ABI_MAJOR << 16) | ((uint32_t)OXYDB_ABI_MINOR << 8) | (uint32_t)OXYDB_ABI_PATCH)

/* Status and error codes (0 = success, negative = failure). */
#define OXYDB_OK                  ((int32_t)0)
#define OXYDB_ERR_NOT_FOUND       ((int32_t)-1)
#define OXYDB_ERR_KEY_EXISTS      ((int32_t)-2)
#define OXYDB_ERR_CONFLICT        ((int32_t)-3)
#define OXYDB_ERR_READONLY        ((int32_t)-4)
#define OXYDB_ERR_INVALID_ARG     ((int32_t)-5)
#define OXYDB_ERR_KEY_TOO_LARGE   ((int32_t)-6)
#define OXYDB_ERR_VALUE_TOO_LARGE ((int32_t)-7)
#define OXYDB_ERR_POOL_EXHAUSTED  ((int32_t)-8)
#define OXYDB_ERR_DB_FULL         ((int32_t)-9)
#define OXYDB_ERR_CORRUPT         ((int32_t)-10)
#define OXYDB_ERR_IO              ((int32_t)-11)
#define OXYDB_ERR_LOCKED          ((int32_t)-12)
#define OXYDB_ERR_BUSY            ((int32_t)-13)
#define OXYDB_ERR_READERS_FULL    ((int32_t)-14)
#define OXYDB_ERR_INCOMPATIBLE    ((int32_t)-15)
#define OXYDB_ERR_BAD_TX          ((int32_t)-16)
#define OXYDB_ERR_CURSOR_EOF      ((int32_t)-17)
#define OXYDB_ERR_PANIC           ((int32_t)-99)

/* Environment flags (oxydb_config.flags). */
#define OXYDB_ENV_RDONLY             (1u << 0)
#define OXYDB_ENV_NOSYNC             (1u << 1)
#define OXYDB_ENV_NOMETASYNC         (1u << 2)
#define OXYDB_ENV_NO_CHECKSUM_VERIFY (1u << 3)
#define OXYDB_ENV_AUTO_SHRINK        (1u << 4)

/* Transaction flags (oxydb_tx_begin). */
#define OXYDB_TX_RDWR      0u
#define OXYDB_TX_RDONLY    (1u << 0)
#define OXYDB_TX_EXCLUSIVE (1u << 1)

/* Sub-database flags (oxydb_dbi_open). */
#define OXYDB_DB_CREATE     (1u << 0)
#define OXYDB_DB_DUPSORT    (1u << 1)
#define OXYDB_DB_DUPFIXED   (1u << 2)
#define OXYDB_DB_REVERSEKEY (1u << 3)
#define OXYDB_DB_INTEGERKEY (1u << 4)
#define OXYDB_DB_INTEGERDUP (1u << 5)
#define OXYDB_DB_REVERSEDUP (1u << 6)

/* Put / delete flags. */
#define OXYDB_PUT_NOOVERWRITE (1u << 0)
#define OXYDB_PUT_NODUPDATA   (1u << 1)
#define OXYDB_PUT_APPEND      (1u << 2)
#define OXYDB_PUT_APPENDDUP   (1u << 3)
#define OXYDB_PUT_IF_ABSENT   (1u << 4)

/* Cursor operations (oxydb_cursor_get). */
typedef enum oxydb_cursor_op {
  OXYDB_CUR_FIRST          = 0,
  OXYDB_CUR_LAST           = 1,
  OXYDB_CUR_NEXT           = 2,
  OXYDB_CUR_PREV           = 3,
  OXYDB_CUR_GET_CURRENT    = 4,
  OXYDB_CUR_SET            = 5,
  OXYDB_CUR_SET_KEY        = 6,
  OXYDB_CUR_SET_RANGE      = 7,
  OXYDB_CUR_FIRST_DUP      = 8,
  OXYDB_CUR_LAST_DUP       = 9,
  OXYDB_CUR_NEXT_DUP       = 10,
  OXYDB_CUR_PREV_DUP       = 11,
  OXYDB_CUR_NEXT_NODUP     = 12,
  OXYDB_CUR_PREV_NODUP     = 13,
  OXYDB_CUR_GET_BOTH       = 14,
  OXYDB_CUR_GET_BOTH_RANGE = 15
} oxydb_cursor_op;

/* Opaque engine handles. */
typedef struct oxydb_env oxydb_env;
typedef struct oxydb_tx oxydb_tx;
typedef struct oxydb_cursor oxydb_cursor;
typedef struct oxydb_blob_reader oxydb_blob_reader;
typedef struct oxydb_blob_writer oxydb_blob_writer;

/* Sub-database handle (0 = default unnamed database). */
typedef uint32_t oxydb_dbi;

/* Borrowed byte slice passed across the ABI by pointer. */
typedef struct oxydb_bytes {
  const uint8_t *data;
  size_t len;
} oxydb_bytes;

/* Custom comparator callback (<0 if a < b, 0 if a == b, >0 if a > b). */
typedef int32_t (*oxydb_cmp_fn)(const oxydb_bytes *a, const oxydb_bytes *b);

/* Environment configuration. Initialize via oxydb_config_init(). */
typedef struct oxydb_config {
  uint32_t struct_size;
  uint32_t page_size;
  uint64_t pool_capacity_bytes;
  uint64_t tx_dirty_limit_bytes;
  uint64_t growth_step_bytes;
  uint64_t max_db_bytes;
  uint64_t max_eager_value_bytes;
  uint32_t inline_threshold;
  uint32_t max_readers;
  uint32_t flags;
  uint32_t reserved;
} oxydb_config;

/* Environment or per-DBI statistics. */
typedef struct oxydb_stats {
  uint32_t struct_size;
  uint32_t page_size;
  uint32_t depth;
  uint32_t active_readers;
  uint64_t branch_pages;
  uint64_t leaf_pages;
  uint64_t overflow_pages;
  uint64_t entries;
  uint64_t total_pages;
  uint64_t free_pages;
  uint64_t pool_capacity_bytes;
  uint64_t pool_used_bytes;
  uint64_t pool_hits;
  uint64_t pool_misses;
  uint64_t committed_tx_id;
  uint64_t oldest_reader_tx_id;
} oxydb_stats;

/* Version and error diagnostics. */
uint32_t oxydb_abi_version(void);
const char *oxydb_version_str(void);
const char *oxydb_errstr(int32_t code);
int32_t oxydb_last_error(oxydb_bytes *out_msg);

/* Configuration and environment lifecycle. */
int32_t oxydb_config_init(oxydb_config *cfg);
int32_t oxydb_env_open(const char *path, const oxydb_config *cfg, oxydb_env **out);
int32_t oxydb_env_open_mem(const oxydb_config *cfg, oxydb_env **out);
int32_t oxydb_env_sync(oxydb_env *env);
int32_t oxydb_env_stat(oxydb_env *env, oxydb_stats *out);
int32_t oxydb_env_compact(oxydb_env *env, uint64_t *out_freed_bytes);
int32_t oxydb_env_copy(oxydb_env *env, const char *dst_path);
int32_t oxydb_env_close(oxydb_env *env);

/* Transaction lifecycle. */
int32_t oxydb_tx_begin(oxydb_env *env, uint32_t flags, oxydb_tx **out);
int32_t oxydb_tx_id(const oxydb_tx *tx, uint64_t *out_id);
int32_t oxydb_tx_commit(oxydb_tx *tx);
int32_t oxydb_tx_abort(oxydb_tx *tx);
int32_t oxydb_tx_reset(oxydb_tx *tx);
int32_t oxydb_tx_renew(oxydb_tx *tx);

/* Named sub-databases (DBI). */
int32_t oxydb_dbi_open(
    oxydb_tx *tx,
    const oxydb_bytes *name,
    uint32_t flags,
    oxydb_dbi *out_dbi);
int32_t oxydb_dbi_set_cmp(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    oxydb_cmp_fn cmp,
    oxydb_cmp_fn dup_cmp);
int32_t oxydb_dbi_stat(oxydb_tx *tx, oxydb_dbi dbi, oxydb_stats *out);
int32_t oxydb_dbi_drop(oxydb_tx *tx, oxydb_dbi dbi, int32_t delete_db);

/* Point key-value operations. */
int32_t oxydb_get(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    const oxydb_bytes *key,
    oxydb_bytes *out_val);
int32_t oxydb_get_into(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    const oxydb_bytes *key,
    uint64_t val_offset,
    uint8_t *buf,
    size_t buf_cap,
    uint64_t *out_total_len,
    size_t *out_copied);
int32_t oxydb_exists(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    const oxydb_bytes *key,
    int32_t *out_exists);
int32_t oxydb_val_len(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    const oxydb_bytes *key,
    uint64_t *out_len);
int32_t oxydb_put(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    const oxydb_bytes *key,
    const oxydb_bytes *val,
    uint32_t flags);
int32_t oxydb_del(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    const oxydb_bytes *key,
    const oxydb_bytes *dup_val);

/* Ordered and DUPSORT cursors. */
int32_t oxydb_cursor_open(oxydb_tx *tx, oxydb_dbi dbi, oxydb_cursor **out);
int32_t oxydb_cursor_get(
    oxydb_cursor *cur,
    uint32_t op,
    oxydb_bytes *inout_key,
    oxydb_bytes *inout_val);
int32_t oxydb_cursor_put(
    oxydb_cursor *cur,
    const oxydb_bytes *key,
    const oxydb_bytes *val,
    uint32_t flags);
int32_t oxydb_cursor_del(oxydb_cursor *cur, uint32_t flags);
int32_t oxydb_cursor_count(oxydb_cursor *cur, uint64_t *out_count);
int32_t oxydb_cursor_close(oxydb_cursor *cur);

/* Direct-to-disk streaming blobs. */
int32_t oxydb_blob_open_write(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    const oxydb_bytes *key,
    uint64_t size_hint,
    uint32_t flags,
    oxydb_blob_writer **out);
int32_t oxydb_blob_write(oxydb_blob_writer *w, const uint8_t *buf, size_t len);
int32_t oxydb_blob_finish(oxydb_blob_writer *w);
int32_t oxydb_blob_abort(oxydb_blob_writer *w);
int32_t oxydb_blob_open_read(
    oxydb_tx *tx,
    oxydb_dbi dbi,
    const oxydb_bytes *key,
    oxydb_blob_reader **out);
int32_t oxydb_blob_len(const oxydb_blob_reader *r, uint64_t *out_len);
int32_t oxydb_blob_seek(oxydb_blob_reader *r, uint64_t offset);
int32_t oxydb_blob_read(
    oxydb_blob_reader *r,
    uint8_t *buf,
    size_t cap,
    size_t *out_read);
int32_t oxydb_blob_close(oxydb_blob_reader *r);

#ifdef __cplusplus
}
#endif

#endif /* OXYDB_H */
