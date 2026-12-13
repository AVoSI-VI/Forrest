import std/[os, osproc, strtabs, strutils]

import helpers
import ../lib/[lmdbstore, oidstore]
export helpers

proc count_tree_records*(repoDir: string): int =
    let n = count_records(repoDir, dbTrees)
    if n.err.len > 0:
        return -1
    n.n

when not defined(posix):
  import ../lib/[filehasher, repopath]

when defined(forrestWeb):
  import std/[httpclient, net]

proc go*(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc runCliEnv*(dir: string, envExtra: openArray[(string, string)],
    cmd: varargs[string]): RunResult =
  var argv: seq[string] = @[]
  for part in cmd:
    argv.add(part)
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env.del("FORREST_TOKEN")
  for (k, v) in envExtra:
    env[k] = v
  var p = startProcess(cliBin(), workingDir = dir, args = argv, env = env,
    options = {poStdErrToStdOut})
  result.output = readToEof(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc countFilesUnder*(dir: string): int =
  if not dirExists(dir):
    return 0
  for kind, path in walkDir(dir):
    if kind == pcDir:
      result += countFilesUnder(path)
    elif kind == pcFile:
      inc result

proc countTmpFiles*(dir: string): int =
  if not dirExists(dir):
    return 0
  for kind, path in walkDir(dir):
    if kind == pcDir:
      result += countTmpFiles(path)
    elif kind == pcFile and ".tmp." in extractFilename(path):
      inc result

proc canCreateSymlinks*(): bool =
  when defined(posix):
    true
  else:
    let probe = makeSandbox()
    defer: remove_dir_safe(probe)
    try:
      create_symlink_entry("target", probe / "lnk")
      symlinkExists(probe / "lnk") and read_symlink_target(probe / "lnk") == "target"
    except CatchableError:
      false

when defined(forrestWeb):
  proc pickFreePort*(): int =
    let sock = newSocket()
    sock.bindAddr(Port(0), "127.0.0.1")
    let (_, p) = sock.getLocalAddr()
    sock.close()
    int(p)

  proc httpReq*(baseUrl, meth, path: string, body: string = "",
      cookie: string = "", csrf: string = "", bearer: string = "",
      timeoutMs: int = 30_000): Response =
    let client = newHttpClient(timeout = timeoutMs)
    defer: client.close()
    var hdrs = newHttpHeaders()
    if body.len > 0:
      hdrs["Content-Type"] = "application/json"
    if cookie.len > 0:
      hdrs["Cookie"] = cookie
    if csrf.len > 0:
      hdrs["X-CSRF-Token"] = csrf
    if bearer.len > 0:
      hdrs["Authorization"] = "Bearer " & bearer
    let hm = case meth
      of "POST": HttpPost
      of "PUT": HttpPut
      of "PATCH": HttpPatch
      of "DELETE": HttpDelete
      else: HttpGet
    client.request(baseUrl & path, httpMethod = hm, body = body, headers = hdrs)

  proc extractCookie*(resp: Response): string =
    if not resp.headers.hasKey("set-cookie"):
      return ""
    for raw in seq[string](resp.headers["set-cookie"]):
      for part in raw.split(';'):
        let t = part.strip()
        if t.startsWith("forrest_session="):
          return t
    ""

  proc startWebServer*(dataDir: string): tuple[procHandle: Process, baseUrl: string] =
    let port = pickFreePort()
    var env = newStringTable()
    for k, v in envPairs():
      env[k] = v
    env["FORREST_LISTEN_ADDR"] = "127.0.0.1"
    env["FORREST_LISTEN_PORT"] = $port
    env["FORREST_DATA_DIR"] = dataDir
    env["FORREST_STORE"] = "sqlite"
    env["FORREST_SECRET_KEY"] = "0123456789abcdef0123456789abcdef0123456789"
    env["FORREST_RATE_LIMIT_RPM"] = "0"
    env["FORREST_WEB_DIR"] = repoRoot() / "web"
    let p = startProcess(webBin(), workingDir = repoRoot(), args = @["serve"],
      env = env, options = {poStdErrToStdOut})
    let baseUrl = "http://127.0.0.1:" & $port
    var ready = false
    for _ in 0 ..< 60:
      try:
        let r = httpReq(baseUrl, "GET", "/healthz")
        if r.code == Http200:
          ready = true
          break
      except CatchableError:
        discard
      sleep(100)
    doAssert ready, "Forrest-web failed to start"
    (p, baseUrl)

  proc stopWebServer*(srv: tuple[procHandle: Process, baseUrl: string]) =
    srv.procHandle.kill()
    discard srv.procHandle.waitForExit()
    srv.procHandle.close()
