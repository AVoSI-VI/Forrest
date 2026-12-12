import std/[algorithm, os, sets, strutils, tables]

import jsony

import ../cli/[commitbase, data, diffcmd, hooks, logcmd, merge, treediff]
import ../lib/serializeinteractions
import ../TYPEDEFS/commitObj
import errors, vcs_types

const
  MaxPrPreviewCommits = 200

proc prShortOid(oid: string): string {.gcsafe.} =
  if oid.len >= 8: oid[0 .. 7] else: oid

proc prDisplayPath(key: string): string {.gcsafe.} =
  if key.len == 0 or key == "." or key == "./":
    return ""
  if key.startsWith("./"):
    return key[2 .. ^1]
  key

proc prCommitSummary(oid: string, c: COMMIT): CommitSummaryDto {.gcsafe.} =
  CommitSummaryDto(
    oid: oid,
    short_oid: prShortOid(oid),
    subject: commit_subject(c.commitMessage),
    message: c.commitMessage,
    author_name: c.authorName,
    author_email: c.authorEmail,
    timestamp: c.timestamp,
    parents: c.parents,
    changed_files: commit_changed_count(c)
  )

proc collectBranchCommits(repoDir, sourceOid, targetOid: string): seq[CommitSummaryDto] {.gcsafe.} =
  var targetAnc = initHashSet[string]()
  if targetOid.len > 0:
    for a in commitbase.ancestors(repoDir, targetOid):
      targetAnc.incl(a)
  let walked = logcmd.walk_commits(sourceOid, repoDir, "", 0)
  if walked.error.len > 0:
    return @[]
  for item in walked.items:
    if item.oid in targetAnc:
      continue
    result.add(prCommitSummary(item.oid, item.commit))
    if result.len >= MaxPrPreviewCommits:
      break

proc populateDiffPreview(preview: var PrPreview, repoDir: string,
    oldCommit, newCommit: COMMIT) {.gcsafe.} =
  let diffed = diffcmd.diff_commit_pair_files(repoDir, oldCommit, newCommit)
  var totalAdd = 0
  var totalDel = 0
  for f in diffed:
    totalAdd += f.additions
    totalDel += f.deletions
    preview.files.add(CommitFileDiffDto(
      path: prDisplayPath(f.path),
      status: f.status,
      old_oid: f.oldOid,
      new_oid: f.newOid,
      old_mode: f.oldMode,
      new_mode: f.newMode,
      additions: f.additions,
      deletions: f.deletions,
      binary: f.binary,
      patch: f.patch
    ))
  preview.files_changed = preview.files.len
  preview.additions = totalAdd
  preview.deletions = totalDel

proc loadCommitSafe(repoDir, oid: string): COMMIT {.gcsafe.} =
  if oid.len == 0:
    return COMMIT()
  let loaded = commitbase.load_commit(oid, repoDir)
  if loaded.error.len == 0:
    return loaded.commit
  COMMIT()

proc preview_pr_merge*(repoDir, sourceBranch,
    targetBranch: string): PrPreview {.gcsafe.} =
  ## Computes mergeability, commit list, conflicts, and three-dot diff preview for a PR.
  result.source_branch = sourceBranch
  result.target_branch = targetBranch
  if not dirExists(repoDir):
    result.merge_strategy = "missing-ref"
    return

  let branches = return_branches_as_table(repoDir)
  if not branches.hasKey(sourceBranch) or not branches.hasKey(targetBranch):
    result.merge_strategy = "missing-ref"
    return

  let sourceOid = branches[sourceBranch]
  let targetOid = branches[targetBranch]
  result.source_oid = sourceOid
  result.target_oid = targetOid
  if sourceOid.len == 0:
    result.merge_strategy = "missing-ref"
    return

  if targetOid.len > 0 and (sourceOid == targetOid or
      commitbase.is_ancestor(repoDir, sourceOid, targetOid)):
    result.base_oid = sourceOid
    result.mergeable = false
    result.merge_strategy = "up-to-date"
    return

  result.commits = collectBranchCommits(repoDir, sourceOid, targetOid)

  if targetOid.len == 0 or commitbase.is_ancestor(repoDir, targetOid, sourceOid):
    result.base_oid = targetOid
    result.mergeable = true
    result.merge_strategy = "fast-forward"
    populateDiffPreview(result, repoDir, loadCommitSafe(repoDir, targetOid), loadCommitSafe(repoDir, sourceOid))
    return

  let baseOid = merge.merge_base(repoDir, targetOid, sourceOid)
  if baseOid.len == 0:
    result.mergeable = false
    result.merge_strategy = "unrelated"
    populateDiffPreview(result, repoDir, loadCommitSafe(repoDir, targetOid), loadCommitSafe(repoDir, sourceOid))
    return

  result.base_oid = baseOid
  let computed = merge.compute_three_way_merge(repoDir, baseOid, targetOid, sourceOid)
  if computed.error.len > 0:
    result.mergeable = false
    result.merge_strategy = "conflict"
  elif computed.updates.conflicts.len > 0:
    result.mergeable = false
    result.merge_strategy = "conflict"
    for c in computed.updates.conflicts:
      result.conflicts.add(prDisplayPath(c.path))
    result.conflicts.sort()
  else:
    result.mergeable = true
    result.merge_strategy = "merge-commit"

  populateDiffPreview(result, repoDir, loadCommitSafe(repoDir, baseOid), loadCommitSafe(repoDir, sourceOid))

