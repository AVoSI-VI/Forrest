import std/[os, strutils, tables, unittest]

import jsony

import helpers
import ../lib/diffengine
import ../cli/[commitbase, data]
import ../lib/serializeinteractions
import ../TYPEDEFS/commitObj

let globalDir = makeSandbox()
putEnv("FORREST_GLOBAL_CONFIG", globalDir / "global.json")
writeFile(globalDir / "global.json", "{}\n")
buildBinaries()

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc clearAuthor() =
  delEnv("FORREST_AUTHOR_NAME")
  delEnv("FORREST_AUTHOR_EMAIL")

proc isHexPrefix(value: string): bool =
  if value.len < 8:
    return false
  for i in 0 .. 7:
    if value[i] notin {'0' .. '9', 'a' .. 'f'}:
      return false
  true

proc subjects(output: string): seq[string] =
  for line in output.splitLines:
    if line.len >= 8 and isHexPrefix(line) and (line.len == 8 or line[8] == ' '):
      if line.len == 8:
        result.add("")
      else:
        result.add(line[9 .. ^1])

proc hasTimestamp(output: string): bool =
  for line in output.splitLines:
    let trimmed = line.strip
    if not trimmed.startsWith("Date:"):
      continue
    let value = trimmed[5 .. ^1].strip
    if value.len != 20 or value[10] != 'T' or value[^1] != 'Z':
      return false
    return value[4] == '-' and value[7] == '-' and value[13] == ':' and value[16] == ':'
  false

proc blankCommit(message, timestamp: string, parents: seq[string]): COMMIT =
  result.commitMessage = message
  result.timestamp = timestamp
  result.parents = parents
  result.commitContent = initTable[string, seq[string]]()
  result.changes = initTable[string, seq[string]]()

suite "diff engine":
  test "text hunks, empty files, binaries, and diffstat":
    let modified = compare_file("./f", "a\nb\nc\n", "a\nx\nc\n", true, true)
    check modified.changed
    check modified.body == """diff --forrest a/./f b/./f
--- a/./f
+++ b/./f
@@ -1,3 +1,3 @@
 a
-b
+x
 c
"""
    check modified.row.additions == 1
    check modified.row.deletions == 1
    check render_stat(@[modified.row]) == """ ./f | 2 +-
 1 file changed, 1 insertion(+), 1 deletion(-)
"""

    let created = compare_file("./f", "", "hi\n", false, true)
    check created.body == """diff --forrest a/./f b/./f
new file
--- /dev/null
+++ b/./f
@@ -0,0 +1 @@
+hi
"""

    let removed = compare_file("./f", "hi\n", "", true, false)
    check "deleted file" in removed.body
    check "-hi" in removed.body
    check "@@ -1 +0,0 @@" in removed.body

    let newline = compare_file("./f", "foo\n", "foo", true, true)
    check "\\ No newline at end of file" in newline.body
    check "-foo" in newline.body
    check "+foo" in newline.body

    let same = compare_file("./f", "same\n", "same\n", true, true)
    check not same.changed
    check same.body.len == 0

    let emptyFile = compare_file("./empty", "", "", false, true)
    check emptyFile.changed
    check "new file" in emptyFile.body
    check "@@" notin emptyFile.body
    check render_stat(@[emptyFile.row]) == """ ./empty | 0
 1 file changed
"""

    check is_binary("a\0b")
    check not is_binary("hello\n")
    let binary = compare_file("./f", "a\0b", "a\0c", true, true)
    check binary.row.binary
    check "Binary files a/./f and b/./f differ" in binary.body
    check "@@" notin binary.body
    check render_stat(@[binary.row]) == """ ./f | Bin
 1 file changed
"""

