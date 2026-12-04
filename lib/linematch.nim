import std/strutils

type
    NKind = enum
        nkLit
        nkAny
        nkClass
        nkBol
        nkEol
        nkAlt
        nkRep

    Node = ref object
        k: NKind
        c: char
        neg: bool
        cls: set[char]
        sub, other, nxt: Node
        rmin, rmax: int

    Eng = object
        fold: bool
        steps: int
        tooFar: bool

    Pattern* = ref object
        root: Node
        fold: bool

    Parse = object
        pat: string
        i: int
        fold: bool
        error: string

const
    MaxSteps = 100_000

proc bump(eng: var Eng): bool =
    inc eng.steps
    if eng.steps > MaxSteps:
        eng.tooFar = true
        return false
    true

proc fold_char(c: char, fold: bool): char =
    if fold: toLowerAscii(c) else: c

proc add_cls(cls: var set[char], c: char, fold: bool) =
    cls.incl(fold_char(c, fold))

proc unescape(c: char): char =
    case c
    of 'n': '\n'
    of 't': '\t'
    of 'r': '\r'
    else: c

proc link_nodes(nodes: seq[Node]): Node =
    if nodes.len == 0:
        return nil
    result = nodes[0]
    var prev = nodes[0]
    for i in 1 ..< nodes.len:
        prev.nxt = nodes[i]
        prev = nodes[i]

proc detach_chain(head: Node): seq[Node] =
    result = @[]
    var cur = head
    while cur != nil:
        result.add(cur)
        let nxt = cur.nxt
        cur.nxt = nil
        cur = nxt

proc chain_ends(n: Node, s: string, i: int, eng: var Eng): seq[int] {.gcsafe.}

proc node_ends(n: Node, s: string, i: int, eng: var Eng): seq[int] {.gcsafe.} =
    result = @[]
    if eng.tooFar or not bump(eng):
        return
    case n.k
    of nkLit:
        if i < s.len:
            let actual = if eng.fold: fold_char(s[i], true) else: s[i]
            if actual == n.c:
                result.add(i + 1)
    of nkAny:
        if i < s.len:
            result.add(i + 1)
    of nkClass:
        if i < s.len:
            let actual = if eng.fold: fold_char(s[i], true) else: s[i]
            let inside = actual in n.cls
            if (if n.neg: not inside else: inside):
                result.add(i + 1)
    of nkBol:
        if i == 0:
            result.add(i)
    of nkEol:
        if i == s.len:
            result.add(i)
    of nkAlt:
        for mid in chain_ends(n.sub, s, i, eng):
            if mid notin result:
                result.add(mid)
        for mid in chain_ends(n.other, s, i, eng):
            if mid notin result:
                result.add(mid)
    of nkRep:
        var counts: seq[seq[int]] = @[]
        counts.add(@[i])
        var frontier = @[i]
        let cap = if n.rmax < 0: s.len + 1 else: n.rmax
        var reps = 0
        while reps < cap:
            if eng.tooFar:
                return @[]
            var nxt: seq[int] = @[]
            for p in frontier:
                for e in chain_ends(n.sub, s, p, eng):
                    if e <= p or e in nxt:
                        continue
                    nxt.add(e)
            if nxt.len == 0:
                break
            inc reps
            frontier = nxt
            counts.add(frontier)
        if reps < n.rmin:
            return @[]
        for count in countdown(reps, n.rmin):
            for p in counts[count]:
                if p notin result:
                    result.add(p)

proc chain_ends(n: Node, s: string, i: int, eng: var Eng): seq[int] {.gcsafe.} =
    if n == nil:
        return @[i]
    result = @[]
    for mid in node_ends(n, s, i, eng):
        for tail in chain_ends(n.nxt, s, mid, eng):
            if tail notin result:
                result.add(tail)
        if eng.tooFar:
            return @[]

proc chain_matches(n: Node, s: string, i: int, eng: var Eng): bool =
    if eng.tooFar:
        return false
    if n == nil:
        return true
    for mid in node_ends(n, s, i, eng):
        if chain_matches(n.nxt, s, mid, eng):
            return true
    false

proc set_error(p: var Parse, msg: string) =
    if p.error.len == 0:
        p.error = "invalid pattern: " & msg

proc parse_alt(p: var Parse): Node {.gcsafe.}

proc parse_class(p: var Parse): Node =
    inc p.i
    var neg = false
    if p.i < p.pat.len and p.pat[p.i] == '^':
        neg = true
        inc p.i
    var cls: set[char] = {}
    var first = true
    while p.i < p.pat.len and not (p.pat[p.i] == ']' and not first):
        first = false
        var ch: char
        if p.pat[p.i] == '\\':
            inc p.i
            if p.i >= p.pat.len:
                set_error(p, "trailing backslash")
                return nil
            ch = unescape(p.pat[p.i])
            inc p.i
        elif p.i + 2 < p.pat.len and p.pat[p.i + 1] == '-' and p.pat[p.i + 2] != ']':
            let lo = p.pat[p.i]
            let hi = p.pat[p.i + 2]
            if lo > hi:
                set_error(p, "invalid range")
                return nil
            for c in lo .. hi:
                add_cls(cls, c, p.fold)
            p.i += 3
            continue
        else:
            ch = p.pat[p.i]
            inc p.i
        add_cls(cls, ch, p.fold)
    if p.i >= p.pat.len or p.pat[p.i] != ']':
        set_error(p, "unclosed character class")
        return nil
    inc p.i
    if cls.card == 0:
        set_error(p, "empty character class")
        return nil
    Node(k: nkClass, neg: neg, cls: cls)

