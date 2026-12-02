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
    var argv = @["c", "--hints:off"]
    if web:
      argv.add("-d:forrestWeb")
      argv.add("--threads:on")
    argv.add("-o:" & output)
    argv.add(root / "Forrest.nim")
    var p = startProcess("nim", workingDir = root, args = argv,
      options = {poUsePath, poParentStreams})
    let code = p.waitForExit()
    p.close()
    doAssert code == 0, "failed to compile " & output
  compile(cliBin(), false)
  compile(webBin(), true)

proc run*(bin, dir: string, cmd: varargs[string]): RunResult =
  var argv: seq[string] = @[]
  for part in cmd:
    argv.add(part)
  var p = startProcess(bin, workingDir = dir, args = argv,
    options = {poStdErrToStdOut})
  result.output = p.outputStream.readAll()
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
  return true

proc hasSubcommand*(helpText, name: string): bool =
  for line in helpText.splitLines():
    let trimmed = line.strip()
    if trimmed == name or trimmed.startsWith(name & " "):
      return true
  return false
