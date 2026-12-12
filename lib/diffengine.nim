import std/strutils

import ../TYPEDEFS/indexObj

type
    DiffOp = enum
        opEqual
        opInsert
        opDelete

    SrcLine = object
        text: string
        ended: bool

    DiffLine = object
        op: DiffOp
        text: string
        ended: bool

    DiffHunk = object
        oldStart, oldCount, newStart, newCount: int
        lines: seq[DiffLine]

    StatRow* = object
        path*: string
        additions*: int
        deletions*: int
        binary*: bool

proc `==`(a, b: SrcLine): bool =
    a.text == b.text and a.ended == b.ended

proc is_binary*(data: string): bool =
    ## True when a NUL appears in the first 8000 bytes.
    let n = min(data.len, 8000)
    for i in 0 ..< n:
        if data[i] == '\0':
            return true
    false

proc split_src(text: string): seq[SrcLine] =
    if text.len == 0:
        return
    var start = 0
    for i in 0 ..< text.len:
        if text[i] == '\n':
            result.add(SrcLine(text: text[start ..< i], ended: true))
            start = i + 1
    if start < text.len:
        result.add(SrcLine(text: text[start .. ^1], ended: false))

proc copy_ints(src: seq[int]): seq[int] =
    result.setLen(src.len)
    for i, value in src:
        result[i] = value

proc line_of(op: DiffOp, src: SrcLine): DiffLine =
    DiffLine(op: op, text: src.text, ended: src.ended)

proc naive_lines(a, b: seq[SrcLine]): seq[DiffLine] =
    for src in a:
        result.add(line_of(opDelete, src))
    for src in b:
        result.add(line_of(opInsert, src))

proc backtrack(trace: seq[seq[int]], a, b: seq[SrcLine], offset: int): seq[DiffLine] =
    var backward: seq[DiffLine] = @[]
    var x = a.len
    var y = b.len
    for d in countdown(trace.len - 1, 0):
        let frontier = trace[d]
        let k = x - y
        let down = k == -d or (k != d and frontier[offset + k - 1] < frontier[offset + k + 1])
        let prevK = if down: k + 1 else: k - 1
        let prevX = frontier[offset + prevK]
        let prevY = prevX - prevK
        while x > prevX and y > prevY:
            backward.add(line_of(opEqual, a[x - 1]))
            dec x
            dec y
        if d > 0:
            if x == prevX:
                backward.add(line_of(opInsert, b[y - 1]))
                dec y
            else:
                backward.add(line_of(opDelete, a[x - 1]))
                dec x
    for i in countdown(backward.len - 1, 0):
        result.add(backward[i])

proc myers_lines(a, b: seq[SrcLine]): seq[DiffLine] =
    ## Myers edit script. `trace[d]` is the frontier before step `d`.
    let n = a.len
    let m = b.len
    if n == 0 and m == 0:
        return
    let maxD = n + m
    let offset = maxD
    var frontier = newSeq[int](2 * maxD + 1)
    var trace: seq[seq[int]] = @[]
    var found = false
    for d in 0 .. maxD:
        trace.add(copy_ints(frontier))
        for k in countup(-d, d, 2):
            let down = k == -d or (k != d and frontier[offset + k - 1] < frontier[offset + k + 1])
            var x = if down: frontier[offset + k + 1] else: frontier[offset + k - 1] + 1
            var y = x - k
            while x < n and y < m and a[x] == b[y]:
                inc x
                inc y
            frontier[offset + k] = x
            if x >= n and y >= m:
                found = true
                break
        if found:
            break
    if not found:
        return naive_lines(a, b)
    backtrack(trace, a, b, offset)

proc hunk_ranges(edits: seq[DiffLine], context: int): seq[tuple[start, finish: int]] =
    var i = 0
    while i < edits.len:
        if edits[i].op == opEqual:
            inc i
            continue
        var start = i
        var lead = 0
        while start > 0 and lead < context and edits[start - 1].op == opEqual:
            dec start
            inc lead
        var finish = i + 1
        while finish < edits.len:
            if edits[finish].op != opEqual:
                inc finish
                continue
            var j = finish
            while j < edits.len and edits[j].op == opEqual:
                inc j
            if j < edits.len and (j - finish) <= context * 2:
                finish = j + 1
                continue
            var taken = 0
            while finish < edits.len and taken < context and edits[finish].op == opEqual:
                inc finish
                inc taken
            break
        result.add((start, finish))
        if finish <= i:
            inc i
        else:
            i = finish

proc make_hunk(edits: seq[DiffLine], start, finish: int): DiffHunk =
    var oldLine = 1
    var newLine = 1
    for i in 0 ..< start:
        if edits[i].op != opInsert:
            inc oldLine
        if edits[i].op != opDelete:
            inc newLine
    result.oldStart = oldLine
    result.newStart = newLine
    for i in start ..< finish:
        result.lines.add(edits[i])
        if edits[i].op != opInsert:
            inc result.oldCount
        if edits[i].op != opDelete:
            inc result.newCount
    if result.oldCount == 0:
        result.oldStart = 0
    if result.newCount == 0:
        result.newStart = 0

