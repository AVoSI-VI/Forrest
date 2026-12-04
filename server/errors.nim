import jsony, mummy

type
  AppError* = object of CatchableError
    status*: int
    code*: string

  ErrorDetail* = object
    code*: string
    message*: string

  ErrorEnvelope* = object
    error*: ErrorDetail

proc newAppError*(status: int, code, message: string): ref AppError {.gcsafe.} =
  result = newException(AppError, message)
  result.status = status
  result.code = code

proc errBadRequest*(code, message: string): ref AppError {.gcsafe.} =
  newAppError(400, code, message)

proc errUnauthorized*(code, message: string): ref AppError {.gcsafe.} =
  newAppError(401, code, message)

proc errForbidden*(code, message: string): ref AppError {.gcsafe.} =
  newAppError(403, code, message)

proc errNotFound*(code, message: string): ref AppError {.gcsafe.} =
  newAppError(404, code, message)

proc errConflict*(code, message: string): ref AppError {.gcsafe.} =
  newAppError(409, code, message)

proc errTooLarge*(message: string = "request body exceeds maximum allowed size"): ref AppError {.gcsafe.} =
  newAppError(413, "payload.too_large", message)

proc errLocked*(code, message: string): ref AppError {.gcsafe.} =
  newAppError(423, code, message)

proc errRateLimited*(message: string = "rate limit exceeded"): ref AppError {.gcsafe.} =
  newAppError(429, "rate.limited", message)

proc errUnavailable*(message: string = "store unavailable"): ref AppError {.gcsafe.} =
  newAppError(503, "store.unavailable", message)

proc securityHeaders*(h: var HttpHeaders) {.gcsafe.} =
  h["X-Content-Type-Options"] = "nosniff"
  h["X-Frame-Options"] = "DENY"
  h["Referrer-Policy"] = "same-origin"

proc respondJson*(req: Request, status: int, body: string,
    extraHeaders: seq[(string, string)] = @[]) {.gcsafe.} =
  var headers: HttpHeaders
  headers["Content-Type"] = "application/json; charset=utf-8"
  securityHeaders(headers)
  for (k, v) in extraHeaders:
    headers.add((k, v))
  req.respond(status, headers, body)

proc respondError*(req: Request, status: int, code, message: string) {.gcsafe.} =
  let payload = ErrorEnvelope(error: ErrorDetail(code: code, message: message)).toJson()
  respondJson(req, status, payload)

proc respondHtml*(req: Request, status: int, html: string,
    extraHeaders: seq[(string, string)] = @[]) {.gcsafe.} =
  var headers: HttpHeaders
  headers["Content-Type"] = "text/html; charset=utf-8"
  securityHeaders(headers)
  for (k, v) in extraHeaders:
    headers.add((k, v))
  req.respond(status, headers, html)

proc respondNoContent*(req: Request,
    extraHeaders: seq[(string, string)] = @[]) {.gcsafe.} =
  var headers: HttpHeaders
  securityHeaders(headers)
  for (k, v) in extraHeaders:
    headers.add((k, v))
  req.respond(204, headers, "")

proc respondRedirect*(req: Request, location: string,
    extraHeaders: seq[(string, string)] = @[]) {.gcsafe.} =
  var headers: HttpHeaders
  headers["Location"] = location
  securityHeaders(headers)
  for (k, v) in extraHeaders:
    headers.add((k, v))
  req.respond(303, headers, "")
