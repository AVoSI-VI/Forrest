import std/tables

import tagObj

type
  SyncObjectItem* = object
    oid*: string
    data*: string   ## base64(encode_object(rawBytes, true)) -> FRZ1 + zlib

  SyncRefsResp* = object
    head*: string
    head_oid*: string
    branches*: Table[string, string]
    tags*: Table[string, TagObj]
    sparse_oids*: Table[string, seq[string]]
    sparse_modes*: Table[string, string]

  SyncMissingReq* = object
    want_commits*: seq[string]
    want_trees*: seq[string]
    want_blobs*: seq[string]

  SyncMissingResp* = object
    commits*: seq[SyncObjectItem]
    trees*: seq[SyncObjectItem]
    blobs*: seq[SyncObjectItem]

  SyncPushReq* = object
    branch*: string
    old_oid*: string
    new_oid*: string
    force*: bool
    stage_only*: bool
    commits*: seq[SyncObjectItem]
    trees*: seq[SyncObjectItem]
    blobs*: seq[SyncObjectItem]
    tags*: Table[string, TagObj]

  SyncPushResp* = object
    updated_ref*: string
    new_oid*: string
