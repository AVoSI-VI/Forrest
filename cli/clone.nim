import std/[os, strutils, tables]

import ../lib/repopath
import ./[remote, base, data]

proc remote_path(name: string): string =
    let remoteRepos = remote.list_remotes()
    if not remoteRepos.hasKey(name):
        echo "remote does not exist: " & name
        return ""
    remoteRepos[name]

proc clone_repo*(remoteRepoTag: string) =
    let repo = find_repo_dir()
    if repo.len == 0:
        echo "not a Forrest repository"
        quit(QuitFailure)
    let remoteToClone = remote_path(remoteRepoTag)
    if remoteToClone.len == 0:
        quit(QuitFailure)
    copyDir(remoteToClone, repo)
    base.read_tree(repo)

proc clone_file_full*(remoteRepoTag: string, fileAndPath: string) =
    ## does a full clone of a remote file system base repo
    ## and writes the specified file
    let repo = find_repo_dir()
    if repo.len == 0:
        echo "not a Forrest repository"
        quit(QuitFailure)
    let remoteToClone = remote_path(remoteRepoTag)
    if remoteToClone.len == 0:
        quit(QuitFailure)
    copyDir(remoteToClone, repo)
    base.write_clone_file(fileAndPath, repo)
    remote.set_remote("parent", remoteToClone)

proc clone_file_sparse*(remoteRepoTag: string, fileAndPath: string) =
    ## only clones the base folders and only the oid files of the specified file and path
    ## does not include commit history only the oids of the specified file
    ## used for quick clones of only needed files without the overhead of pulling the entire repo
    discard remoteRepoTag
    discard fileAndPath
    data.initialize_repo()

proc clone_file_multi*(remoteRepoTag: string, filesAndPaths: string) =
    ## does a full clone of a remote file system base repo
    ## and writes the specified files
    let repo = find_repo_dir()
    if repo.len == 0:
        echo "not a Forrest repository"
        quit(QuitFailure)
    let remoteToClone = remote_path(remoteRepoTag)
    if remoteToClone.len == 0:
        quit(QuitFailure)
    copyDir(remoteToClone, repo)
    for fileAndPath in filesAndPaths.split(","):
        base.write_clone_file(fileAndPath, repo)
    remote.set_remote("parent", remoteToClone)
