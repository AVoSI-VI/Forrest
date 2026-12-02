import std/[os, strutils, tables, unittest]

import helpers
import ../cli/commitbase
import ../lib/[filehasher, serializeinteractions]

let globalDir = makeSandbox()
putEnv("FORREST_GLOBAL_CONFIG", globalDir / "global.json")
writeFile(globalDir / "global.json", "{}\n")
buildBinaries()

proc go(dir: string, cmd: varargs[string]): RunResult =
  run(cliBin(), dir, cmd)

proc clearAuthor() =
  delEnv("FORREST_AUTHOR_NAME")
  delEnv("FORREST_AUTHOR_EMAIL")

suite "tags and ref resolution":
  test "lightweight, annotated, duplicate, force, delete, and prefix resolution":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    defer: clearAuthor()
    check go(dir, "init").exitCode == 0
    putEnv("FORREST_AUTHOR_NAME", "Ada Lovelace")
    putEnv("FORREST_AUTHOR_EMAIL", "ada@example.com")

    writeFile(dir / "a.txt", "one\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c1 = go(dir, "commit", "-m", "first").output.strip
    check isOid(c1)

    writeFile(dir / "a.txt", "two\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c2 = go(dir, "commit", "-m", "second").output.strip
    check isOid(c2)

    check go(dir, "tag", "v0.1", c1).exitCode == 0
    check go(dir, "tag", "v1.0", "-m", "Release 1.0").exitCode == 0

    let listed = go(dir, "tag")
    check listed.exitCode == 0
    check listed.output.strip.splitLines == @["v0.1", "v1.0"]

    let tags = return_tags_as_table(dir / ".Forrest")
    check tags["v0.1"].oid == c1
    check not tags["v0.1"].annotated
    check tags["v1.0"].oid == c2
    check tags["v1.0"].annotated
    check tags["v1.0"].message == "Release 1.0"
    check tags["v1.0"].tagger == "Ada Lovelace <ada@example.com>"
    check tags["v1.0"].timestamp.endsWith("Z")

    let dup = go(dir, "tag", "v1.0")
    check dup.exitCode == QuitFailure
    check "already exists" in dup.output
    check go(dir, "tag", "--force", "v1.0", c1).exitCode == 0
    check return_tags_as_table(dir / ".Forrest")["v1.0"].oid == c1
    check go(dir, "tag", "-f", "v1.0", "-m", "Release 1.0 final").exitCode == 0
    check return_tags_as_table(dir / ".Forrest")["v1.0"].oid == c2

    check go(dir, "tag", "HEAD").exitCode == QuitFailure
    check go(dir, "tag", "bad..tag").exitCode == QuitFailure

    let repo = dir / ".Forrest"
    check resolve_ref_or_oid("HEAD", repo).oid == c2
    check resolve_ref_or_oid("main", repo).oid == c2
    check resolve_ref_or_oid("v0.1", repo).oid == c1
    check resolve_ref_or_oid(c1[0 .. 7], repo).oid == c1
    check resolve_ref_or_oid(c1[0 .. 6], repo).error.len > 0

    # Synthetic ambiguous prefix check
    let ambig1 = "abcdef12" & repeat('0', 56)
    let ambig2 = "abcdef12" & repeat('1', 56)
    createDir(repo / "commits" / "ab")
    writeFile(repo / "commits" / "ab" / ambig1[2 .. ^1], "{}\n")
    writeFile(repo / "commits" / "ab" / ambig2[2 .. ^1], "{}\n")
    let ambig = resolve_ref_or_oid("abcdef12", repo)
    check ambig.oid.len == 0
    check "ambiguous" in ambig.error
    check resolve_ref_or_oid("abcdef120", repo).oid == ambig1

    let shownTag = go(dir, "show", "--oid", "v1.0")
    check shownTag.exitCode == 0
    check "tag v1.0" in shownTag.output
    check "Release 1.0 final" in shownTag.output
    check "+two" in shownTag.output

    let shownPrefix = go(dir, "show", "--oid", c1[0 .. 7])
    check shownPrefix.exitCode == 0
    check "first" in shownPrefix.output

    let diffTags = go(dir, "diff", "--from", "v0.1", "--to", "v1.0")
    check diffTags.exitCode == 0
    check "-one" in diffTags.output
    check "+two" in diffTags.output

    let logTag = go(dir, "log", "--oid", "v0.1", "--oneline")
    check logTag.exitCode == 0
    check "first" in logTag.output
    check "second" notin logTag.output

    check go(dir, "tag", "--delete", "v0.1").exitCode == 0
    check go(dir, "tag").output.strip == "v1.0"
    check go(dir, "tag", "-d", "v0.1").exitCode == QuitFailure

  test "checkout by tag enters detached HEAD and recovers cleanly":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "v1\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c1 = go(dir, "commit", "-m", "v1").output.strip
    check go(dir, "tag", "rel-1", "-m", "first release").exitCode == 0

    writeFile(dir / "a.txt", "v2\n")
    check go(dir, "add", "a.txt").exitCode == 0
    let c2 = go(dir, "commit", "-m", "v2").output.strip
    check isOid(c2)

    let co = go(dir, "checkout", "-t", "rel-1")
    check co.exitCode == 0
    check "HEAD is now at " & c1[0 .. 7] in co.output
    check readFile(dir / "a.txt") == "v1\n"

    let br = go(dir, "branch")
    check "* (HEAD detached at " & c1[0 .. 7] & ")" in br.output
    check "  main" in br.output
    check go(dir, "branch", "-m", "nope").exitCode == QuitFailure

    writeFile(dir / "detached.txt", "side\n")
    check go(dir, "add", "detached.txt").exitCode == 0
    let cDet = go(dir, "commit", "-m", "detached commit").output.strip
    check isOid(cDet)
    check not return_branches_as_table(dir / ".Forrest").hasKey(c1)

    check go(dir, "checkout", "-t", "rescue", "-c").exitCode == 0
    check "* rescue" in go(dir, "branch").output
    check go(dir, "checkout", "-t", "main").exitCode == 0
    check readFile(dir / "a.txt") == "v2\n"
    check not fileExists(dir / "detached.txt")

suite "branch lifecycle":
  test "delete merged, refuse unmerged, forceDelete, and rename":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / "a.txt", "base\n")
    check go(dir, "add", "a.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "base").output)

    check go(dir, "checkout", "-t", "unmerged", "-c").exitCode == 0
    writeFile(dir / "u.txt", "wip\n")
    check go(dir, "add", "u.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "wip").output)

    check go(dir, "checkout", "-t", "main").exitCode == 0
    check go(dir, "checkout", "-t", "merged", "-c").exitCode == 0
    writeFile(dir / "m.txt", "done\n")
    check go(dir, "add", "m.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "done").output)

    check go(dir, "checkout", "-t", "main").exitCode == 0
    check go(dir, "merge", "-t", "merged").exitCode == 0

    let delCurrent = go(dir, "branch", "-d", "main")
    check delCurrent.exitCode == QuitFailure
    check "current branch" in delCurrent.output

    let delUnmerged = go(dir, "branch", "--delete", "unmerged")
    check delUnmerged.exitCode == QuitFailure
    check "not fully merged" in delUnmerged.output

    check go(dir, "branch", "-D", "unmerged").exitCode == 0
    check "unmerged" notin go(dir, "branch").output

    check go(dir, "branch", "-d", "merged").exitCode == 0
    check "merged" notin go(dir, "branch").output

    check go(dir, "branch", "side").exitCode == 0
    check go(dir, "branch", "-m", "side", "side-renamed").exitCode == 0
    check "side-renamed" in go(dir, "branch").output
    check "* main" in go(dir, "branch").output

    check go(dir, "branch", "--move", "trunk").exitCode == 0
    check "* trunk" in go(dir, "branch").output
    check readFile(dir / ".Forrest" / "HEAD").strip == "trunk"

    let dupRename = go(dir, "branch", "-m", "trunk", "side-renamed")
    check dupRename.exitCode == QuitFailure
    check "already exists" in dupRename.output

suite "worktree rm, mv, and clean":
  test "rm removes worktree files, rm --cached keeps on disk, and respects dirty guard":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    createDir(dir / "sub")
    writeFile(dir / "keep.txt", "keep\n")
    writeFile(dir / "drop.txt", "drop\n")
    writeFile(dir / "dirty.txt", "clean\n")
    writeFile(dir / "sub" / "nested.txt", "nested\n")
    check go(dir, "add", ".").exitCode == 0
    check isOid(go(dir, "commit", "-m", "seed").output)

    check go(dir, "rm", "drop.txt").exitCode == 0
    check not fileExists(dir / "drop.txt")
    check "deleted: ./drop.txt" in go(dir, "status").output

    check go(dir, "rm", "--cached", "keep.txt").exitCode == 0
    check fileExists(dir / "keep.txt")
    let st = go(dir, "status")
    check "deleted: ./keep.txt" in st.output
    check "./keep.txt" in st.output

    writeFile(dir / "dirty.txt", "modified\n")
    let refused = go(dir, "rm", "dirty.txt")
    check refused.exitCode == QuitFailure
    check "local modifications" in refused.output
    check fileExists(dir / "dirty.txt")
    check go(dir, "rm", "--force", "dirty.txt").exitCode == 0
    check not fileExists(dir / "dirty.txt")

    check go(dir, "rm", "sub").exitCode == 0
    check not fileExists(dir / "sub" / "nested.txt")
    check not dirExists(dir / "sub")

    check go(dir, "rm", "nonexistent.txt").exitCode == QuitFailure
    check go(dir, "rm", "../outside.txt").exitCode == QuitFailure

    check isOid(go(dir, "commit", "-m", "removals").output)
    check fileExists(dir / "keep.txt")
    check "./keep.txt" in go(dir, "status").output

  test "mv preserves OID history chain across commit and supports directories":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0

    writeFile(dir / "old.txt", "v1\n")
    let oid1 = hash_contents_for_OID("v1\n")
    check go(dir, "add", "old.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "v1").output)

    writeFile(dir / "old.txt", "v2\n")
    let oid2 = hash_contents_for_OID("v2\n")
    check go(dir, "add", "old.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "v2").output)

    let moved = go(dir, "mv", "old.txt", "renamed.txt")
    check moved.exitCode == 0
    check not fileExists(dir / "old.txt")
    check readFile(dir / "renamed.txt") == "v2\n"

    let stBefore = go(dir, "status")
    check "deleted: ./old.txt" in stBefore.output
    check "new: ./renamed.txt" in stBefore.output

    let histBefore = go(dir, "show_oid_history", "--fileandpath", "renamed.txt")
    check oid1 in histBefore.output
    check oid2 in histBefore.output

    check isOid(go(dir, "commit", "-m", "move file").output)
    let histAfter = go(dir, "show_oid_history", "--fileandpath", "renamed.txt")
    check oid1 in histAfter.output
    check oid2 in histAfter.output

    writeFile(dir / "renamed.txt", "v3\n")
    let oid3 = hash_contents_for_OID("v3\n")
    check go(dir, "add", "renamed.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "v3").output)
    let histV3 = go(dir, "show_oid_history", "--fileandpath", "renamed.txt")
    check oid1 in histV3.output
    check oid2 in histV3.output
    check oid3 in histV3.output

    createDir(dir / "pkg")
    check go(dir, "mv", "renamed.txt", "pkg").exitCode == 0
    check fileExists(dir / "pkg" / "renamed.txt")
    check isOid(go(dir, "commit", "-m", "into pkg").output)
    check go(dir, "mv", "pkg", "src").exitCode == 0
    check fileExists(dir / "src" / "renamed.txt")
    let histDir = go(dir, "show_oid_history", "--fileandpath", "src/renamed.txt")
    check oid1 in histDir.output
    check oid3 in histDir.output

    writeFile(dir / "other.txt", "clash\n")
    check go(dir, "mv", "src/renamed.txt", "other.txt").exitCode == QuitFailure
    check go(dir, "mv", "--force", "src/renamed.txt", "other.txt").exitCode == 0
    check readFile(dir / "other.txt") == "v3\n"

    writeFile(dir / "untracked.txt", "x\n")
    check go(dir, "mv", "untracked.txt", "dest.txt").exitCode == QuitFailure
    check go(dir, "mv", "other.txt", "../escape.txt").exitCode == QuitFailure

  test "clean handles --dryRun, --force, --dirs, and --ignored with .clearing":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    writeFile(dir / ".clearing", "*.log\nbuild/\n")
    createDir(dir / "tracked")
    writeFile(dir / "tracked" / "keep.txt", "keep\n")
    check go(dir, "add", ".clearing", "tracked/keep.txt").exitCode == 0
    check isOid(go(dir, "commit", "-m", "init").output)

    writeFile(dir / "staged.txt", "staged\n")
    check go(dir, "add", "staged.txt").exitCode == 0

    writeFile(dir / "junk.tmp", "junk\n")
    writeFile(dir / "tracked" / "extra.tmp", "extra\n")
    writeFile(dir / "debug.log", "ignored\n")
    createDir(dir / "untracked_dir")
    writeFile(dir / "untracked_dir" / "a.txt", "dir-junk\n")
    createDir(dir / "mixed_dir")
    writeFile(dir / "mixed_dir" / "temp.txt", "temp\n")
    writeFile(dir / "mixed_dir" / "keep.log", "ignored-in-dir\n")
    createDir(dir / "build")
    writeFile(dir / "build" / "out.o", "obj\n")

    let noFlags = go(dir, "clean")
    check noFlags.exitCode == QuitFailure
    check "--force or --dryRun" in noFlags.output

    let dry = go(dir, "clean", "--dryRun")
    check dry.exitCode == 0
    check "Would remove ./junk.tmp" in dry.output
    check "Would remove ./tracked/extra.tmp" in dry.output
    check "debug.log" notin dry.output
    check "staged.txt" notin dry.output
    check "untracked_dir" notin dry.output
    check fileExists(dir / "junk.tmp")

    let dryForce = go(dir, "clean", "-n", "-f")
    check dryForce.exitCode == 0
    check fileExists(dir / "junk.tmp")

    let forced = go(dir, "clean", "--force")
    check forced.exitCode == 0
    check not fileExists(dir / "junk.tmp")
    check not fileExists(dir / "tracked" / "extra.tmp")
    check fileExists(dir / "tracked" / "keep.txt")
    check fileExists(dir / "staged.txt")
    check fileExists(dir / "debug.log")
    check dirExists(dir / "untracked_dir")

    let withDirs = go(dir, "clean", "-f", "-d")
    check withDirs.exitCode == 0
    check not dirExists(dir / "untracked_dir")
    check not fileExists(dir / "mixed_dir" / "temp.txt")
    check fileExists(dir / "mixed_dir" / "keep.log")
    check dirExists(dir / "build")

    let withIgnored = go(dir, "clean", "--force", "--dirs", "--ignored")
    check withIgnored.exitCode == 0
    check not fileExists(dir / "debug.log")
    check not dirExists(dir / "mixed_dir")
    check not dirExists(dir / "build")
    check fileExists(dir / "tracked" / "keep.txt")
    check fileExists(dir / "staged.txt")

    createDir(dir / "scoped")
    writeFile(dir / "scoped" / "a.tmp", "a\n")
    writeFile(dir / "root.tmp", "r\n")
    check go(dir, "clean", "-f", "-d", "scoped").exitCode == 0
    check not dirExists(dir / "scoped")
    check fileExists(dir / "root.tmp")

  test "rm on staged-only files, nested subdir commands, and checkout_commit by tag":
    clearAuthor()
    let dir = makeSandbox()
    defer: removeDir(dir)
    check go(dir, "init").exitCode == 0
    createDir(dir / "deep" / "sub")
    writeFile(dir / "deep" / "sub" / "f.txt", "one\n")
    check go(dir / "deep" / "sub", "add", "f.txt").exitCode == 0
    let c1 = go(dir / "deep" / "sub", "commit", "-m", "one").output.strip
    check go(dir / "deep" / "sub", "tag", "t1").exitCode == 0

    writeFile(dir / "deep" / "sub" / "f.txt", "two\n")
    check go(dir / "deep" / "sub", "add", "f.txt").exitCode == 0
    check isOid(go(dir / "deep" / "sub", "commit", "-m", "two").output)

    check go(dir, "checkout_commit", "--oid", "t1").exitCode == 0
    check readFile(dir / "deep" / "sub" / "f.txt") == "one\n"
    check go(dir, "checkout_commit", "--oid", c1[0 .. 7]).exitCode == 0
    check readFile(dir / "deep" / "sub" / "f.txt") == "one\n"

    writeFile(dir / "deep" / "sub" / "fresh.txt", "fresh\n")
    check go(dir / "deep" / "sub", "add", "fresh.txt").exitCode == 0
    check go(dir / "deep" / "sub", "rm", "fresh.txt").exitCode == QuitFailure
    check go(dir / "deep" / "sub", "rm", "--cached", "fresh.txt").exitCode == 0
    check fileExists(dir / "deep" / "sub" / "fresh.txt")
    check go(dir / "deep" / "sub", "add", "fresh.txt").exitCode == 0
    check go(dir / "deep" / "sub", "rm", "--force", "fresh.txt").exitCode == 0
    check not fileExists(dir / "deep" / "sub" / "fresh.txt")

    check go(dir / "deep" / "sub", "mv", "f.txt", "g.txt").exitCode == 0
    check fileExists(dir / "deep" / "sub" / "g.txt")
    check not fileExists(dir / "deep" / "sub" / "f.txt")

suite "command list":
  test "help exposes tag, branch lifecycle flags, rm, mv, and clean":
    let help = run(cliBin(), repoRoot(), "--help")
    check help.exitCode == 0
    check hasSubcommand(help.output, "tag")
    check hasSubcommand(help.output, "rm")
    check hasSubcommand(help.output, "mv")
    check hasSubcommand(help.output, "clean")
    let brHelp = run(cliBin(), repoRoot(), "branch", "--help")
    check "--delete" in brHelp.output
    check "--forceDelete" in brHelp.output
    check "--move" in brHelp.output
    check "-D" in brHelp.output