proc parse_atom(p: var Parse): Node =
    if p.i >= p.pat.len:
        set_error(p, "nothing to repeat")
        return nil
    let ch = p.pat[p.i]
    case ch
    of '*', '+', '?':
        set_error(p, "nothing to repeat")
        return nil
    of ')':
        set_error(p, "unmatched )")
        return nil
    of '(':
        inc p.i
        result = parse_alt(p)
        if p.error.len > 0:
            return nil
        if p.i >= p.pat.len or p.pat[p.i] != ')':
            set_error(p, "unmatched (")
            return nil
        inc p.i
    of '.':
        inc p.i
        result = Node(k: nkAny)
    of '^':
        inc p.i
        result = Node(k: nkBol)
    of '$':
        inc p.i
        result = Node(k: nkEol)
    of '[':
        result = parse_class(p)
    of '\\':
        inc p.i
        if p.i >= p.pat.len:
            set_error(p, "trailing backslash")
            return nil
        result = Node(k: nkLit, c: fold_char(unescape(p.pat[p.i]), p.fold))
        inc p.i
    else:
        result = Node(k: nkLit, c: fold_char(ch, p.fold))
        inc p.i

proc parse_bounds(p: var Parse): tuple[ok: bool, rmin, rmax: int] =
    ## `p.i` points at `{`. On failure the index is restored and `ok` is false.
    let start = p.i
    inc p.i
    var body = ""
    while p.i < p.pat.len and p.pat[p.i] != '}':
        body.add(p.pat[p.i])
        inc p.i
    if p.i >= p.pat.len or body.len == 0:
        p.i = start
        return
    inc p.i
    var left = body
    var right = ""
    var unbounded = false
    if ',' in body:
        let comma = body.find(',')
        left = body[0 ..< comma]
        right = body[comma + 1 .. ^1]
        unbounded = right.len == 0
    if left.len == 0:
        p.i = start
        return
    var rmin, rmax: int
    try:
        rmin = parseInt(left)
        if unbounded:
            rmax = -1
        elif right.len == 0:
            rmax = rmin
        else:
            rmax = parseInt(right)
    except ValueError:
        p.i = start
        return
    if rmin < 0 or (rmax >= 0 and rmax < rmin) or rmin > 1000 or rmax > 1000:
        set_error(p, "invalid repeat")
        return
    (true, rmin, rmax)

proc take_quant(p: var Parse, atom: Node): Node =
    if p.i >= p.pat.len or atom == nil:
        return atom
    var rmin = 0
    var rmax = 0
    case p.pat[p.i]
    of '*':
        inc p.i
        rmin = 0
        rmax = -1
    of '+':
        inc p.i
        rmin = 1
        rmax = -1
    of '?':
        inc p.i
        rmin = 0
        rmax = 1
    of '{':
        let bounds = parse_bounds(p)
        if p.error.len > 0:
            return nil
        if not bounds.ok:
            return atom
        rmin = bounds.rmin
        rmax = bounds.rmax
    else:
        return atom
    Node(k: nkRep, sub: atom, rmin: rmin, rmax: rmax)

proc parse_concat(p: var Parse): Node =
    var nodes: seq[Node] = @[]
    while p.i < p.pat.len and p.pat[p.i] notin {'|', ')'}:
        let atom = parse_atom(p)
        if p.error.len > 0:
            return nil
        let wrapped = take_quant(p, atom)
        if p.error.len > 0:
            return nil
        if wrapped != nil and wrapped.k == nkRep:
            nodes.add(wrapped)
        else:
            nodes.add(detach_chain(wrapped))
    link_nodes(nodes)

proc parse_alt(p: var Parse): Node {.gcsafe.} =
    var branches: seq[Node] = @[]
    while true:
        branches.add(parse_concat(p))
        if p.error.len > 0:
            return nil
        if p.i < p.pat.len and p.pat[p.i] == '|':
            inc p.i
            continue
        break
    if branches.len == 1:
        return branches[0]
    var acc = branches[0]
    for i in 1 ..< branches.len:
        acc = Node(k: nkAlt, sub: acc, other: branches[i])
    acc

proc compile_pattern*(pattern: string, ignoreCase: bool): tuple[pat: Pattern, error: string] =
    if pattern.len == 0:
        return (Pattern(fold: ignoreCase), "")
    var p = Parse(pat: pattern, fold: ignoreCase)
    let root = parse_alt(p)
    if p.error.len > 0:
        return (nil, p.error)
    if p.i != pattern.len:
        return (nil, "invalid pattern: unmatched )")
    (Pattern(root: root, fold: ignoreCase), "")

proc pattern_matches*(pat: Pattern, line: string): tuple[matched: bool, error: string] =
    if pat == nil or pat.root == nil:
        return (true, "")
    var eng = Eng(fold: pat.fold)
    for start in 0 .. line.len:
        if chain_matches(pat.root, line, start, eng):
            return (true, "")
        if eng.tooFar:
            return (false, "invalid pattern: too expensive")
    (false, "")
