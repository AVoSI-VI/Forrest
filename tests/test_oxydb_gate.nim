import std/[atomics, monotimes, os, osproc, strutils, times, typedthreads, typetraits]
import helpers
import ../lib/[oxyabi, workerutil]

when not compileOption("threads"):
  {.error: "tests/test_oxydb_gate.nim requires --threads:on".}

const
  DbNames = ["meta", "trees", "commits", "histories", "headtree", "objects"]
  DbKeys = ["meta-key", "trees-key", "commits-key", "histories-key", "headtree-key", "objects-key"]
  DbVals = ["meta-value", "trees-value", "commits-value", "histories-value", "headtree-value", "objects-value"]
  DbCount = DbNames.len
  WorkerCount = 16
  ProbeCount = 100000
  BigLen = 2 * 1024 * 1024
  WriterBlobLen = 512 * 1024
  ChunkLen = 64 * 1024

type
  StartBarrier = object
    participants: int
    arrived: Atomic[int]
    generation: Atomic[int]
  CreateArg = object
    env: OxydbEnvPtr
    barrier: ptr StartBarrier
    errs: ptr PodErrTable
    six: bool
  ReaderArg = object
    env: OxydbEnvPtr
    barrier: ptr StartBarrier
    errs: ptr PodErrTable
    dbis: array[DbCount, OxydbDbi]
  WriterArg = object
    env: OxydbEnvPtr
    barrier: ptr StartBarrier
    errs: ptr PodErrTable
    id: int

static:
  doAssert supportsCopyMem(StartBarrier)
  doAssert supportsCopyMem(CreateArg)
  doAssert supportsCopyMem(ReaderArg)
  doAssert supportsCopyMem(WriterArg)

proc initBarrier(b: var StartBarrier, participants: int) =
  b.participants = participants
  b.arrived.store(0, moRelaxed)
  b.generation.store(0, moRelaxed)

proc waitStart(b: ptr StartBarrier) {.gcsafe.} =
  let generation = b.generation.load(moAcquire)
  let previous = b.arrived.fetchAdd(1, moAcquireRelease)
  if previous + 1 == b.participants:
    b.arrived.store(0, moRelaxed)
    discard b.generation.fetchAdd(1, moRelease)
  else:
    while b.generation.load(moAcquire) == generation:
      sleep(1)

proc bytes(s: string): OxydbBytes {.inline, gcsafe.} =
  OxydbBytes(data: cast[ptr uint8](s.cstring), len: csize_t(s.len))

proc bytes(a: openArray[uint8]): OxydbBytes {.inline, gcsafe.} =
  if a.len == 0:
    OxydbBytes(data: nil, len: 0)
  else:
    OxydbBytes(data: cast[ptr uint8](unsafeAddr a[0]), len: csize_t(a.len))

proc copyBytes(b: OxydbBytes): string {.gcsafe.} =
  if b.data.isNil or b.len == 0:
    return ""
  result = newString(int(b.len))
  copyMem(addr result[0], b.data, int(b.len))

proc lastError(): string {.gcsafe.} =
  var msg = OxydbBytes()
  if oxydb_last_error(addr msg) == OXYDB_OK:
    return copyBytes(msg)
  ""

proc rcMessage(rc: int32, what: string): string {.gcsafe.} =
  let detail = lastError()
  result = what & " (rc=" & $rc & "): " & oxydb_error(rc)
  if detail.len > 0:
    result.add(": " & detail)

proc checkOk(rc: int32, what: string) =
  if rc != OXYDB_OK: raise newException(ValueError, rcMessage(rc, what))
proc expectRc(rc, expected: int32, what: string) =
  if rc != expected: raise newException(ValueError, what & ": expected rc=" & $expected & ", " & rcMessage(rc, "actual"))
proc require(condition: bool, message: string) =
  if not condition: raise newException(ValueError, message)

proc workerCheck(errs: ptr PodErrTable, rc: int32, what: string): bool {.gcsafe.} =
  if rc == OXYDB_OK: return true
  discard record_pod_err(errs, rcMessage(rc, what)); false
