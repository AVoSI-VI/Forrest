import std/[json, locks, options, tables]

import errors, switches_schema
import store/store_iface

export switches_schema

type
  SwitchesEngine* {.acyclic.} = ref object
    lock: Lock
    store: Store
    revision: uint64
    overrides: Table[string, SwitchRecord]
    valuesJson: Table[string, string]
    cachedSnap: SwitchesSnapshot
    cachedCss: string
    cachedEtag: string

proc rebuildLocked(eng: SwitchesEngine) {.gcsafe.} =
  var snap = defaultSwitchesSnapshot()
  snap.revision = eng.revision
  var modMap = initTable[string, bool]()
  var vals = initTable[string, string]()
  for def in allSwitchDefs():
    var node = defaultJsonNode(def)
    let defStr = $node
    if def.key in eng.overrides:
      try:
        let parsed = parseJson(eng.overrides[def.key].valueJson)
        let v = validateSwitchValue(def, parsed)
        if v.ok:
          node = v.normalized
          if $node != defStr:
            modMap[def.key] = true
      except CatchableError:
        discard
    vals[def.key] = $node
    applyParsedSwitch(snap, def.key, node)
  eng.valuesJson = vals
  eng.cachedSnap = snap
  eng.cachedCss = renderSwitchesCss(snap, modMap)
  eng.cachedEtag = "\"sw-" & $eng.revision & "\""

proc newSwitchesEngine*(store: Store): SwitchesEngine =
  result = SwitchesEngine(
    store: store,
    revision: 1,
    overrides: initTable[string, SwitchRecord](),
    valuesJson: initTable[string, string]()
  )
  initLock(result.lock)
  let saved = store.getAllSwitches()
  withLock result.lock:
    for rec in saved:
      let found = findSwitchDef(rec.key)
      if found.found:
        result.overrides[rec.key] = rec
    result.rebuildLocked()

proc snapshot*(eng: SwitchesEngine): SwitchesSnapshot {.gcsafe.} =
  if eng.isNil:
    return defaultSwitchesSnapshot()
  withLock eng.lock:
    result = eng.cachedSnap

proc cssPayload*(eng: SwitchesEngine): tuple[css, etag: string, revision: uint64] {.gcsafe.} =
  withLock eng.lock:
    result = (eng.cachedCss, eng.cachedEtag, eng.revision)

proc buildDefWithValueLocked(eng: SwitchesEngine, def: SwitchDef): JsonNode {.gcsafe.} =
  let dflt = defaultJsonNode(def)
  let defStr = $dflt
  let curStr = if def.key in eng.valuesJson: eng.valuesJson[def.key] else: defStr
  let cur = parseJson(curStr)
  let isMod = curStr != defStr
  let updAt = if def.key in eng.overrides: eng.overrides[def.key].updatedAt else: ""
  var opts = newJArray()
  for o in def.options:
    opts.add(newJString(o))
  %* {
    "key": def.key,
    "category": def.category,
    "label": def.label,
    "description": def.description,
    "kind": $def.kind,
    "value": cur,
    "default_value": dflt,
    "is_modified": isMod,
    "css_var": def.cssVar,
    "options": opts,
    "min_val": def.minVal,
    "max_val": def.maxVal,
    "max_len": def.maxLen,
    "updated_at": updAt
  }

proc publicSwitchesJson*(eng: SwitchesEngine): string {.gcsafe.} =
  withLock eng.lock:
    var swObj = newJObject()
    for def in allSwitchDefs():
      let curStr = if def.key in eng.valuesJson: eng.valuesJson[def.key] else: $defaultJsonNode(def)
      swObj[def.key] = parseJson(curStr)
    let root = %* {
      "revision": eng.revision.BiggestInt,
      "switches": swObj
    }
    result = $root

