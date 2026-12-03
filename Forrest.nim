# using cligen -> https://github.com/c-blake/cligen
# use jsony to serialize objects to then dump to disk -> https://github.com/treeform/jsony

import std/tables

import cli/[data, base, remote, clone, branch, commitbase, stage, merge, configcmd, diffcmd, logcmd, tagcmd, worktree_ops, reflog, undo, stash, inspect, rewrite]

when defined(forrestWeb):
  import server/stub_serve

proc init()=
    ## initiallizes an empty Forrest repository under .Forrest/
    data.initialize_repo()
    echo "Initalized empty Forrest repository"

proc hash_object(filename: string)=
    ## hashes and writes a file into the .Forrest objects directory
    ## 
    ## the generated hash is the file name it is saved under
    echo data.hash_object(filename)

proc cat_file(oid: string)=
    ## gets and prints an object files contents to the console
    echo data.get_object(oid)

proc write_tree()=
    ## iterates through the current directory and generates objects for all files
    ## 
    ## under the current directory, and writes a json serialized object map of where
    ## 
    ## the files are located within the directory - under the .Forrest serialized directory
    echo base.write_tree().changes

proc read_tree()=
    ## gets the object map from the .Forrest serialized and writes all
    ## 
    ## newest oid objects tracked within
    ##
    ## this is a destructive action
    base.read_tree()

proc add(paths: seq[string])=
    ## stages files or directories for the next commit
    ##
    ## a missing tracked file is staged for deletion
    stage.add_paths(paths)

proc unstage(paths: seq[string])=
    ## removes paths from the index
    ##
    ## "." clears the index
    stage.unstage_paths(paths)

proc status()=
    ## shows staged, unstaged, and untracked paths
    stage.show_status()

proc commit(message: string = "", amend: bool = false)=
    ## writes a commit from the staged index with a provided message
    ##
    ## pass --amend to replace the tip commit (reusing its message when -m is omitted)
    let res = commitbase.commit(message, amend)
    echo res
    if res in ["nothing to amend", "commit requires --message",
            "pre-commit hook failed", "commit-msg hook failed",
            "commit message is empty", "unable to write commit message",
            "unable to read commit message"]:
        quit(QuitFailure)

proc reflog_cmd(limit: int = 0)=
    ## prints local HEAD and branch pointer movement history
    ##
    ## --limit N stops after N most recent entries (0 prints all)
    reflog.run_reflog(limit)

proc restore(paths: seq[string], staged: bool = false, worktree: bool = false, source: string = "")=
    ## restores worktree files and/or staged index entries per path
    ##
    ## defaults to restoring the worktree; --staged restores the index; --source picks a ref/OID
    undo.run_restore(paths, staged, worktree, source)

proc reset(args: seq[string], soft: bool = false, mixed: bool = false, hard: bool = false)=
    ## moves HEAD (and current branch) to a ref or OID
    ##
    ## defaults to --mixed; --soft keeps staged changes; --hard resets index and worktree
    undo.run_reset(args, soft, mixed, hard)

proc revert(args: seq[string], noCommit: bool = false)=
    ## creates a new commit reversing the changes of the target commit
    ##
    ## writes conflict markers and stops when the inverse change conflicts with HEAD
    undo.run_revert(args, noCommit)

proc stash_cmd(args: seq[string], message: string = "", includeUntracked: bool = false)=
    ## saves and restores dirty worktree and index state (push, list, apply, pop, drop)
    ##
    ## pass --includeUntracked (-u) with push to include untracked files
    stash.run_stash(args, message, includeUntracked)

proc blame(args: seq[string], `ref`: string = "")=
    ## attributes each line of a tracked file to the commit that introduced it
    inspect.run_blame(args, `ref`)

proc grep(args: seq[string], ignoreCase: bool = false, lineNumbers: bool = false, `ref`: string = "", literal: bool = false)=
    ## searches tracked files at a commit
    inspect.run_grep_cli(args, ignoreCase, lineNumbers, `ref`, literal)

proc cherry_pick(args: seq[string])=
    ## copies one commit onto HEAD as a new commit
    rewrite.run_cherry_pick(args)

proc rebase(args: seq[string], onto: string = "", `continue`: bool = false, abort: bool = false)=
    ## replays commits from the current branch onto another ref
    rewrite.run_rebase(args, onto, `continue`, abort)