proc workerMessage(errs: ptr PodErrTable, message: string) {.gcsafe.} =
  discard record_pod_err(errs, message)

proc checkWorkerErrors(errs: var PodErrTable, label: string) =
  let total = errs.nextErr.load(moAcquire)
  if total == 0: return
  let shown = min(total, PodErrSlots)
  var message = label & ": " & $total & " worker error(s)"
  for i in 0 ..< shown:
    message.add("; " & read_pod_err(errs, int16(i)))
  if total > shown:
    message.add("; error table overflow")
  raise newException(ValueError, message)

proc commitTx(tx: var OxydbTxPtr): int32 {.gcsafe.} =
  let owned = tx
  result = oxydb_tx_commit(owned)
  if result != OXYDB_ERR_BUSY:
    tx = nil

proc cleanup(env: var OxydbEnvPtr, tx: var OxydbTxPtr) =
  if not tx.isNil: discard oxydb_tx_abort(tx); tx = nil
  if not env.isNil: discard oxydb_env_close(env); env = nil

proc closeEnv(env: var OxydbEnvPtr, tx: var OxydbTxPtr) =
  if not tx.isNil:
    let rc = oxydb_tx_abort(tx)
    tx = nil
    checkOk(rc, "abort leftover transaction")
  if not env.isNil:
    let rc = oxydb_env_close(env)
    if rc == OXYDB_OK:
      env = nil
    checkOk(rc, "close oxydb environment")

proc openEnv(path: string, cfg: ptr OxydbConfig = nil): OxydbEnvPtr =
  var env: OxydbEnvPtr = nil
  checkOk(oxydb_env_open(path.cstring, cfg, addr env), "oxydb_env_open " & path)
  env

proc beginTx(env: OxydbEnvPtr, flags: uint32): OxydbTxPtr =
  var tx: OxydbTxPtr = nil
  checkOk(oxydb_tx_begin(env, flags, addr tx), "oxydb_tx_begin")
  tx

proc streamBlob(tx: OxydbTxPtr, dbi: OxydbDbi, key: ptr OxydbBytes,
    total: int, seed: uint8, flags: uint32): int32 {.gcsafe.} =
  var writer: OxydbBlobWriterPtr = nil
  result = oxydb_blob_open_write(tx, dbi, key, uint64(total), flags, addr writer)
  if result != OXYDB_OK: return
  var payload = newSeq[uint8](ChunkLen)
  for i in 0 ..< payload.len:
    payload[i] = uint8((i + int(seed)) mod 256)
  var offset = 0
  while offset < total:
    let n = min(ChunkLen, total - offset)
    result = oxydb_blob_write(writer, addr payload[0], csize_t(n))
    if result != OXYDB_OK:
      discard oxydb_blob_abort(writer)
      return
    offset += n
  result = oxydb_blob_finish(writer)