proc adminSwitchesNode*(eng: SwitchesEngine): JsonNode {.gcsafe.} =
  withLock eng.lock:
    var cats = newJArray()
    for c in SwitchCategories:
      cats.add(newJString(c))
    var arr = newJArray()
    for def in allSwitchDefs():
      arr.add(eng.buildDefWithValueLocked(def))
    result = %* {
      "revision": eng.revision.BiggestInt,
      "categories": cats,
      "switches": arr
    }

proc adminSwitchesJson*(eng: SwitchesEngine): string {.gcsafe.} =
  $eng.adminSwitchesNode()

proc exportProfileJson*(eng: SwitchesEngine): string {.gcsafe.} =
  withLock eng.lock:
    var swObj = newJObject()
    for def in allSwitchDefs():
      let curStr = if def.key in eng.valuesJson: eng.valuesJson[def.key] else: $defaultJsonNode(def)
      swObj[def.key] = parseJson(curStr)
    let root = %* {
      "format": "forrest-switches-v1",
      "revision": eng.revision.BiggestInt,
      "switches": swObj
    }
    result = root.pretty()

proc applyUpdates*(eng: SwitchesEngine, updatesObj: JsonNode,
    actorId: Option[int64], nowIso: string): tuple[
      revision: uint64, updatedJson, allJson: JsonNode, changedKeys: seq[string]
    ] {.gcsafe.} =
  if updatesObj.isNil or updatesObj.kind != JObject:
    raise errBadRequest("switch.invalid_value", "updates must be a JSON object")

  var toUpsert: seq[SwitchRecord] = @[]
  var toDelete: seq[string] = @[]
  var touchedDefs: seq[SwitchDef] = @[]

  for k, v in updatesObj.pairs:
    if not isValidSwitchKey(k):
      raise errBadRequest("switch.invalid_value", "invalid switch key format: " & k)
    let found = findSwitchDef(k)
    if not found.found:
      raise errBadRequest("switch.invalid_value", "unknown switch key: " & k)
    let def = found.def
    let checkRes = validateSwitchValue(def, v)
    if not checkRes.ok:
      raise errBadRequest("switch.invalid_value", checkRes.errMsg)
    touchedDefs.add(def)
    let normStr = $checkRes.normalized
    let defStr = $defaultJsonNode(def)
    if normStr == defStr:
      toDelete.add(k)
    else:
      toUpsert.add(SwitchRecord(
        key: k,
        valueJson: normStr,
        updatedBy: actorId,
        updatedAt: nowIso
      ))

  if toUpsert.len > 0:
    eng.store.upsertSwitches(toUpsert)
  if toDelete.len > 0:
    eng.store.deleteSwitches(toDelete)

  withLock eng.lock:
    for rec in toUpsert:
      eng.overrides[rec.key] = rec
    for k in toDelete:
      eng.overrides.del(k)
    if touchedDefs.len > 0:
      inc eng.revision
    eng.rebuildLocked()

    var updArr = newJArray()
    var changed: seq[string] = @[]
    for def in touchedDefs:
      updArr.add(eng.buildDefWithValueLocked(def))
      changed.add(def.key)
    var allArr = newJArray()
    for def in allSwitchDefs():
      allArr.add(eng.buildDefWithValueLocked(def))
    result = (eng.revision, updArr, allArr, changed)

proc resetKeys*(eng: SwitchesEngine,
    keys: seq[string]): tuple[revision: uint64, allJson: JsonNode, resetKeys: seq[string]] {.gcsafe.} =
  for k in keys:
    if not isValidSwitchKey(k):
      raise errBadRequest("switch.invalid_value", "invalid switch key format: " & k)
    if not findSwitchDef(k).found:
      raise errBadRequest("switch.invalid_value", "unknown switch key: " & k)

  eng.store.deleteSwitches(keys)

  withLock eng.lock:
    if keys.len == 0:
      eng.overrides.clear()
    else:
      for k in keys:
        eng.overrides.del(k)
    inc eng.revision
    eng.rebuildLocked()
    var allArr = newJArray()
    for def in allSwitchDefs():
      allArr.add(eng.buildDefWithValueLocked(def))
    result = (eng.revision, allArr, keys)