proc log(oid: string = "", limit: int = 0, oneline: bool = false, stat: bool = false, path: string = "")=
    ## walks commits from a ref or OID, printing children before their parents
    ##
    ## --oid defaults to HEAD. --oneline prints a short OID and the subject.
    ##
    ## --stat adds a diffstat against the first parent. --path keeps commits that change that path
    logcmd.run_log(oid, limit, oneline, stat, path)

proc show(oid: string = "")=
    ## prints one commit and the unified diff against its first parent
    ##
    ## defaults to HEAD. accepts HEAD, a branch name, or a full OID
    logcmd.run_show(oid)

proc diff(paths: seq[string], staged: bool = false, `from`: string = "", to: string = "")=
    ## prints a unified diff
    ##
    ## with no flags, compares the worktree to the index
    ##
    ## --staged compares the index to HEAD. --from and --to compare two commits
    diffcmd.run_diff(paths, staged, `from`, to)

proc checkout(tag: string, create: bool = false)=
    ## switches to a branch, tag, or commit OID (detached HEAD)
    ##
    ## pass --create to create the branch at the current commit
    branch.checkout_branch(tag, create)

proc list_branches(args: seq[string], delete: bool = false, forceDelete: bool = false, move: bool = false)=
    ## lists, creates, deletes, or renames branches
    ##
    ## --delete (-d) refuses unmerged branches; --forceDelete (-D) deletes anyway; --move (-m) renames
    branch.run_branch(args, delete, forceDelete, move)

proc merge_branch(tag: string)=
    ## merges a branch into the current branch
    ##
    ## a fast-forward moves the branch pointer; other merges are finished by commit
    merge.merge_branch(tag)

proc checkout_commit(oid: string)=
    ## gets the object map for the provided ref or oid and writes all to the current directory
    ##
    ## this is a destructive action
    commitbase.checkout_commit(oid)

proc tag(args: seq[string], message: string = "", delete: bool = false, force: bool = false)=
    ## lists, creates, or deletes lightweight and annotated tags
    ##
    ## pass -m to create an annotated tag, or -d to delete one
    tagcmd.run_tag(args, message, delete, force)

proc rm(paths: seq[string], cached: bool = false, force: bool = false, recursive: bool = false)=
    ## removes tracked files from the index and worktree
    ##
    ## --cached keeps the file on disk; --force overrides local modification checks
    worktree_ops.run_rm(paths, cached, force, recursive)

proc mv(args: seq[string], force: bool = false)=
    ## moves tracked files or directories while preserving OID history in Forrest.json
    ##
    ## pass --force to overwrite an existing destination file
    worktree_ops.run_mv(args, force)

proc clean(paths: seq[string], dryRun: bool = false, force: bool = false, dirs: bool = false, ignored: bool = false)=
    ## removes untracked files from the worktree
    ##
    ## requires --dryRun (-n) or --force (-f); --dirs (-d) includes untracked dirs; --ignored (-x) includes .clearing matches
    worktree_ops.run_clean(paths, dryRun, force, dirs, ignored)

proc roll_back_file(fileandpath: string, oid: string)=
    ## writes provided object file 
    ##
    ## this is a destructive action
    base.roll_back_file(fileandpath, oid)

proc show_oid_history(fileandpath: string)=
    ## list object history for a provided file
    base.show_oid_history(fileandpath)

proc set_remote(remotename: string, remoteorigin: string)=
    ## set a remote location to clone from
    ## 
    ## currently only works for local file system
    remote.set_remote(remotename, remoteorigin)

proc list_remotes()=
    ## lists all set remotes
    echo remote.list_remotes()

proc clone_repo(remoterepotag: string)=
    ## copies .Forrest repo from a set remote to the current directory
    ## 
    ## and reads the tree from the foreign repo
    ##
    ## this is a destructive action
    clone.clone_repo(remoterepotag)

proc clone_file_full(remoterepotag: string, fileandpath: string)=
    ## copies .Forrest repo from a set remote to the current directory
    ## 
    ## and writes the provided file to the current location
    ##
    ## this is a destructive action
    clone.clone_file_full(remoterepotag, fileandpath)

proc clone_file_multi(remoterepotag: string, filesandpaths: string)=
    ## copies .Forrest repo from a set remote to the current directory
    ## 
    ## and writes the provided comma seperated list of files to the current location
    ##
    ## this is a destructive action
    clone.clone_file_multi(remoterepotag, filesandpaths)

