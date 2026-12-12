import std/locks

const
  RepoLockStripes* = 64

type
  RepoLockPool* {.acyclic.} = ref object
    locks*: array[RepoLockStripes, Lock]

  BranchInfo* = object
    name*: string
    oid*: string

  TagInfo* = object
    name*: string
    oid*: string
    annotated*: bool
    message*: string
    tagger*: string
    timestamp*: string

  RepoRefs* = object
    head_branch*: string
    head_oid*: string
    branches*: seq[BranchInfo]
    tags*: seq[TagInfo]

  TreeEntryDto* = object
    name*: string
    path*: string
    kind*: string
    oid*: string
    size*: int
    oid_count*: int
    symlink_target*: string

  CommitSummaryDto* = object
    oid*: string
    short_oid*: string
    subject*: string
    message*: string
    author_name*: string
    author_email*: string
    timestamp*: string
    parents*: seq[string]
    changed_files*: int

  TreeView* = object
    ref_name*: string
    commit_oid*: string
    path*: string
    empty*: bool
    entries*: seq[TreeEntryDto]
    latest_commit*: CommitSummaryDto
    has_latest_commit*: bool
    readme_name*: string
    readme_content*: string
    readme_is_markdown*: bool

  OidRevisionDto* = object
    revision*: int
    oid*: string
    size*: int
    is_binary*: bool
    commit_oid*: string
    commit_subject*: string
    author_name*: string
    timestamp*: string

  BlobView* = object
    ref_name*: string
    commit_oid*: string
    oid*: string
    path*: string
    kind*: string
    mode*: string
    symlink_target*: string
    size*: int
    is_binary*: bool
    truncated*: bool
    content*: string
    history*: seq[OidRevisionDto]

  RawBlobResult* = object
    oid*: string
    path*: string
    filename*: string
    is_binary*: bool
    bytes*: string

  CommitListView* = object
    ref_name*: string
    commit_oid*: string
    path*: string
    empty*: bool
    items*: seq[CommitSummaryDto]
    has_more*: bool

  CommitFileDiffDto* = object
    path*: string
    status*: string
    old_oid*: string
    new_oid*: string
    old_mode*: string
    new_mode*: string
    additions*: int
    deletions*: int
    binary*: bool
    patch*: string

  CommitDetailView* = object
    oid*: string
    short_oid*: string
    subject*: string
    message*: string
    author_name*: string
    author_email*: string
    timestamp*: string
    parents*: seq[string]
    files_changed*: int
    additions*: int
    deletions*: int
    files*: seq[CommitFileDiffDto]

  BlameLineDto* = object
    commit_oid*: string
    short_oid*: string
    author_name*: string
    author_email*: string
    timestamp*: string
    line_no*: int
    text*: string

  BlameView* = object
    ref_name*: string
    commit_oid*: string
    path*: string
    is_binary*: bool
    lines*: seq[BlameLineDto]

  GrepMatchDto* = object
    path*: string
    line_no*: int
    text*: string

  GrepView* = object
    ref_name*: string
    commit_oid*: string
    query*: string
    matches*: seq[GrepMatchDto]
    binary_paths*: seq[string]
    truncated*: bool

  PrPreview* = object
    source_branch*: string
    target_branch*: string
    source_oid*: string
    target_oid*: string
    base_oid*: string
    mergeable*: bool
    merge_strategy*: string
    conflicts*: seq[string]
    commits*: seq[CommitSummaryDto]
    files_changed*: int
    additions*: int
    deletions*: int
    files*: seq[CommitFileDiffDto]

  PrMergeResult* = object
    merged*: bool
    strategy*: string
    merge_commit_oid*: string
