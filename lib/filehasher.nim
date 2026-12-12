import std/os

import checksums/sha3

import ../TYPEDEFS/indexObj

proc hash_contents_for_OID*(contents: string): string =
    ## Hashes bytes with SHA3-256 + fixed salt without reading or writing a file.
    var shaFileHasher: Sha3StateStatic[Sha3_256] = initSha3_256()
    shaFileHasher.update(contents)
    shaFileHasher.update("i'malittleteapot") #salt for hash
    return $shaFileHasher.digest()

proc read_worktree_entry_bytes*(path: string): tuple[data, mode: string] =
    ## Reads regular file bytes (100644) or raw symlink target text (120000) without dereferencing.
    if symlinkExists(path):
        return (expandSymlink(path), modeSymlink)
    (readFile(path), modeRegular)

proc hash_worktree_entry*(path: string): tuple[oid, mode: string] =
    ## Hashes a regular file or symlink without dereferencing symlink targets.
    let entry = read_worktree_entry_bytes(path)
    (hash_contents_for_OID(entry.data), entry.mode)

proc hash_file_contents_for_OID*(file: string): string =
    ## Hashes a worktree entry (regular file or symlink target) without writing an object.
    hash_worktree_entry(file).oid
