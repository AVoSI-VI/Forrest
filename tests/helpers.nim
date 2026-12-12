import std/[os, osproc, streams, strutils, tempfiles]

type
  RunResult* = object
    exitCode*: int
    output*: string

proc repoRoot*(): string =
  currentSourcePath.parentDir.parentDir

proc programPath*(name: string): string =
  when defined(windows):
    repoRoot() / (name & ".exe")
  else:
    repoRoot() / name

proc cliBin*(): string =
  programPath("Forrest")

proc webBin*(): string =
  programPath("Forrest-web")

proc useIsolatedGlobalConfig*() =
  if getEnv("FORREST_GLOBAL_CONFIG").len > 0:
    return
  let path = getTempDir() / ("forrest-global-" & $getCurrentProcessId() & ".json")
  writeFile(path, "{}\n")
  putEnv("FORREST_GLOBAL_CONFIG", path)

proc buildBinaries*() =
  useIsolatedGlobalConfig()
  let root = repoRoot()
  proc compile(output: string, web: bool) =
    var argv = @["c", "-d:release", "--opt:speed", "--threads:on", "--hints:off"]
    if web:
      argv.add("-d:forrestWeb")
      argv.add("--nimcache:" & (root / "nimcache" / "web"))
    else:
      argv.add("--nimcache:" & (root / "nimcache" / "cli"))
    argv.add("-o:" & output)
    argv.add(root / "Forrest.nim")
    var p = startProcess("nim", workingDir = root, args = argv,
      options = {poUsePath, poParentStreams})
    let code = p.waitForExit()
    p.close()
    doAssert code == 0, "failed to compile " & output
  compile(cliBin(), false)
  compile(webBin(), true)

proc ensureBinariesBuilt*(needWeb: bool = false) =
  useIsolatedGlobalConfig()
  if not fileExists(cliBin()) or (needWeb and not fileExists(webBin())):
    buildBinaries()

proc readToEof*(s: Stream): string =
  ## Reads until EOF. `std/streams.readAll` stops on the first short read,
  ## which truncates Windows pipe output after the child's first line.
  var buf: array[4096, char]
  while true:
    let n = s.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    let prev = result.len
    result.setLen(prev + n)
    copyMem(addr result[prev], addr buf[0], n)

proc run*(bin, dir: string, cmd: varargs[string]): RunResult =
  var argv: seq[string] = @[]
  for part in cmd:
    argv.add(part)
  var p = startProcess(bin, workingDir = dir, args = argv,
    options = {poStdErrToStdOut})
  result.output = readToEof(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc makeSandbox*(): string =
  createTempDir("forrest-", "")

proc isOid*(text: string): bool =
  let value = text.strip()
  if value.len != 64:
    return false
  for ch in value:
    if ch notin {'0'..'9', 'a'..'f'}:
      return false
  true

proc hasSubcommand*(helpText, name: string): bool =
  for line in helpText.splitLines():
    let trimmed = line.strip()
    if trimmed == name or trimmed.startsWith(name & " "):
      return true
  false
