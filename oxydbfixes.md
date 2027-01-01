# Oxydb limitations and bugs

Tracked log of vendored `oxydb` limitations, packaging gaps, and bugs that Forrest must work
around or that upstream should fix. Facts about how Forrest itself behaves stay in
`knowledge.md`. Each entry records the date, ABI/version, how it is known, and whether Forrest
must work around it.

## How to keep this file

- Add an entry when a limitation or bug is confirmed. Say whether it was read or run.
- Correct or remove an entry when a later `vendor/oxydb` drop fixes it.
- Do not edit `vendor/oxydb/` from this repository.

## Entries

### OF-01: `iron.toml` package version lags the C ABI

- Date: 2027-01-01
- Version: vendored tree with ABI `0.2.0`
- Known by: read `vendor/oxydb/iron.toml` (`version = "0.1.0"`) and `include/oxydb.h`
  (`OXYDB_ABI_MINOR 2`)
- Limitation: package metadata still says `0.1.0` while the C ABI is `0.2.0`.
- Forrest workaround: trust `oxydb_abi_version()` / `include/oxydb.h`, not `iron.toml`.

### OF-02: no LICENSE file in the vendored tree

- Date: 2027-01-01
- Version: ABI `0.2.0` drop placed in `vendor/oxydb/`
- Known by: read; directory listing of `vendor/oxydb/` found no `LICENSE` / `COPYRIGHT`
- Limitation: Forrest cannot vendor a license file that upstream did not ship.
- Forrest workaround: none. Do not invent a license file.

### OF-03: Windows MSVC `oxydb.lib` is not staged

- Date: 2027-01-01
- Version: ABI `0.2.0`
- Known by: read `vendor/oxydb/docs/abi.md` and `vendor/oxydb/abi/windows-amd64/`
- Limitation: only `liboxydb.a` is present. Optional MSVC `oxydb.lib` is absent.
- Forrest workaround: link `liboxydb.a` with MinGW-w64 `gcc`. MSVC `defined(vcc)` has no
  staged import library in this drop.

### OF-04: `OXYDB_PUT_IF_ABSENT` does not compare values

- Date: 2027-01-01
- Version: ABI `0.2.0`
- Known by: read `vendor/oxydb/docs/abi.md` and `src/mvcc/absent.oxy`
- Limitation: a live key is a successful no-op. The first committed writer wins even if the
  later payload differs.
- Forrest workaround: use `IF_ABSENT` only for content-addressed keys whose payloads are
  identical for a given key. Gate tests that overlap keys must write the same bytes.

### OF-05: cross-process `RDWR` open is exclusive

- Date: 2027-01-01
- Version: ABI `0.2.0`
- Known by: read `include/oxydb.h` (`OXYDB_ERR_LOCKED`) and `docs/abi.md`
- Limitation: oxydb is single-process multi-thread per open `RDWR` file.
- Forrest workaround: Phase 2 bounded `FORREST_LOCK_TIMEOUT_MS` backoff. Concurrent remote
  clients share a repo in-process through `Forrest-web`.

### OF-06: compact does not relocate live interior pages

- Date: 2027-01-01
- Version: ABI `0.2.0`
- Known by: read Forrest `PLAN.md` Gaps and `docs/abi.md` (`oxydb_env_compact` shrinks
  trailing free extents)
- Limitation: `oxydb_env_compact` truncates trailing free extents at EOF rather than moving
  live interior pages.
- Forrest workaround: accept interior free-space reuse after `oldest_reader_tx_id` advances.

### OF-07: C ABI `exists` / `val_len` copy keys

- Date: 2027-01-01
- Version: ABI `0.2.0`
- Known by: read `src/ffi/abi_tx.oxy` and `src/ffi/types.oxy` (`bytes_of` copies the key)
- Limitation: a 100,000-call probe loop is not allocation-free on the C ABI boundary.
- Forrest workaround: reuse Nim key buffers in the gate; do not treat wall time as proof of
  engine-only complexity.

### OF-08: C ABI cannot observe some VC internals

- Date: 2027-01-01
- Version: ABI `0.2.0`
- Known by: read `include/oxydb.h` `oxydb_stats`
- Limitation: stats expose page/pool/transaction counters only. ReadSet size, overflow-page
  reads, catalog lock time, and Windows I/O serialization are not visible to Forrest.
- Forrest workaround: Phase 1 gate checks functional contracts (`exists`/`val_len` succeed
  when `oxydb_get` fails the eager limit; cached DBI reads work without per-tx `dbi_open`).
  Internal VC claims stay documented here as unproven from the C ABI.
- 2027-01-01 run: Linux gate passed those functional checks. Overflow-page I/O, ReadSet size,
  catalog lock time, Windows striping, and `OXYDB_ENV_AUTO_SHRINK` remain unobserved from the
  C ABI.

### OF-09: `vendor/oxydb/target/abi/` is absent

- Date: 2027-01-01
- Version: ABI `0.2.0`
- Known by: read; `vendor/oxydb/target/abi/` does not exist in this drop
- Limitation: the local override path from the original plan is missing.
- Forrest workaround: link `vendor/oxydb/abi/<host-slug>/liboxydb.a`.
