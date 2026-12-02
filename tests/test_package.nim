import std/[algorithm, os, osproc, streams, strutils, unittest]

import checksums/sha2

import helpers

proc hostSlug(): string =
  case hostOS
  of "linux":
    if hostCPU == "amd64": "linux-amd64" else: ""
  of "macosx":
    if hostCPU == "arm64": "macos-arm64" else: ""
  of "windows":
    if hostCPU == "amd64": "windows-amd64" else: ""
  else:
    ""

proc sha256Hex(path: string): string =
  var state = initSha_256()
  state.update(readFile(path))
  let digest = state.digest()
  const digits = "0123456789abcdef"
  result = newString(digest.len * 2)
  var i = 0
  for ch in digest:
    let b = ord(ch)
    result[i] = digits[b shr 4]
    result[i + 1] = digits[b and 0xf]
    i += 2

proc runBash(args: seq[string], inherit: bool): RunResult =
  var opts = {poStdErrToStdOut, poUsePath}
  if inherit:
    opts.incl(poParentStreams)
  var p = startProcess("bash", workingDir = repoRoot(), args = args, options = opts)
  if not inherit:
    result.output = p.outputStream.readAll()
  result.exitCode = p.waitForExit()
  p.close()

suite "package release":
  test "script rejects a missing or unknown slug":
    let script = repoRoot() / "scripts" / "package-release.sh"
    let dist = repoRoot() / "dist"
    createDir(dist)
    writeFile(dist / "keep.txt", "keep\n")
    let missing = runBash(@[script], false)
    check missing.exitCode == 2
    check "usage:" in missing.output
    let unknown = runBash(@[script, "linux-arm64"], false)
    check unknown.exitCode == 2
    check "unsupported platform slug" in unknown.output
    check readFile(dist / "keep.txt") == "keep\n"
    removeFile(dist / "keep.txt")

  test "script builds isolated cli and web binaries":
    let slug = hostSlug()
    check slug.len > 0
    let root = repoRoot()
    let script = root / "scripts" / "package-release.sh"
    let built = runBash(@[script, slug], true)
    check built.exitCode == 0

    let suffix = when defined(windows): ".exe" else: ""
    let cliName = "Forrest-cli-" & slug & suffix
    let webName = "Forrest-web-" & slug & suffix
    let dist = root / "dist"
    let cli = dist / cliName
    let web = dist / webName
    check fileExists(cli)
    check fileExists(web)
    check fileExists(dist / "SHA256SUMS.txt")

    var names: seq[string] = @[]
    for kind, path in walkDir(dist):
      check kind == pcFile
      names.add(path.extractFilename)
    names.sort()
    check names == @[cliName, webName, "SHA256SUMS.txt"].sorted()

    var listed = 0
    for line in readFile(dist / "SHA256SUMS.txt").strip.splitLines():
      let parts = line.splitWhitespace()
      check parts.len == 2
      check parts[0] == sha256Hex(dist / parts[1])
      listed += 1
    check listed == 2

    let cliHelp = run(cli, root, "--help")
    check cliHelp.exitCode == 0
    check not hasSubcommand(cliHelp.output, "serve")
    let webHelp = run(web, root, "--help")
    check webHelp.exitCode == 0
    check hasSubcommand(webHelp.output, "serve")

    check "Forrest serve is not implemented yet" notin readFile(cli)
    check "Forrest serve is not implemented yet" in readFile(web)

    let dir = makeSandbox()
    defer: removeDir(dir)
    let init = run(cli, dir, "init")
    check init.exitCode == 0
    check "Initalized empty Forrest repository" in init.output
    check dirExists(dir / ".Forrest")
    let status = run(cli, dir, "status")
    check status.exitCode == 0
    check "Staged:" in status.output
    check "Untracked:" in status.output
    check run(web, dir, "status").exitCode == 0
    let serve = run(web, dir, "serve")
    check serve.exitCode == QuitFailure
    check "not implemented yet" in serve.output
    check run(cli, dir, "serve").exitCode != 0
