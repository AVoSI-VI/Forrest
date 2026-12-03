import std/[os, strutils, sysrand, times]

type
  ClockProc* = proc(): Time {.gcsafe.}

  ServerConfig* = object
    listenAddr*: string
    listenPort*: int
    dataDir*: string
    storeKind*: string
    webDir*: string
    secretKey*: string
    adminBootstrapToken*: string
    tlsExternal*: bool
    maxBodyBytes*: int
    sessionTtlHours*: int
    rateLimitRpm*: int
    pbkdf2Iterations*: int
    clock*: ClockProc

const
  ForrestVersion* = "0.2.0"
  DefaultPbkdf2Iterations* = 210_000

proc defaultClock*(): Time {.gcsafe.} =
  getTime()

proc formatIsoUtc*(t: Time): string {.gcsafe.} =
  t.utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc nowTime*(cfg: ServerConfig): Time {.gcsafe.} =
  if cfg.clock != nil:
    cfg.clock()
  else:
    getTime()

proc nowIso*(cfg: ServerConfig): string {.gcsafe.} =
  formatIsoUtc(cfg.nowTime())

proc futureIso*(cfg: ServerConfig, secondsFromNow: int64): string {.gcsafe.} =
  formatIsoUtc(cfg.nowTime() + initDuration(seconds = secondsFromNow))

proc randomHexBytes(numBytes: int): string =
  var buf = newSeq[byte](numBytes)
  if not urandom(buf):
    raise newException(OSError, "failed to read system randomness")
  const digits = "0123456789abcdef"
  result = newString(numBytes * 2)
  for i, b in buf:
    result[i * 2] = digits[int(b shr 4)]
    result[i * 2 + 1] = digits[int(b and 0x0f)]

proc parseEnvInt(name: string, defaultVal: int): int =
  let raw = getEnv(name).strip()
  if raw.len == 0:
    return defaultVal
  try:
    parseInt(raw)
  except ValueError:
    raise newException(ValueError, name & " must be an integer")

proc parseEnvBool(name: string, defaultVal: bool): bool =
  let raw = getEnv(name).strip().toLowerAscii
  if raw.len == 0:
    return defaultVal
  case raw
  of "true", "1", "yes", "on": true
  of "false", "0", "no", "off": false
  else:
    raise newException(ValueError, name & " must be true or false")

proc defaultConfig*(): ServerConfig =
  ServerConfig(
    listenAddr: "127.0.0.1",
    listenPort: 7070,
    dataDir: "./forrest-data",
    storeKind: "sqlite",
    webDir: "./web",
    secretKey: "",
    adminBootstrapToken: "",
    tlsExternal: false,
    maxBodyBytes: 67_108_864,
    sessionTtlHours: 168,
    rateLimitRpm: 180,
    pbkdf2Iterations: DefaultPbkdf2Iterations,
    clock: defaultClock
  )

proc loadConfigFromEnv*(): ServerConfig =
  result = defaultConfig()
  let listenAddr = getEnv("FORREST_LISTEN_ADDR").strip()
  if listenAddr.len > 0:
    result.listenAddr = listenAddr
  result.listenPort = parseEnvInt("FORREST_LISTEN_PORT", result.listenPort)
  let dataDir = getEnv("FORREST_DATA_DIR").strip()
  if dataDir.len > 0:
    result.dataDir = dataDir
  let storeKind = getEnv("FORREST_STORE").strip().toLowerAscii
  if storeKind.len > 0:
    result.storeKind = storeKind
  let webDir = getEnv("FORREST_WEB_DIR").strip()
  if webDir.len > 0:
    result.webDir = webDir
  result.secretKey = getEnv("FORREST_SECRET_KEY")
  result.adminBootstrapToken = getEnv("FORREST_ADMIN_BOOTSTRAP_TOKEN").strip()
  result.tlsExternal = parseEnvBool("FORREST_TLS_EXTERNAL", result.tlsExternal)
  result.maxBodyBytes = parseEnvInt("FORREST_MAX_BODY_BYTES", result.maxBodyBytes)
  result.sessionTtlHours = parseEnvInt("FORREST_SESSION_TTL_HOURS", result.sessionTtlHours)
  result.rateLimitRpm = parseEnvInt("FORREST_RATE_LIMIT_RPM", result.rateLimitRpm)
  if result.storeKind == "mem" and result.secretKey.len == 0:
    result.secretKey = randomHexBytes(32)

proc validateConfig*(cfg: ServerConfig) =
  if cfg.listenAddr.len == 0:
    raise newException(ValueError, "FORREST_LISTEN_ADDR cannot be empty")
  if cfg.listenPort < 0 or cfg.listenPort > 65535:
    raise newException(ValueError, "FORREST_LISTEN_PORT must be 0..65535")
  if cfg.storeKind notin ["sqlite", "mem"]:
    raise newException(ValueError, "FORREST_STORE must be 'sqlite' or 'mem'")
  if cfg.storeKind == "sqlite" and cfg.secretKey.len < 32:
    raise newException(ValueError,
      "FORREST_SECRET_KEY must be at least 32 bytes when FORREST_STORE=sqlite")
  if cfg.maxBodyBytes < 1024:
    raise newException(ValueError, "FORREST_MAX_BODY_BYTES must be >= 1024")
  if cfg.sessionTtlHours < 1:
    raise newException(ValueError, "FORREST_SESSION_TTL_HOURS must be >= 1")
  if cfg.rateLimitRpm < 0:
    raise newException(ValueError, "FORREST_RATE_LIMIT_RPM must be >= 0")