suite "history walk":
  test "newer parent is printed before an older parent, then the legacy root":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    let rootRaw = """{"commitMessage":"root","commitContent":{},"changes":{}}"""
    let rootOid = write_commit_objects(rootRaw, repo)
    let root = get_commit(rootOid, repo)
    check root.commitMessage == "root"
    check root.authorName.len == 0
    check root.authorEmail.len == 0
    check root.timestamp.len == 0
    check root.parents.len == 0
    var newer = blankCommit("newer-side", "2023-01-01T00:00:00Z", @[rootOid])
    newer.changes["./only-new.txt"] = @["abc"]
    let newerOid = write_commit_objects(newer.toJson(), repo)
    let olderOid = write_commit_objects(blankCommit("older-side", "2021-01-01T00:00:00Z", @[rootOid]).toJson(), repo)
    let mergeOid = write_commit_objects(blankCommit("merged", "2024-01-01T00:00:00Z", @[olderOid, newerOid]).toJson(), repo)
    point_branch("main", mergeOid, repo)
    let logged = go(dir, "log", "--oneline")
    check logged.exitCode == 0
    check subjects(logged.output) == @["merged", "newer-side", "older-side", "root"]
    let limited = go(dir, "log", "--oneline", "--limit", "2")
    check subjects(limited.output) == @["merged", "newer-side"]
    let filtered = go(dir, "log", "--oneline", "--path", "only-new.txt")
    check subjects(filtered.output) == @["newer-side"]
    let shown = go(dir, "show", "--oid", mergeOid)
    check shown.exitCode == 0
    check "Parents: " & olderOid & " " & newerOid in shown.output
    let missing = go(dir, "log", "--oid", "no-such-ref")
    check missing.exitCode == QuitFailure
    check "ref not found" in missing.output
    let outside = go(dir, "log", "--path", "../outside.txt")
    check outside.exitCode == QuitFailure
    check "outside" in outside.output

  test "a pre-metadata array commit loads and prints":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    let raw = """["legacy-array",{"./a.txt":["bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"]},{}]"""
    let oid = write_commit_objects(raw, repo)
    let parsed = get_commit(oid, repo)
    check parsed.commitMessage == "legacy-array"
    check parsed.authorName.len == 0
    check parsed.parents.len == 0
    let logged = go(dir, "log", "--oid", oid)
    check logged.exitCode == 0
    check "legacy-array" in logged.output
    check "Parents: (none)" in logged.output
    check "Author:  <>" in logged.output

  test "a parentless object commit diffs against an empty tree":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    let repo = dir / ".Forrest"
    writeFile(dir / "a.txt", "legacy\n")
    let blob = hash_object(dir / "a.txt", repo)
    let raw = "{\"commitMessage\":\"legacy-object\",\"commitContent\":{\"./a.txt\":[\"" &
      blob & "\"]},\"changes\":{\"./a.txt\":[\"" & blob & "\"]}}"
    let oid = write_commit_objects(raw, repo)
    let parsed = get_commit(oid, repo)
    check parsed.timestamp.len == 0
    check parsed.parents.len == 0
    let shown = go(dir, "show", "--oid", oid)
    check shown.exitCode == 0
    check "legacy-object" in shown.output
    check "new file" in shown.output
    check "+legacy" in shown.output

