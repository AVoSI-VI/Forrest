import std/[json, options, strutils]

import mummy

import config, errors, middleware, routes_admin_mod, switches, views_switches

proc handleGetSwitchesCss*(state: AppState, req: Request) {.gcsafe.} =
  let payload = state.switches.cssPayload()
  let inm = req.headers["If-None-Match"].strip()
  var headers: HttpHeaders
  headers["Content-Type"] = "text/css; charset=utf-8"
  headers["ETag"] = payload.etag
  headers["Cache-Control"] = "public, max-age=0, must-revalidate"
  securityHeaders(headers)
  if inm.len > 0 and (inm == payload.etag or inm == "W/" & payload.etag):
    req.respond(304, headers, "")
    return
  req.respond(200, headers, payload.css)

proc handleApiPublicSwitches*(state: AppState, req: Request) {.gcsafe.} =
  respondJson(req, 200, state.switches.publicSwitchesJson())

proc handleApiAdminGetSwitches*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  respondJson(req, 200, state.switches.adminSwitchesJson())

proc handleApiAdminPatchSwitches*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  requireCsrf(req, ctx)

  var parsed: JsonNode
  try:
    parsed = parseJson(req.body)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  if parsed.kind != JObject or not parsed.hasKey("updates") or parsed["updates"].kind != JObject:
    raise errBadRequest("input.invalid", "body must contain an 'updates' JSON object")

  let updatesObj = parsed["updates"]
  let actorId = ctx.user.get().id
  let nowStr = state.config.nowIso()
  let res = state.switches.applyUpdates(updatesObj, some(actorId), nowStr)

  if res.changedKeys.len > 0:
    appendAdminAudit(state, req, actorId, "admin.switches.update", "switches", "site", %* {
      "revision": res.revision.BiggestInt,
      "keys": res.changedKeys,
      "updates": updatesObj
    })

  let outJson = %* {
    "revision": res.revision.BiggestInt,
    "updated": res.updatedJson,
    "switches": res.allJson
  }
  respondJson(req, 200, $outJson)

proc handleApiAdminResetSwitches*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  requireCsrf(req, ctx)

  var keys: seq[string] = @[]
  if req.body.strip().len > 0:
    var parsed: JsonNode
    try:
      parsed = parseJson(req.body)
    except CatchableError:
      raise errBadRequest("input.invalid", "malformed JSON body")
    if parsed.kind != JObject:
      raise errBadRequest("input.invalid", "body must be a JSON object")
    if parsed.hasKey("keys"):
      let kNode = parsed["keys"]
      if kNode.kind != JArray:
        raise errBadRequest("input.invalid", "keys must be an array of switch keys")
      for elem in kNode:
        if elem.kind != JString:
          raise errBadRequest("switch.invalid_value", "every key must be a string")
        keys.add(elem.getStr())

  let res = state.switches.resetKeys(keys)
  let actorId = ctx.user.get().id
  appendAdminAudit(state, req, actorId, "admin.switches.reset", "switches", "site", %* {
    "revision": res.revision.BiggestInt,
    "scope": (if keys.len == 0: "all" else: "keys"),
    "keys": keys
  })

  let outJson = %* {
    "revision": res.revision.BiggestInt,
    "switches": res.allJson
  }
  respondJson(req, 200, $outJson)

proc handleApiAdminExportSwitches*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  respondJson(req, 200, state.switches.exportProfileJson(), @[
    ("Content-Disposition", "attachment; filename=\"forrest-switches.json\"")
  ])

proc handleApiAdminImportSwitches*(state: AppState, req: Request) {.gcsafe.} =
  checkRateLimit(state, req)
  checkBodyLimit(state, req)
  let ctx = resolveAuth(state, req)
  requireAdmin(ctx)
  requireCsrf(req, ctx)

  var parsed: JsonNode
  try:
    parsed = parseJson(req.body)
  except CatchableError:
    raise errBadRequest("input.invalid", "malformed JSON body")

  if parsed.kind != JObject:
    raise errBadRequest("input.invalid", "profile must be a JSON object")

  var updatesObj: JsonNode = nil
  if parsed.hasKey("switches") and parsed["switches"].kind == JObject:
    updatesObj = parsed["switches"]
  elif parsed.hasKey("updates") and parsed["updates"].kind == JObject:
    updatesObj = parsed["updates"]
  else:
    raise errBadRequest("input.invalid", "profile must contain a 'switches' object")

  let actorId = ctx.user.get().id
  let nowStr = state.config.nowIso()
  let res = state.switches.applyUpdates(updatesObj, some(actorId), nowStr)

  appendAdminAudit(state, req, actorId, "admin.switches.import", "switches", "site", %* {
    "revision": res.revision.BiggestInt,
    "count": res.changedKeys.len,
    "keys": res.changedKeys
  })

  let outJson = %* {
    "revision": res.revision.BiggestInt,
    "updated": res.updatedJson,
    "switches": res.allJson
  }
  respondJson(req, 200, $outJson)

proc handleGetAdminSwitchesPage*(state: AppState, req: Request) {.gcsafe.} =
  let ctx = resolveAuth(state, req)
  if not ctx.authenticated:
    respondRedirect(req, "/login")
    return
  requireAdmin(ctx)
  let payload = state.switches.adminSwitchesNode()
  respondHtml(req, 200, renderAdminSwitchesPage(ctx, payload))