proc preview_merged_pr*(repoDir, sourceBranch, targetBranch,
    mergeCommitOid: string): PrPreview {.gcsafe.} =
  ## Builds a read-only summary/diff preview for an already-merged PR from its merge commit.
  result.source_branch = sourceBranch
  result.target_branch = targetBranch
  result.mergeable = false
  result.merge_strategy = "merged"
  if mergeCommitOid.len == 0 or not dirExists(repoDir):
    return
  let loaded = commitbase.load_commit(mergeCommitOid, repoDir)
  if loaded.error.len > 0:
    return
  result.source_oid = mergeCommitOid
  if loaded.commit.parents.len >= 2:
    result.target_oid = loaded.commit.parents[0]
    result.source_oid = loaded.commit.parents[1]
    result.commits = collectBranchCommits(repoDir, loaded.commit.parents[1], loaded.commit.parents[0])
    populateDiffPreview(result, repoDir, loadCommitSafe(repoDir, loaded.commit.parents[0]), loaded.commit)
  else:
    result.commits = @[prCommitSummary(mergeCommitOid, loaded.commit)]
    let parentOid = if loaded.commit.parents.len > 0: loaded.commit.parents[0] else: ""
    result.target_oid = parentOid
    populateDiffPreview(result, repoDir, loadCommitSafe(repoDir, parentOid), loaded.commit)

proc execute_pr_merge*(repoDir: string, prNumber: int64,
    sourceBranch, targetBranch, message, authorName, authorEmail,
    timestamp: string): PrMergeResult {.gcsafe.} =
  ## Performs a fast-forward or 2-parent 3-way merge directly on a bare `.Forrest` repo.
  ## Caller MUST hold the per-repository write lock (`withRepoWriteLock`).
  if not dirExists(repoDir):
    raise errNotFound("repo.not_found", "repository storage not found")

  var branches = return_branches_as_table(repoDir)
  if not branches.hasKey(sourceBranch):
    raise errNotFound("ref.not_found", "source branch not found: " & sourceBranch)
  if not branches.hasKey(targetBranch):
    raise errNotFound("ref.not_found", "target branch not found: " & targetBranch)

  let sourceOid = branches[sourceBranch]
  let targetOid = branches[targetBranch]
  if sourceOid.len == 0:
    raise errConflict("pull.conflict", "source branch has no commits")

  if targetOid.len > 0 and (sourceOid == targetOid or
      commitbase.is_ancestor(repoDir, sourceOid, targetOid)):
    raise errConflict("pull.conflict", "source branch is already merged into " & targetBranch)

  if targetOid.len == 0 or commitbase.is_ancestor(repoDir, targetOid, sourceOid):
    let srcLoaded = commitbase.load_commit(sourceOid, repoDir)
    if srcLoaded.error.len > 0:
      raise errUnavailable("failed to load source commit: " & srcLoaded.error)
    var toReplay: seq[string] = @[]
    for item in collectBranchCommits(repoDir, sourceOid, targetOid):
      toReplay.add(item.oid)
    if toReplay.len == 0:
      toReplay.add(sourceOid)
    replay_commit_histories(repoDir, toReplay)
    branches[targetBranch] = sourceOid
    serialize_and_write_branch(branches, repoDir)
    discard hooks.run_post_receive_hook(repoDir, targetBranch, targetOid, sourceOid)
    return PrMergeResult(
      merged: true,
      strategy: "fast-forward",
      merge_commit_oid: sourceOid
    )

  let baseOid = merge.merge_base(repoDir, targetOid, sourceOid)
  if baseOid.len == 0:
    raise errConflict("pull.conflict", "branches share no common ancestor")

  let computed = merge.compute_three_way_merge(repoDir, baseOid, targetOid, sourceOid)
  if computed.error.len > 0:
    raise errConflict("pull.conflict", computed.error)

  if computed.updates.conflicts.len > 0:
    var paths: seq[string] = @[]
    for c in computed.updates.conflicts:
      paths.add(prDisplayPath(c.path))
    paths.sort()
    raise errConflict("pull.conflict", "merge conflicts in: " & paths.join(", "))

  let changedCount = computed.updates.adds.len + computed.updates.deletes.len
  var changes = initTable[string, seq[string]]()
  if changedCount <= MaxInlineCommitChanges:
    for path, oid in computed.updates.adds.pairs:
      changes[path] = @[oid]
    for path in computed.updates.deletes:
      changes[path] = @[]

  let finalMsg =
    if message.strip().len > 0: message.strip()
    else: "Merge pull request #" & $prNumber & " from " & sourceBranch & " into " & targetBranch

  let commitRec = COMMIT(
    commitMessage: finalMsg,
    authorName: authorName,
    authorEmail: authorEmail,
    timestamp: timestamp,
    treeOid: computed.mergedTreeOid,
    changedCount: changedCount,
    commitContent: initTable[string, seq[string]](),
    changes: changes,
    modes: initTable[string, string](),
    parents: @[targetOid, sourceOid]
  )
  let mergeOid = data.write_commit_objects(commitRec.toJson(), repoDir)
  if not data.has_commit(mergeOid, repoDir):
    raise errUnavailable("failed to write merge commit")

  replay_commit_histories(repoDir, @[mergeOid])
  branches[targetBranch] = mergeOid
  serialize_and_write_branch(branches, repoDir)
  discard hooks.run_post_receive_hook(repoDir, targetBranch, targetOid, mergeOid)

  PrMergeResult(
    merged: true,
    strategy: "merge-commit",
    merge_commit_oid: mergeOid
  )
