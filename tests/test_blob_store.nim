import std/[os, strutils, unittest]

import helpers
import ../cli/data
import ../lib/[blobstore, filehasher, lmdbstore, lmdbtxn, oidstore]

const TinyMap = 8192'u64

proc repoPath(): string =
  makeSandbox() / ".Forrest"

proc blobCount(repo: string): int =
  let counted = count_records(repo, dbObjects)
  check counted.err.len == 0
  counted.n

suite "v2 blob store":
  test "empty, duplicate, and symlink payloads round-trip":
    let repo = repoPath()
    defer: removeDir(repo.parentDir)
    initialize_repo(repo)
    check not dirExists(repo / "objects")
    let emptyOid = hash_contents_for_OID("")
    check put_blob(repo, emptyOid, "", false).len == 0
    check get_blob(repo, emptyOid) == ""
    check get_stored_blob(repo, emptyOid) == ""
    let link = "../elsewhere"
    let linkOid = hash_contents_for_OID(link)
    check put_blob(repo, linkOid, link, true).len == 0
    check get_blob(repo, linkOid) == link
    check get_stored_blob(repo, linkOid).startsWith("FRZ1")
    check put_blob(repo, linkOid, link, true).len == 0
    check blobCount(repo) == 2
    expect IOError:
      discard get_blob(repo, hash_contents_for_OID("missing"))
    check not has_blob(repo, hash_contents_for_OID("missing"))

  test "a large value survives map growth as one row":
    let repo = repoPath()
    defer: removeDir(repo.parentDir)
    check prepare_v2_repo(repo, TinyMap).len == 0
    let body = repeat('Z', 200_000)
    let oid = hash_contents_for_OID(body)
    check put_blob(repo, oid, body, false).len == 0
    check get_blob(repo, oid) == body
    check put_blob(repo, oid, body, false).len == 0
    check blobCount(repo) == 1
    check lmdb_stats(repo).resizeRetries >= 1

  test "forgetting a key self-heals on the next put without a second row":
    let repo = repoPath()
    defer: removeDir(repo.parentDir)
    initialize_repo(repo)
    let body = "self-heal-payload\n"
    let oid = hash_contents_for_OID(body)
    check put_blob(repo, oid, body, true).len == 0
    check forget_blob(repo, oid).len == 0
    check not has_blob(repo, oid)
    check put_blob(repo, oid, body, true).len == 0
    check get_blob(repo, oid) == body
    check blobCount(repo) == 1

  test "a local snapshot copies inline blobs":
    let repo = repoPath()
    let dst = repoPath()
    defer: removeDir(repo.parentDir)
    defer: removeDir(dst.parentDir)
    initialize_repo(repo)
    let body = "snapshot-body\n"
    let oid = hash_contents_for_OID(body)
    check put_blob(repo, oid, body, true).len == 0
    createDir(dst)
    check snapshot_repo(repo, dst).len == 0
    check get_blob(dst, oid) == body
