import std/os

when defined(windows):
    import std/[strutils, widestrs]

import checksums/sha3

import ../TYPEDEFS/indexObj

when defined(windows):
    const
        FILE_SHARE_ALL = 0x00000001'i32 or 0x00000002'i32 or 0x00000004'i32
        OPEN_EXISTING = 3'i32
        FILE_ATTRIBUTE_DIRECTORY = 0x00000010'i32
        FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000'i32
        FILE_FLAG_BACKUP_SEMANTICS = 0x02000000'i32
        FSCTL_GET_REPARSE_POINT = 0x000900A8'i32
        IO_REPARSE_TAG_SYMLINK = 0xA000000C'u32
        IO_REPARSE_TAG_MOUNT_POINT = 0xA0000003'u32
        SYMBOLIC_LINK_FLAG_DIRECTORY = 0x1'i32
        SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE = 0x2'i32
        ERROR_INVALID_PARAMETER = 87'i32
        INVALID_HANDLE = -1
        MAX_REPARSE_BYTES = 16384

    proc createFileW(lpFileName: WideCString, dwDesiredAccess, dwShareMode: int32,
            lpSecurityAttributes: pointer, dwCreationDisposition, dwFlagsAndAttributes: int32,
            hTemplateFile: int): int {.stdcall, dynlib: "kernel32",
            importc: "CreateFileW", sideEffect.}

    proc closeHandle(hObject: int): int32 {.stdcall, dynlib: "kernel32",
            importc: "CloseHandle", sideEffect.}

    proc deviceIoControl(hDevice: int, dwIoControlCode: int32,
            lpInBuffer: pointer, nInBufferSize: int32,
            lpOutBuffer: pointer, nOutBufferSize: int32,
            lpBytesReturned: ptr int32, lpOverlapped: pointer): int32 {.
            stdcall, dynlib: "kernel32", importc: "DeviceIoControl", sideEffect.}

    proc createSymbolicLinkW(lpSymlinkFileName, lpTargetFileName: WideCString,
            dwFlags: int32): uint8 {.stdcall, dynlib: "kernel32",
            importc: "CreateSymbolicLinkW", sideEffect.}

    proc getFileAttributesW(lpFileName: WideCString): int32 {.stdcall,
            dynlib: "kernel32", importc: "GetFileAttributesW", sideEffect.}

    proc getLastError(): int32 {.stdcall, dynlib: "kernel32",
            importc: "GetLastError", sideEffect.}

    proc setLastError(dwErrCode: int32) {.stdcall, dynlib: "kernel32",
            importc: "SetLastError", sideEffect.}

    proc le_u16(buf: openArray[uint8], off: int): uint16 =
        uint16(buf[off]) or (uint16(buf[off + 1]) shl 8)

    proc le_u32(buf: openArray[uint8], off: int): uint32 =
        uint32(buf[off]) or
            (uint32(buf[off + 1]) shl 8) or
            (uint32(buf[off + 2]) shl 16) or
            (uint32(buf[off + 3]) shl 24)

    proc normalize_win_reparse_target(raw: string): string =
        var s = raw
        if s.startsWith("\\??\\UNC\\") or s.startsWith("\\\\?\\UNC\\"):
            s = "//" & s[8 .. ^1]
        elif s.startsWith("\\??\\") or s.startsWith("\\\\?\\"):
            s = s[4 .. ^1]
        elif s.toLowerAscii().startsWith("\\dosdevices\\"):
            s = s[12 .. ^1]
        s.replace('\\', '/')

