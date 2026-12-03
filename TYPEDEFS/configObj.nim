import std/strutils

const
    configUserName* = "user.name"
    configUserEmail* = "user.email"
    configCompress* = "storage.compress"
    configDefaultBranch* = "core.defaultBranch"
    configAuthToken* = "auth.token"
    configKeys* = [configUserName, configUserEmail, configCompress, configDefaultBranch, configAuthToken]

proc is_config_key*(key: string): bool =
    key in configKeys

proc default_config_value*(key: string): string =
    case key
    of configCompress:
        "true"
    of configDefaultBranch:
        "main"
    else:
        ""

proc config_value_error*(key, value: string): string =
    ## Empty when `value` is allowed for `key`.
    if not is_config_key(key):
        return "unknown config key: " & key
    if value.len > 500:
        return "invalid config value: " & key
    for ch in value:
        if ord(ch) < 32:
            return "invalid config value: " & key
    if key == configCompress and value notin ["true", "false"]:
        return "invalid config value: " & key
    if key == configDefaultBranch:
        if value.len == 0 or value == "." or value == ".." or
                value.startsWith(".") or value.startsWith("-"):
            return "invalid config value: " & key
        for ch in value:
            if ch notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '.', '_', '-'}:
                return "invalid config value: " & key
    ""

proc compression_from_value*(value: string): bool =
    value == "true"