proc clone_file_sparse(remoterepotag: string, fileandpath: string)=
    discard

proc config(args: seq[string], get: bool = false, `set`: bool = false, list: bool = false, global: bool = false)=
    ## reads or writes user.name, user.email, storage.compress, and core.defaultBranch
    ##
    ## local values override --global; set FORREST_GLOBAL_CONFIG to relocate the global file
    configcmd.run_config(args, get, `set`, list, global)

when isMainModule:
  import cligen
  # cligen's dispatchMulti macro rejects an inner `when` and an empty
  # varargs splice, so the shared command list is written in both branches.
  when defined(forrestWeb):
    dispatchMulti(
      [init],
      [Forrest.hash_object, help={"filename": "requires a filename to hash"}],
      [Forrest.cat_file, help={"oid": "requires the oid of the file"}],
      [Forrest.write_tree],
      [Forrest.read_tree],
      [Forrest.log, help={
        "oid": "commit, branch, tag, prefix, or HEAD; defaults to HEAD",
        "limit": "stop after this many commits; 0 walks the whole history",
        "oneline": "print a short OID and the subject",
        "stat": "print a diffstat against the first parent",
        "path": "only commits that change this path"}],
      [Forrest.show, help={"oid": "commit, branch, tag, prefix, or HEAD; defaults to HEAD"}],
      [Forrest.diff, help={
        "paths": "optional paths to limit the diff",
        "staged": "compare the index to HEAD",
        "from": "start commit, branch, tag, prefix, or HEAD",
        "to": "end commit, branch, tag, prefix, or HEAD"}],
      [Forrest.checkout, help={"tag": "branch, tag, or commit OID to checkout", "create": "create and switch to a new branch at HEAD"}],
      [Forrest.list_branches, cmdName="branch",
        short={"delete": 'd', "forceDelete": 'D', "move": 'm'},
        help={
          "args": "branch name(s) for create, delete, or rename",
          "delete": "delete a branch that is merged into HEAD",
          "forceDelete": "delete a branch even when unmerged",
          "move": "rename a branch ([old] new)"}],
      [Forrest.tag,
        short={"message": 'm', "delete": 'd', "force": 'f'},
        help={
          "args": "tag name and optional target ref/OID",
          "message": "create an annotated tag with this message",
          "delete": "delete one or more tags",
          "force": "replace an existing tag"}],
      [Forrest.merge_branch, cmdName="merge", help={"tag": "branch to merge into the current branch"}],
      [Forrest.checkout_commit, help={"oid": "commit ref or OID to write into the worktree"}],
      [Forrest.roll_back_file, help={"fileandpath": "requires full path of file including filename", "oid": "requires the oid of the file"}],
      [Forrest.show_oid_history, help={"fileandpath": "requires full path of file including filename"}],
      [Forrest.set_remote, help={"remotename": "requires a short hand name for the set remote", "remoteorigin": "this is a repo you are setting as the origin, it will either be a file path or a url"}],
      [Forrest.list_remotes],
      [Forrest.clone_repo, help={"remoterepotag": "requires a short hand name for the set remote"}],
      [Forrest.clone_file_full, help={"remoterepotag": "requires a short hand name for the set remote", "fileandpath": "requires full path of file including filename"}],
      [Forrest.clone_file_multi, help={"remoterepotag": "requires a short hand name for the set remote", "filesandpaths": "requires a comma separated list of full path of file including filename"}],
      [Forrest.add, help={"paths": "one or more paths to stage; a missing tracked file is staged for deletion"}],
      [Forrest.unstage, help={"paths": "paths to remove from the index; \".\" clears the index"}],
      [Forrest.rm,
        short={"cached": 'c', "force": 'f', "recursive": 'r'},
        help={
          "paths": "tracked files or directories to remove",
          "cached": "remove from tracking only and keep on disk",
          "force": "remove even when modified or staged",
          "recursive": "allow directory removal"}],
      [Forrest.mv,
        short={"force": 'f'},
        help={
          "args": "source path(s) followed by destination path",
          "force": "overwrite an existing destination file"}],
      [Forrest.clean,
        short={"dryRun": 'n', "force": 'f', "dirs": 'd', "ignored": 'x'},
        help={
          "paths": "optional paths to limit cleaning",
          "dryRun": "show what would be removed without deleting",
          "force": "actually delete untracked files",
          "dirs": "also remove untracked directories",
          "ignored": "also remove paths ignored by .clearing"}],
      [Forrest.status],
      [Forrest.commit, help={
        "message": "commit message (optional when --amend reuses the previous message)",
        "amend": "replace the tip commit while keeping its parents"}],
      [Forrest.reflog_cmd, cmdName="reflog", help={"limit": "stop after this many entries; 0 prints all"}],
      [Forrest.restore,
        short={"staged": 'S', "worktree": 'W', "source": 's'},
        help={
          "paths": "files or directories to restore",
          "staged": "restore the index instead of the worktree",
          "worktree": "restore the worktree (default when --staged is omitted)",
          "source": "ref or OID to restore from"}],
      [Forrest.reset, help={
        "args": "optional target ref or OID (defaults to HEAD)",
        "soft": "move HEAD only and preserve staged changes",
        "mixed": "move HEAD and clear the index (default)",
        "hard": "move HEAD, clear the index, and reset tracked files"}],
      [Forrest.revert,
        short={"noCommit": 'n'},
        help={
          "args": "commit ref or OID to revert",
          "noCommit": "stage the inverse changes without creating a commit"}],
      [Forrest.stash_cmd, cmdName="stash",
        short={"message": 'm', "includeUntracked": 'u'},
        help={
          "args": "push (default), list, apply [n], pop [n], or drop [n]",
          "message": "custom stash message for push",
          "includeUntracked": "also stash untracked non-ignored files"}],
      [Forrest.blame, help={
        "args": "tracked path to annotate",
        "ref": "commit, branch, tag, prefix, or HEAD; defaults to HEAD"}],
      [Forrest.grep,
        short={"ignoreCase": 'i', "lineNumbers": 'n', "literal": '\0', "ref": '\0'},
        help={
          "args": "pattern, then optional paths",
          "ignoreCase": "match without case",
          "lineNumbers": "print the line number",
          "ref": "commit, branch, tag, prefix, or HEAD; defaults to HEAD",
          "literal": "treat the pattern as literal text"}],
      [Forrest.cherry_pick, help={"args": "commit ref or OID to copy onto HEAD"}],
      [Forrest.rebase, help={
        "args": "upstream ref and optional branch",
        "onto": "replay onto this ref instead of upstream",
        "continue": "resume after resolving conflicts",
        "abort": "restore HEAD from before the rebase"}],
      [config, help={
        "args": "key, or a key and value with --set",
        "get": "print the effective value of one key",
        "set": "write one key",
        "list": "print every key",
        "global": "use the global config file instead of the repository file"}],
      [serve])
  else:
    dispatchMulti(
      [init],
      [Forrest.hash_object, help={"filename": "requires a filename to hash"}],
      [Forrest.cat_file, help={"oid": "requires the oid of the file"}],
      [Forrest.write_tree],
      [Forrest.read_tree],
      [Forrest.log, help={
        "oid": "commit, branch, tag, prefix, or HEAD; defaults to HEAD",
        "limit": "stop after this many commits; 0 walks the whole history",
        "oneline": "print a short OID and the subject",
        "stat": "print a diffstat against the first parent",
        "path": "only commits that change this path"}],
      [Forrest.show, help={"oid": "commit, branch, tag, prefix, or HEAD; defaults to HEAD"}],
      [Forrest.diff, help={
        "paths": "optional paths to limit the diff",
        "staged": "compare the index to HEAD",
        "from": "start commit, branch, tag, prefix, or HEAD",
        "to": "end commit, branch, tag, prefix, or HEAD"}],
      [Forrest.checkout, help={"tag": "branch, tag, or commit OID to checkout", "create": "create and switch to a new branch at HEAD"}],
      [Forrest.list_branches, cmdName="branch",
        short={"delete": 'd', "forceDelete": 'D', "move": 'm'},
        help={
          "args": "branch name(s) for create, delete, or rename",
          "delete": "delete a branch that is merged into HEAD",
          "forceDelete": "delete a branch even when unmerged",
          "move": "rename a branch ([old] new)"}],
      [Forrest.tag,
        short={"message": 'm', "delete": 'd', "force": 'f'},
        help={
          "args": "tag name and optional target ref/OID",
          "message": "create an annotated tag with this message",
          "delete": "delete one or more tags",
          "force": "replace an existing tag"}],
      [Forrest.merge_branch, cmdName="merge", help={"tag": "branch to merge into the current branch"}],
      [Forrest.checkout_commit, help={"oid": "commit ref or OID to write into the worktree"}],
      [Forrest.roll_back_file, help={"fileandpath": "requires full path of file including filename", "oid": "requires the oid of the file"}],
      [Forrest.show_oid_history, help={"fileandpath": "requires full path of file including filename"}],
      [Forrest.set_remote, help={"remotename": "requires a short hand name for the set remote", "remoteorigin": "this is a repo you are setting as the origin, it will either be a file path or a url"}],
      [Forrest.list_remotes],
      [Forrest.clone_repo, help={"remoterepotag": "requires a short hand name for the set remote"}],
      [Forrest.clone_file_full, help={"remoterepotag": "requires a short hand name for the set remote", "fileandpath": "requires full path of file including filename"}],
      [Forrest.clone_file_multi, help={"remoterepotag": "requires a short hand name for the set remote", "filesandpaths": "requires a comma separated list of full path of file including filename"}],
      [Forrest.add, help={"paths": "one or more paths to stage; a missing tracked file is staged for deletion"}],
      [Forrest.unstage, help={"paths": "paths to remove from the index; \".\" clears the index"}],
      [Forrest.rm,
        short={"cached": 'c', "force": 'f', "recursive": 'r'},
        help={
          "paths": "tracked files or directories to remove",
          "cached": "remove from tracking only and keep on disk",
          "force": "remove even when modified or staged",
          "recursive": "allow directory removal"}],
      [Forrest.mv,
        short={"force": 'f'},
        help={
          "args": "source path(s) followed by destination path",
          "force": "overwrite an existing destination file"}],
      [Forrest.clean,
        short={"dryRun": 'n', "force": 'f', "dirs": 'd', "ignored": 'x'},
        help={
          "paths": "optional paths to limit cleaning",
          "dryRun": "show what would be removed without deleting",
          "force": "actually delete untracked files",
          "dirs": "also remove untracked directories",
          "ignored": "also remove paths ignored by .clearing"}],
      [Forrest.status],
      [Forrest.commit, help={
        "message": "commit message (optional when --amend reuses the previous message)",
        "amend": "replace the tip commit while keeping its parents"}],
      [Forrest.reflog_cmd, cmdName="reflog", help={"limit": "stop after this many entries; 0 prints all"}],
      [Forrest.restore,
        short={"staged": 'S', "worktree": 'W', "source": 's'},
        help={
          "paths": "files or directories to restore",
          "staged": "restore the index instead of the worktree",
          "worktree": "restore the worktree (default when --staged is omitted)",
          "source": "ref or OID to restore from"}],
      [Forrest.reset, help={
        "args": "optional target ref or OID (defaults to HEAD)",
        "soft": "move HEAD only and preserve staged changes",
        "mixed": "move HEAD and clear the index (default)",
        "hard": "move HEAD, clear the index, and reset tracked files"}],
      [Forrest.revert,
        short={"noCommit": 'n'},
        help={
          "args": "commit ref or OID to revert",
          "noCommit": "stage the inverse changes without creating a commit"}],
      [Forrest.stash_cmd, cmdName="stash",
        short={"message": 'm', "includeUntracked": 'u'},
        help={
          "args": "push (default), list, apply [n], pop [n], or drop [n]",
          "message": "custom stash message for push",
          "includeUntracked": "also stash untracked non-ignored files"}],
      [Forrest.blame, help={
        "args": "tracked path to annotate",
        "ref": "commit, branch, tag, prefix, or HEAD; defaults to HEAD"}],
      [Forrest.grep,
        short={"ignoreCase": 'i', "lineNumbers": 'n', "literal": '\0', "ref": '\0'},
        help={
          "args": "pattern, then optional paths",
          "ignoreCase": "match without case",
          "lineNumbers": "print the line number",
          "ref": "commit, branch, tag, prefix, or HEAD; defaults to HEAD",
          "literal": "treat the pattern as literal text"}],
      [Forrest.cherry_pick, help={"args": "commit ref or OID to copy onto HEAD"}],
      [Forrest.rebase, help={
        "args": "upstream ref and optional branch",
        "onto": "replay onto this ref instead of upstream",
        "continue": "resume after resolving conflicts",
        "abort": "restore HEAD from before the rebase"}],
      [config, help={
        "args": "key, or a key and value with --set",
        "get": "print the effective value of one key",
        "set": "write one key",
        "list": "print every key",
        "global": "use the global config file instead of the repository file"}])