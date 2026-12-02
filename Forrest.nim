# using cligen -> https://github.com/c-blake/cligen
# use jsony to serialize objects to then dump to disk -> https://github.com/treeform/jsony

import std/tables

import cli/[data, base, remote, clone, branch, commitbase, stage, merge, configcmd, diffcmd, logcmd, tagcmd, worktree_ops]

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

proc commit(message: string)=
    ## writes a commit from the staged index with a provided message
    echo commitbase.commit(message)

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
      [Forrest.commit, help={"message": "requires a commit message"}],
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
      [Forrest.commit, help={"message": "requires a commit message"}],
      [config, help={
        "args": "key, or a key and value with --set",
        "get": "print the effective value of one key",
        "set": "write one key",
        "list": "print every key",
        "global": "use the global config file instead of the repository file"}])