proc marker(op: DiffOp): char =
    case op
    of opEqual: ' '
    of opInsert: '+'
    of opDelete: '-'

proc format_hunk(h: DiffHunk): string =
    result = "@@ -" & $h.oldStart
    if h.oldCount != 1:
        result.add("," & $h.oldCount)
    result.add(" +" & $h.newStart)
    if h.newCount != 1:
        result.add("," & $h.newCount)
    result.add(" @@\n")
    for line in h.lines:
        result.add(marker(line.op))
        result.add(line.text)
        result.add('\n')
        if not line.ended:
            result.add("\\ No newline at end of file\n")

proc count_changes(edits: seq[DiffLine]): tuple[additions, deletions: int] =
    for line in edits:
        if line.op == opInsert:
            inc result.additions
        elif line.op == opDelete:
            inc result.deletions

proc compare_file*(path, oldText, newText: string, oldPresent, newPresent: bool,
        oldMode: string = "", newMode: string = ""): tuple[body: string, row: StatRow, changed: bool] =
    let normOld = if oldPresent: normalize_mode(oldMode) else: ""
    let normNew = if newPresent: normalize_mode(newMode) else: ""
    let modeChanged = oldPresent and newPresent and normOld != normNew
    if oldPresent == newPresent and oldText == newText and not modeChanged:
        return
    result.changed = true
    result.row.path = path
    result.body = "diff --forrest a/" & path & " b/" & path & "\n"
    if not oldPresent:
        if normNew == modeSymlink:
            result.body.add("new file mode " & modeSymlink & "\n")
        else:
            result.body.add("new file\n")
    elif not newPresent:
        if normOld == modeSymlink:
            result.body.add("deleted file mode " & modeSymlink & "\n")
        else:
            result.body.add("deleted file\n")
    elif modeChanged:
        result.body.add("old mode " & normOld & "\n")
        result.body.add("new mode " & normNew & "\n")
    if oldPresent and newPresent and oldText == newText:
        return
    let oldBin = oldPresent and is_binary(oldText)
    let newBin = newPresent and is_binary(newText)
    if oldBin or newBin:
        result.row.binary = true
        result.body.add("Binary files a/" & path & " and b/" & path & " differ\n")
        return
    let edits = myers_lines(split_src(if oldPresent: oldText else: ""), split_src(if newPresent: newText else: ""))
    let counted = count_changes(edits)
    result.row.additions = counted.additions
    result.row.deletions = counted.deletions
    let left = if oldPresent: "a/" & path else: "/dev/null"
    let right = if newPresent: "b/" & path else: "/dev/null"
    result.body.add("--- " & left & "\n")
    result.body.add("+++ " & right & "\n")
    for span in hunk_ranges(edits, 3):
        result.body.add(format_hunk(make_hunk(edits, span.start, span.finish)))

proc file_phrase(n: int): string =
    if n == 1: "1 file changed" else: $n & " files changed"

proc insert_phrase(n: int): string =
    if n == 1: "1 insertion(+)" else: $n & " insertions(+)"

proc delete_phrase(n: int): string =
    if n == 1: "1 deletion(-)" else: $n & " deletions(-)"

type
    LineChangeKind* = enum
        lineSame
        lineAdded
        lineRemoved

    LineChange* = object
        kind*: LineChangeKind
        text*: string

proc diff_lines*(oldText, newText: string): seq[LineChange] =
    ## Line edit script shared by unified diff and blame. `text` omits the line ending.
    let edits = myers_lines(split_src(oldText), split_src(newText))
    for edit in edits:
        var kind: LineChangeKind
        case edit.op
        of opEqual: kind = lineSame
        of opInsert: kind = lineAdded
        of opDelete: kind = lineRemoved
        result.add(LineChange(kind: kind, text: edit.text))

proc render_stat*(rows: seq[StatRow]): string =
    if rows.len == 0:
        return ""
    var width = 0
    var adds = 0
    var dels = 0
    for row in rows:
        if row.path.len > width:
            width = row.path.len
        adds += row.additions
        dels += row.deletions
    for row in rows:
        result.add(" ")
        result.add(alignLeft(row.path, width))
        result.add(" | ")
        if row.binary:
            result.add("Bin")
        elif row.additions == 0 and row.deletions == 0:
            result.add("0")
        else:
            result.add($(row.additions + row.deletions))
            result.add(" ")
            result.add('+'.repeat(min(row.additions, 40)))
            result.add('-'.repeat(min(row.deletions, 40)))
        result.add("\n")
    result.add(" ")
    result.add(file_phrase(rows.len))
    if adds > 0:
        result.add(", ")
        result.add(insert_phrase(adds))
    if dels > 0:
        result.add(", ")
        result.add(delete_phrase(dels))
    result.add("\n")