proc testAbi() =
  oxydb_checked_abi()
  require(oxydb_abi_version() >= 0x000200'u32, "oxydb ABI is older than 0.2.0")
  var cfg = OxydbConfig()
  checkOk(oxydb_config_init(addr cfg), "oxydb_config_init")
  require(cfg.struct_size == uint32(sizeof(OxydbConfig)), "oxydb_config_init did not fill struct_size")
  var zeroed = OxydbConfig()
  var env: OxydbEnvPtr = nil
  defer:
    if not env.isNil: discard oxydb_env_close(env)
  expectRc(oxydb_env_open_mem(addr zeroed, addr env), OXYDB_ERR_INVALID_ARG,
    "zeroed non-NULL config must be rejected")
  checkOk(oxydb_env_open_mem(nil, addr env), "NULL config env_open_mem")
  let closeRc = oxydb_env_close(env)
  env = nil
  checkOk(closeRc, "close NULL-config environment")

proc createWorker(arg: CreateArg) {.thread, gcsafe.} =
  waitStart(arg.barrier)
  var tx: OxydbTxPtr = nil
  defer:
    if not tx.isNil: discard oxydb_tx_abort(tx)
  var attempt = 0
  while attempt < 256:
    attempt.inc
    var rc = oxydb_tx_begin(arg.env, OXYDB_TX_RDWR, addr tx)
    if attempt == 1:
      let beginFailed = not workerCheck(arg.errs, rc, "VC-01 begin")
      waitStart(arg.barrier)
      if beginFailed: return
    elif not workerCheck(arg.errs, rc, "VC-01 begin"):
      return
    if arg.six:
      for i in 0 ..< DbCount:
        var name = bytes(DbNames[i])
        var key = bytes(DbKeys[i])
        var val = bytes(DbVals[i])
        var dbi: OxydbDbi = 0
        rc = oxydb_dbi_open(tx, addr name, OXYDB_DB_CREATE, addr dbi)
        if not workerCheck(arg.errs, rc, "VC-01 dbi_open " & DbNames[i]):
          return
        rc = oxydb_put(tx, dbi, addr key, addr val, 0)
        if not workerCheck(arg.errs, rc, "VC-01 put " & DbNames[i]):
          return
    else:
      var name = bytes("extra")
      var key = bytes("extra-key")
      var val = bytes("extra-value")
      var dbi: OxydbDbi = 0
      rc = oxydb_dbi_open(tx, addr name, OXYDB_DB_CREATE, addr dbi)
      if not workerCheck(arg.errs, rc, "VC-01 extra dbi_open"):
        return
      rc = oxydb_put(tx, dbi, addr key, addr val, 0)
      if not workerCheck(arg.errs, rc, "VC-01 extra put"):
        return
    rc = commitTx(tx)
    if rc == OXYDB_OK:
      return
    if rc == OXYDB_ERR_CONFLICT:
      continue
    workerMessage(arg.errs, rcMessage(rc, "VC-01 commit"))
    return
  workerMessage(arg.errs, "VC-01 conflict retry limit exceeded")

proc testVc01() =
  let dir = makeSandbox()
  defer: removeDir(dir)
  let path = dir / "vc01.oxydb"
  var env: OxydbEnvPtr = nil
  var tx: OxydbTxPtr = nil
  defer: cleanup(env, tx)
  env = openEnv(path)
  var barrier = StartBarrier()
  initBarrier(barrier, 2)
  var errs = PodErrTable()
  reset_pod_err(errs)
  var args: array[2, CreateArg]
  args[0] = CreateArg(env: env, barrier: addr barrier, errs: addr errs, six: true)
  args[1] = CreateArg(env: env, barrier: addr barrier, errs: addr errs, six: false)
  var threads: array[2, Thread[CreateArg]]
  for i in 0 ..< 2:
    createThread(threads[i], createWorker, args[i])
  for i in 0 ..< 2:
    joinThread(threads[i])
  checkWorkerErrors(errs, "VC-01")
  closeEnv(env, tx)
  env = openEnv(path)
  tx = beginTx(env, OXYDB_TX_RDONLY)
  for i in 0 ..< DbCount:
    var name = bytes(DbNames[i])
    var key = bytes(DbKeys[i])
    var dbi: OxydbDbi = 0
    checkOk(oxydb_dbi_open(tx, addr name, 0, addr dbi), "VC-01 reopen " & DbNames[i])
    var got = OxydbBytes()
    checkOk(oxydb_get(tx, dbi, addr key, addr got), "VC-01 get " & DbNames[i])
    let actual = copyBytes(got)
    require(actual == DbVals[i], "VC-01 wrong value for " & DbNames[i] & ": " & actual)
  closeEnv(env, tx)

proc createSix(env: OxydbEnvPtr): array[DbCount, OxydbDbi] =
  var tx: OxydbTxPtr = nil
  defer:
    if not tx.isNil: discard oxydb_tx_abort(tx)
  tx = beginTx(env, OXYDB_TX_RDWR)
  for i in 0 ..< DbCount:
    var name = bytes(DbNames[i])
    var key = bytes("k")
    var val = bytes("v")
    var dbi: OxydbDbi = 0
    checkOk(oxydb_dbi_open(tx, addr name, OXYDB_DB_CREATE, addr dbi), "VC-02 setup dbi_open")
    checkOk(oxydb_put(tx, dbi, addr key, addr val, 0), "VC-02 setup put")
  checkOk(commitTx(tx), "VC-02 setup commit")
  tx = beginTx(env, OXYDB_TX_RDONLY)
  for i in 0 ..< DbCount:
    var name = bytes(DbNames[i])
    checkOk(oxydb_dbi_open(tx, addr name, 0, addr result[i]), "VC-02 committed dbi_open")
  let setupAbort = oxydb_tx_abort(tx)
  tx = nil
  checkOk(setupAbort, "VC-02 setup abort")

proc readCached(tx: OxydbTxPtr, dbis: array[DbCount, OxydbDbi],
    errs: ptr PodErrTable): bool {.gcsafe.} =
  for i in 0 ..< DbCount:
    var key = bytes("k")
    var got = OxydbBytes()
    let rc = oxydb_get(tx, dbis[i], addr key, addr got)
    if not workerCheck(errs, rc, "VC-02 cached get"):
      return false
    let actual = copyBytes(got)
    if actual != "v":
      workerMessage(errs, "VC-02 cached DBI returned the wrong value")
      return false
  true

proc readerWorker(arg: ReaderArg) {.thread, gcsafe.} =
  waitStart(arg.barrier)
  var tx: OxydbTxPtr = nil
  defer:
    if not tx.isNil: discard oxydb_tx_abort(tx)
  var rc = oxydb_tx_begin(arg.env, OXYDB_TX_RDONLY, addr tx)
  if not workerCheck(arg.errs, rc, "VC-02 begin"):
    return
  if not readCached(tx, arg.dbis, arg.errs):
    return
  rc = oxydb_tx_reset(tx)
  if not workerCheck(arg.errs, rc, "VC-02 reset"):
    return
  rc = oxydb_tx_renew(tx)
  if not workerCheck(arg.errs, rc, "VC-02 renew"):
    return
  if not readCached(tx, arg.dbis, arg.errs):
    return
  rc = oxydb_tx_abort(tx)
  tx = nil
  discard workerCheck(arg.errs, rc, "VC-02 abort")

proc testVc02() =
  var env: OxydbEnvPtr = nil
  var tx: OxydbTxPtr = nil
  defer: cleanup(env, tx)
  checkOk(oxydb_env_open_mem(nil, addr env), "VC-02 env_open_mem")
  let dbis = createSix(env)
  var barrier = StartBarrier()
  initBarrier(barrier, WorkerCount)
  var errs = PodErrTable()
  reset_pod_err(errs)
  var args: array[WorkerCount, ReaderArg]
  var threads: array[WorkerCount, Thread[ReaderArg]]
  for i in 0 ..< WorkerCount:
    args[i] = ReaderArg(env: env, barrier: addr barrier, errs: addr errs, dbis: dbis)
    createThread(threads[i], readerWorker, args[i])
  for i in 0 ..< WorkerCount:
    joinThread(threads[i])
  checkWorkerErrors(errs, "VC-02")
  closeEnv(env, tx)

proc testVc0304() =
  let dir = makeSandbox()
  defer: removeDir(dir)
  let src = dir / "vc04-source.oxydb"
  let dst = dir / "vc04-dest.oxydb"
  var cfg = OxydbConfig()
  checkOk(oxydb_config_init(addr cfg), "VC-03/04 config_init")
  cfg.max_eager_value_bytes = 65536
  var env: OxydbEnvPtr = nil
  var tx: OxydbTxPtr = nil
  defer: cleanup(env, tx)
  env = openEnv(src, addr cfg)
  tx = beginTx(env, OXYDB_TX_RDWR)
  var emptyKey = bytes("empty")
  var emptyVal = bytes("")
  checkOk(oxydb_put(tx, 0, addr emptyKey, addr emptyVal, 0), "VC-03/04 empty put")
  var midData: array[500, uint8]
  for i in 0 ..< midData.len:
    midData[i] = uint8(i mod 256)
  var midKey = bytes("mid")
  var midVal = bytes(midData)
  checkOk(oxydb_put(tx, 0, addr midKey, addr midVal, 0), "VC-03/04 500-byte put")
  var bigKey = bytes("big")
  checkOk(streamBlob(tx, 0, addr bigKey, BigLen, 7, 0), "VC-03/04 stream 2 MiB")
  checkOk(commitTx(tx), "VC-03/04 commit")
  tx = beginTx(env, OXYDB_TX_RDONLY)
  var exists: int32 = 0
  var len: uint64 = 0
  checkOk(oxydb_val_len(tx, 0, addr emptyKey, addr len), "VC-03/04 empty val_len")
  require(len == 0, "VC-03/04 wrong empty length")
  checkOk(oxydb_val_len(tx, 0, addr midKey, addr len), "VC-03/04 mid val_len")
  require(len == 500, "VC-03/04 wrong 500-byte length")
  var got = OxydbBytes()
  expectRc(oxydb_get(tx, 0, addr bigKey, addr got), OXYDB_ERR_VALUE_TOO_LARGE,
    "VC-03/04 oxydb_get on streamed blob")
  var started = getMonoTime()
  for _ in 0 ..< ProbeCount:
    checkOk(oxydb_exists(tx, 0, addr bigKey, addr exists), "VC-03 exists probe")
    require(exists == 1, "VC-03 exists probe returned false")
  let existsMs = (getMonoTime() - started).inMilliseconds
  started = getMonoTime()
  for _ in 0 ..< ProbeCount:
    checkOk(oxydb_val_len(tx, 0, addr bigKey, addr len), "VC-03 val_len probe")
    require(len == uint64(BigLen), "VC-03 val_len probe returned the wrong length")
  let valLenMs = (getMonoTime() - started).inMilliseconds
  echo "VC-03/04: 100000 exists probes: ", existsMs, " ms; 100000 val_len probes: ", valLenMs, " ms"
  let snapAbort = oxydb_tx_abort(tx); tx = nil
  checkOk(snapAbort, "VC-03/04 snapshot abort")
  expectRc(oxydb_env_copy(env, src.cstring), OXYDB_ERR_INVALID_ARG, "VC-04 copy onto source")
  checkOk(oxydb_env_copy(env, dst.cstring), "VC-04 env_copy")
  closeEnv(env, tx)
  env = openEnv(dst, addr cfg)
  tx = beginTx(env, OXYDB_TX_RDONLY)
  var reader: OxydbBlobReaderPtr = nil
  defer:
    if not reader.isNil: discard oxydb_blob_close(reader)
  checkOk(oxydb_blob_open_read(tx, 0, addr bigKey, addr reader), "VC-04 copied blob_open_read")
  checkOk(oxydb_blob_len(reader, addr len), "VC-04 copied blob_len")
  require(len == uint64(BigLen), "VC-04 copied blob length mismatch")
  let blobCloseRc = oxydb_blob_close(reader)
  reader = nil
  checkOk(blobCloseRc, "VC-04 copied blob_close")
  closeEnv(env, tx)

proc writerWorker(arg: WriterArg) {.thread, gcsafe.} =
  waitStart(arg.barrier)
  var tx: OxydbTxPtr = nil
  defer:
    if not tx.isNil: discard oxydb_tx_abort(tx)
  var rc = oxydb_tx_begin(arg.env, OXYDB_TX_RDWR, addr tx)
  if not workerCheck(arg.errs, rc, "VC-05/06 begin"):
    return
  for i in 0 ..< 50:
    var keyText = "disjoint-" & $arg.id & "-" & $i
    var valText = "payload-" & $arg.id & "-" & $i
    var key = bytes(keyText)
    var val = bytes(valText)
    rc = oxydb_put(tx, 0, addr key, addr val, OXYDB_PUT_IF_ABSENT)
    if not workerCheck(arg.errs, rc, "VC-05/06 disjoint put"):
      return
  for i in 0 ..< 10:
    var keyText = "overlap-" & $i
    var valText = "identical-" & $i
    var key = bytes(keyText)
    var val = bytes(valText)
    rc = oxydb_put(tx, 0, addr key, addr val, OXYDB_PUT_IF_ABSENT)
    if not workerCheck(arg.errs, rc, "VC-05/06 overlapping put"):
      return
  var blobText = "blob-" & $arg.id
  var blobKey = bytes(blobText)
  rc = streamBlob(tx, 0, addr blobKey, WriterBlobLen, uint8(arg.id), OXYDB_PUT_IF_ABSENT)
  if not workerCheck(arg.errs, rc, "VC-05/06 blob stream"):
    return
  rc = commitTx(tx)
  if rc == OXYDB_ERR_CONFLICT:
    workerMessage(arg.errs, "VC-05/06 unexpected CONFLICT in writer " & $arg.id)
    return
  discard workerCheck(arg.errs, rc, "VC-05/06 commit")

proc testVc0506() =
  let dir = makeSandbox()
  defer: removeDir(dir)
  let path = dir / "vc05.oxydb"
  var env: OxydbEnvPtr = nil
  var tx: OxydbTxPtr = nil
  defer: cleanup(env, tx)
  env = openEnv(path)
  var barrier = StartBarrier()
  initBarrier(barrier, WorkerCount)
  var errs = PodErrTable()
  reset_pod_err(errs)
  var args: array[WorkerCount, WriterArg]
  var threads: array[WorkerCount, Thread[WriterArg]]
  for i in 0 ..< WorkerCount:
    args[i] = WriterArg(env: env, barrier: addr barrier, errs: addr errs, id: i)
    createThread(threads[i], writerWorker, args[i])
  for i in 0 ..< WorkerCount:
    joinThread(threads[i])
  checkWorkerErrors(errs, "VC-05/06")
  var stats = OxydbStats()
  checkOk(oxydb_env_stat(env, addr stats), "VC-06 env_stat")
  require(stats.pool_used_bytes <= stats.pool_capacity_bytes,
    "VC-06 pool_used_bytes exceeds pool_capacity_bytes")
  closeEnv(env, tx)
  let renamed = dir / "vc05-renamed.oxydb"
  moveFile(path, renamed)
  require(fileExists(renamed), "VC-06 renamed database is missing")
  removeFile(renamed)
  require(not fileExists(renamed), "VC-06 could not delete renamed database")


proc checkDynamicLinks() =
  let app = getAppFilename()
  when defined(windows):
    let tool = "dumpbin"
    let args = @["/dependents", app]
  elif defined(macosx):
    let tool = "otool"
    let args = @["-L", app]
  else:
    let tool = "ldd"
    let args = @[app]
  var process = startProcess(tool, workingDir = repoRoot(), args = args,
    options = {poUsePath, poStdErrToStdOut})
  let output = readToEof(process.outputStream)
  let code = process.waitForExit()
  process.close()
  require(code == 0, "VC-07 " & tool & " failed: " & output)
  let appPath = app.toLowerAscii
  for line in output.splitLines():
    let lower = line.toLowerAscii
    if "oxydb" in lower and not ((appPath in lower) or ("dump of file" in lower)):
      raise newException(ValueError, "VC-07 dynamic oxydb dependency: " & line)

try:
  testAbi(); testVc01(); testVc02(); testVc0304(); testVc0506(); checkDynamicLinks()
except CatchableError as e:
  echo "oxydb gate FAILED: ", e.msg
  quit(1)
except Defect as e:
  echo "oxydb gate FAILED: ", e.msg
  quit(1)
echo "oxydb gate PASSED"