suite "commit metadata and diffs":
  test "log order, show, and author precedence":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    defer: clearAuthor()
    check go(dir, "init").exitCode == 0
    let empty = go(dir, "log")
    check empty.exitCode == 0
    check "no commits" in empty.output
    check go(dir, "show").exitCode == QuitFailure
    check go(dir, "config", "--set", "user.name", "Grace Hopper").exitCode == 0
    check go(dir, "config", "--set", "user.email", "grace@example.com").exitCode == 0
    writeFile(dir / "a.txt", "one\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let first = go(dir, "commit", "-m", "first")
    check isOid(first.output)
    let firstShow = go(dir, "show")
    check "Grace Hopper <grace@example.com>" in firstShow.output
    check hasTimestamp(firstShow.output)
    check "new file" in firstShow.output
    check "+one" in firstShow.output
    putEnv("FORREST_AUTHOR_NAME", "Ada Lovelace")
    putEnv("FORREST_AUTHOR_EMAIL", "ada@example.com")
    writeFile(dir / "a.txt", "one\ntwo\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let second = go(dir, "commit", "-m", "second")
    check isOid(second.output)
    writeFile(dir / "b.txt", "bee-only\n")
    check go(dir, "add", "b.txt").exitCode == 0
    let third = go(dir, "commit", "-m", "third")
    check isOid(third.output)
    check subjects(go(dir, "log", "--oneline").output) == @["third", "second", "first"]
    check subjects(go(dir, "log", "--oneline", "--limit", "1").output) == @["third"]
    let head = go(dir, "show", "--oid", "main")
    check "Ada Lovelace <ada@example.com>" in head.output
    check "bee-only" in head.output
    check "Grace Hopper" notin head.output
    let older = go(dir, "show", "--oid", first.output.strip)
    check "Grace Hopper <grace@example.com>" in older.output
    let stat = go(dir, "log", "--stat", "--limit", "1", "--path", "b.txt")
    check "third" in stat.output
    check "./b.txt" in stat.output
    check "insertion" in stat.output
    check "second" notin stat.output

  test "worktree diff, staged diff, binary files, and commit ranges":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "one\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let first = go(dir, "commit", "-m", "first")
    check isOid(first.output)
    writeFile(dir / "a.txt", "two\n")
    let unstaged = go(dir, "diff")
    check unstaged.exitCode == 0
    check "-one" in unstaged.output
    check "+two" in unstaged.output
    let fromWork = go(dir, "diff", "--from", first.output.strip)
    check "-one" in fromWork.output
    check "+two" in fromWork.output
    check "-one" notin go(dir, "diff", "--staged").output
    check go(dir, "add", "a.txt").exitCode == 0
    check "-one" notin go(dir, "diff").output
    let staged = go(dir, "diff", "--staged")
    check "-one" in staged.output
    check "+two" in staged.output
    writeFile(dir / "a.txt", "three\n")
    let both = go(dir, "diff")
    check "-two" in both.output
    check "+three" in both.output
    check "+two" in go(dir, "diff", "--staged").output
    check "+three" notin go(dir, "diff", "--staged").output
    check go(dir, "add", "a.txt").exitCode == 0
    let committed = go(dir, "commit", "-m", "second")
    check isOid(committed.output)
    removeFile(dir / "a.txt")
    let deleted = go(dir, "diff")
    check "deleted file" in deleted.output
    check "-three" in deleted.output
    check "deleted file" notin go(dir, "diff", "--staged").output
    check go(dir, "add", "a.txt").exitCode == 0
    check "deleted file" in go(dir, "diff", "--staged").output
    check "deleted file" notin go(dir, "diff").output
    writeFile(dir / "a.txt", "three\n")
    check go(dir, "add", "a.txt").exitCode == 0
    writeFile(dir / "bin.dat", "a\0b")
    check go(dir, "add", "bin.dat").exitCode == 0
    check isOid(go(dir, "commit", "-m", "binary").output)
    writeFile(dir / "bin.dat", "a\0c")
    let binDiff = go(dir, "diff")
    check "Binary files" in binDiff.output
    check "@@" notin binDiff.output
    check "Binary files" notin go(dir, "diff", "--staged").output
    check go(dir, "add", "bin.dat").exitCode == 0
    check "Binary files" notin go(dir, "diff").output
    check "Binary files" in go(dir, "diff", "--staged").output
    let ranged = go(dir, "diff", "--from", first.output.strip, "--to", committed.output.strip)
    check "-one" in ranged.output
    check "+three" in ranged.output
    let toOnly = go(dir, "diff", "--to", first.output.strip)
    check "-three" in toOnly.output
    check "+one" in toOnly.output
    writeFile(dir / "b.txt", "bee-only\n")
    check go(dir, "add", "b.txt").exitCode == 0
    let withBee = go(dir, "commit", "-m", "bee")
    check isOid(withBee.output)
    let onlyA = go(dir, "diff", "--from", committed.output.strip, "--to", withBee.output.strip, "a.txt")
    check onlyA.output.len == 0
    let onlyB = go(dir, "diff", "--from", committed.output.strip, "--to", withBee.output.strip, "b.txt")
    check "bee-only" in onlyB.output
    check "a.txt" notin onlyB.output
    let bad = go(dir, "diff", "--staged", "--from", "HEAD")
    check bad.exitCode == QuitFailure
    check "--staged cannot be combined" in bad.output

  test "a merge commit walks both parents":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "a\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "root").output)
    check go(dir, "checkout", "-t", "feature", "-c").exitCode == 0
    writeFile(dir / "b.txt", "b\n")
    check go(dir, "add", "b.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "feature-side").output)
    check go(dir, "checkout", "-t", "main").exitCode == 0
    writeFile(dir / "c.txt", "c\n")
    check go(dir, "add", "c.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "main-side").output)
    let merged = go(dir, "merge", "-t", "feature")
    check merged.exitCode == 0
    check "merge staged" in merged.output
    check isOid(go(dir, "commit", "-m", "merge-commit").output)
    let lines = subjects(go(dir, "log", "--oneline").output)
    check lines.len == 4
    check lines[0] == "merge-commit"
    check lines[^1] == "root"
    check "feature-side" in lines
    check "main-side" in lines
    let filtered = subjects(go(dir, "log", "--oneline", "--path", "b.txt").output)
    check filtered == @["merge-commit", "feature-side"] or filtered == @["feature-side", "merge-commit"]

suite "command list":
  test "help lists log, show, and diff":
    let help = run(cliBin(), repoRoot(), "--help")
    check help.exitCode == 0
    check hasSubcommand(help.output, "log")
    check hasSubcommand(help.output, "show")
    check hasSubcommand(help.output, "diff")
    let logHelp = run(cliBin(), repoRoot(), "log", "--help")
    check "--oneline" in logHelp.output
    check "--stat" in logHelp.output
