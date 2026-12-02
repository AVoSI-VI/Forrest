import std/strutils

import zippy

const
    frzMagic* = "FRZ1"

proc encode_object*(raw: string, compressOn: bool): string =
    ## `FRZ1` plus zlib when compression is on. Otherwise the raw bytes.
    if not compressOn:
        return raw
    frzMagic & zippy.compress(raw, dataFormat = dfZlib)

proc decode_object*(stored: string): string =
    ## Reverses `encode_object`. Legacy plaintext, including a false `FRZ1` prefix, is returned as-is.
    if stored.len >= frzMagic.len and stored.startsWith(frzMagic):
        try:
            return zippy.uncompress(stored[frzMagic.len .. ^1], dataFormat = dfZlib)
        except CatchableError:
            return stored
    stored
