import zippy

import binio

const
    frzMagic* = "FRZ1"

proc encode_object*(raw: string, compressOn: bool): string {.gcsafe.} =
    ## `FRZ1` plus zlib when compression is on. Otherwise the raw bytes.
    if not compressOn:
        return raw
    frzMagic & zippy.compress(raw, dataFormat = dfZlib)

proc decode_object*(stored: string): string {.gcsafe.} =
    ## Reverses `encode_object` using zero-copy pointer decompression.
    ## Legacy plaintext, including a false `FRZ1` prefix, is returned as-is.
    if stored.len >= frzMagic.len and has_magic4(stored, frzMagic):
        let payloadLen = stored.len - frzMagic.len
        try:
            if payloadLen == 0:
                return zippy.uncompress("", dataFormat = dfZlib)
            return zippy.uncompress(unsafeAddr stored[frzMagic.len], payloadLen, dataFormat = dfZlib)
        except CatchableError:
            return stored
    stored

proc is_valid_frz_wire*(stored: string): bool {.inline, gcsafe.} =
    ## True when `stored` carries an `FRZ1` magic prefix plus a valid 2-byte zlib header.
    if stored.len < 10 or not has_magic4(stored, frzMagic):
        return false
    let cmf = uint8(stored[4])
    let flg = uint8(stored[5])
    (cmf and 0x0f'u8) == 8'u8 and (cmf shr 4) <= 7'u8 and
        (((uint16(cmf) shl 8) + uint16(flg)) mod 31'u16) == 0'u16

proc stored_to_wire*(stored: string): string {.inline, gcsafe.} =
    ## `FRZ1` bytes pass through. Anything else is decoded and recompressed for the wire.
    if is_valid_frz_wire(stored):
        return stored
    encode_object(decode_object(stored), true)