proc read_symlink_target*(path: string): string =
    ## Reads a symlink's target string without dereferencing it.
    ## Nim's `std/os.expandSymlink` is a no-op on Windows (returns `symlinkPath`),
    ## so Windows queries `FSCTL_GET_REPARSE_POINT` directly and normalizes `\` to `/`.
    when defined(windows):
        let h = createFileW(newWideCString(path), 0'i32, FILE_SHARE_ALL, nil,
            OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS or FILE_FLAG_OPEN_REPARSE_POINT, 0)
        if h == INVALID_HANDLE:
            raise newException(IOError, "cannot open symlink " & path & " (winerr " & $getLastError() & ")")
        defer:
            discard closeHandle(h)
        var buf: array[MAX_REPARSE_BYTES, uint8]
        var bytesReturned = 0'i32
        if deviceIoControl(h, FSCTL_GET_REPARSE_POINT, nil, 0'i32,
                addr buf[0], int32(MAX_REPARSE_BYTES), addr bytesReturned, nil) == 0'i32:
            raise newException(IOError, "cannot read reparse point " & path & " (winerr " & $getLastError() & ")")
        if bytesReturned < 16'i32:
            raise newException(IOError, "truncated reparse point: " & path)
        let tag = le_u32(buf, 0)
        var pathBufOff = 0
        if tag == IO_REPARSE_TAG_SYMLINK:
            if bytesReturned < 20'i32:
                raise newException(IOError, "truncated symlink reparse buffer: " & path)
            pathBufOff = 20
        elif tag == IO_REPARSE_TAG_MOUNT_POINT:
            pathBufOff = 16
        else:
            raise newException(IOError, "unsupported reparse point tag on " & path)
        let subOff = int(le_u16(buf, 8))
        let subLen = int(le_u16(buf, 10))
        let prtOff = int(le_u16(buf, 12))
        let prtLen = int(le_u16(buf, 14))
        let (nameOff, nameLen) = if prtLen > 0: (prtOff, prtLen) else: (subOff, subLen)
        if nameLen < 0 or (nameLen mod 2) != 0 or pathBufOff + nameOff + nameLen > int(bytesReturned):
            raise newException(IOError, "corrupt reparse target bounds: " & path)
        let wlen = nameLen div 2
        if wlen == 0:
            return ""
        var wbuf = newWideCString(wlen)
        for i in 0 ..< wlen:
            wbuf[i] = cast[Utf16Char](le_u16(buf, pathBufOff + nameOff + i * 2))
        wbuf[wlen] = Utf16Char(0)
        normalize_win_reparse_target(wbuf $ wlen)
    else:
        expandSymlink(path)

proc create_symlink_entry*(target, dest: string) =
    ## Creates a symbolic link at `dest` pointing to `target`.
    ## On Windows, converts `/` to `\` for NTFS reparse resolution and checks
    ## target directory existence relative to `parentDir(dest)`.
    when defined(windows):
        let winTarget = target.replace('/', '\\')
        let isAbs = (winTarget.len >= 1 and winTarget[0] == '\\') or
            (winTarget.len >= 2 and winTarget[0].isAlphaAscii and winTarget[1] == ':')
        let probePath =
            if isAbs: winTarget
            else:
                let parent = parentDir(dest)
                if parent.len > 0: parent / winTarget else: winTarget
        let attr = getFileAttributesW(newWideCString(probePath))
        var flags = 0'i32
        if attr != -1'i32 and (attr and FILE_ATTRIBUTE_DIRECTORY) != 0'i32:
            flags = flags or SYMBOLIC_LINK_FLAG_DIRECTORY
        let wDst = newWideCString(dest)
        proc tryCreate(srcText: string, f: int32): bool =
            let wSrc = newWideCString(srcText)
            setLastError(0'i32)
            if createSymbolicLinkW(wDst, wSrc, f or SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE) != 0'u8:
                return true
            if getLastError() == ERROR_INVALID_PARAMETER:
                setLastError(0'i32)
                if createSymbolicLinkW(wDst, wSrc, f) != 0'u8:
                    return true
            false
        if tryCreate(winTarget, flags):
            return
        if winTarget != target and tryCreate(target, flags):
            return
        raise newException(OSError, "cannot create symlink " & dest & " -> " & target &
            " (winerr " & $getLastError() & ")")
    else:
        createSymlink(target, dest)

proc hash_contents_for_OID*(contents: string): string =
    ## Hashes bytes with SHA3-256 + fixed salt without reading or writing a file.
    var shaFileHasher: Sha3StateStatic[Sha3_256] = initSha3_256()
    shaFileHasher.update(contents)
    shaFileHasher.update("i'malittleteapot") #salt for hash
    return $shaFileHasher.digest()

proc read_worktree_entry_bytes*(path: string): tuple[data, mode: string] =
    ## Reads regular file bytes (100644) or raw symlink target text (120000) without dereferencing.
    if symlinkExists(path):
        return (read_symlink_target(path), modeSymlink)
    (readFile(path), modeRegular)

proc hash_worktree_entry*(path: string): tuple[oid, mode: string] =
    ## Hashes a regular file or symlink without dereferencing symlink targets.
    let entry = read_worktree_entry_bytes(path)
    (hash_contents_for_OID(entry.data), entry.mode)

proc hash_file_contents_for_OID*(file: string): string =
    ## Hashes a worktree entry (regular file or symlink target) without writing an object.
    hash_worktree_entry(file).oid
