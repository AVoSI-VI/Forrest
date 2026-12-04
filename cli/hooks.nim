import std/[os, osproc, streams, strtabs, strutils]

import ../lib/repopath

type
    HookResult* = object
        ran*: bool
        code*: int
        output*: string

const
    HookNames* = ["pre-commit", "commit-msg", "pre-push", "post-receive"]

proc read_to_eof(s: Stream): string =
    var buf: array[4096, char]
    while true:
        let n = s.readData(addr buf[0], buf.len)
        if n <= 0:
            break
        let prev = result.len
        result.setLen(prev + n)
        copyMem(addr result[prev], addr buf[0], n)

proc child_env(repo, worktree: string): StringTableRef =
    result = newStringTable()
    for key, val in envPairs():
        result[key] = val
    result["FORREST_DIR"] = repo
    result["FORREST_WORK_TREE"] = worktree

proc hook_executable(path: string): bool =
    if not fileExists(path):
        return false
    when defined(windows):
        true
    else:
        try:
            let perms = getFilePermissions(path)
            fpUserExec in perms or fpGroupExec in perms or fpOthersExec in perms
        except CatchableError:
            false

proc shebang_launch(path: string): seq[string] =
    ## Windows has no kernel shebang. Returns `[program, args..., script]`.
    var line = ""
    try:
        let f = open(path)
        defer: f.close()
        discard f.readLine(line)
    except CatchableError:
        return @[]
    if not line.startsWith("#!"):
        return @[]
    var rest = line[2 .. ^1].strip()
    if rest.startsWith("/usr/bin/env "):
        rest = rest[13 .. ^1].strip()
    elif rest.startsWith("/bin/env "):
        rest = rest[9 .. ^1].strip()
    let parts = rest.splitWhitespace()
    if parts.len == 0:
        return @[]
    result = @[extractFilename(parts[0])]
    if parts.len > 1:
        result.add(parts[1 .. ^1])
    result.add(path)

proc run_hook*(repoDir, hookName: string, args: seq[string] = @[], input: string = ""): HookResult =
    ## Runs `.Forrest/hooks/<name>` when it is an executable file.
    ## The hook path is the process image (or, on Windows, a shebang interpreter
    ## plus that path). Arguments are argv, never a shell command string.
    if hookName notin HookNames:
        return HookResult(ran: true, code: 1, output: "unknown hook: " & hookName)
    let repo = resolve_repo_dir(repoDir)
    let path = repo / "hooks" / hookName
    if not hook_executable(path):
        return
    let bare = is_bare_repo(repo)
    let work = if bare: repo else: worktree_root(repo)
    var program = path
    var argv = args
    when defined(windows):
        let launch = shebang_launch(path)
        if launch.len > 0:
            program = launch[0]
            argv = launch[1 .. ^1]
            argv.add(args)
    try:
        var p = startProcess(program, workingDir = work, args = argv,
            env = child_env(repo, if bare: "" else: work), options = {poStdErrToStdOut})
        if input.len > 0:
            p.inputStream.write(input)
        p.inputStream.close()
        result.output = read_to_eof(p.outputStream)
        result.code = p.waitForExit()
        result.ran = true
        p.close()
    except CatchableError as e:
        result.ran = true
        result.code = 1
        result.output = e.msg

proc zero_oid_if_empty(oid: string): string =
    if oid.len > 0: oid else: repeat('0', 64)

proc run_pre_push_hook*(repoDir, remoteName, remoteUrl, branch,
        localOid, remoteOid: string): HookResult =
    ## Runs `.Forrest/hooks/pre-push <remoteName> <remoteUrl>` with standard ref update line on stdin.
    let line = "refs/heads/" & branch & " " & zero_oid_if_empty(localOid) &
        " refs/heads/" & branch & " " & zero_oid_if_empty(remoteOid) & "\n"
    run_hook(repoDir, "pre-push", @[remoteName, remoteUrl], input = line)

proc run_post_receive_hook*(repoDir, branch, oldOid, newOid: string): HookResult =
    ## Runs `<repoDir>/hooks/post-receive` with `<oldOid> <newOid> refs/heads/<branch>\n` on stdin.
    let line = zero_oid_if_empty(oldOid) & " " & zero_oid_if_empty(newOid) &
        " refs/heads/" & branch & "\n"
    run_hook(repoDir, "post-receive", @[], input = line)

proc normalize_message(raw: string): string =
    result = raw
    if result.endsWith("\n"):
        result.setLen(result.len - 1)
    if result.endsWith("\r"):
        result.setLen(result.len - 1)

proc prepare_commit_message*(repoDir: string, message: var string): string =
    ## Runs `pre-commit`, then `commit-msg` with the message file as argv.
    ## Returns "" when the commit may proceed. `message` may be rewritten.
    let pre = run_hook(repoDir, "pre-commit")
    if pre.ran and pre.code != 0:
        if pre.output.strip().len > 0:
            echo pre.output.strip()
        return "pre-commit hook failed"
    let msgPath = resolve_repo_dir(repoDir) / "COMMIT_EDITMSG"
    try:
        writeFile(msgPath, message & "\n")
    except CatchableError as e:
        echo e.msg
        return "unable to write commit message"
    let edited = run_hook(repoDir, "commit-msg", @[msgPath])
    if edited.ran and edited.code != 0:
        if edited.output.strip().len > 0:
            echo edited.output.strip()
        return "commit-msg hook failed"
    if edited.ran:
        try:
            message = normalize_message(readFile(msgPath))
        except CatchableError as e:
            echo e.msg
            return "unable to read commit message"
        if message.strip().len == 0:
            return "commit message is empty"
    ""
