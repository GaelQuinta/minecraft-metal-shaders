# Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
# Small text helpers shared by the source checks beside it (bindings.py, constants.py, layouts.py, controlbits.py): C, Objective-C,
# Metal and Java read as text. No compiler, no game.
import re


def read(path):
    with open(path, encoding='utf-8', errors='replace') as f:
        return f.read()


def strip_comments(text):
    """The text with // and /* */ comments blanked (newlines kept, so offsets and line numbers still match)."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c in '"\'':
            j = i + 1
            while j < n and text[j] != c and text[j] != '\n':
                j += 2 if text[j] == '\\' else 1
            out.append(text[i:j + 1])
            i = j + 1
        elif text.startswith('//', i):
            j = text.find('\n', i)
            j = n if j < 0 else j
            out.append(' ' * (j - i))
            i = j
        elif text.startswith('/*', i):
            j = text.find('*/', i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r'[^\n]', ' ', text[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return ''.join(out)


def line_of(text, pos):
    return text.count('\n', 0, pos) + 1


def match_close(text, i, open_ch, close_ch):
    """Index of the bracket closing the one at text[i] (open_ch), nested brackets of that kind counted."""
    depth = 0
    for j in range(i, len(text)):
        if text[j] == open_ch:
            depth += 1
        elif text[j] == close_ch:
            depth -= 1
            if depth == 0:
                return j
    return -1


def message_end(text, i):
    """From inside an Objective-C message (just after a method's colon), the index of the ']' that closes it."""
    depth = 0
    for j in range(i, len(text)):
        c = text[j]
        if c in '([':
            depth += 1
        elif c in ')]':
            if depth == 0:
                return j
            depth -= 1
    return -1


def function_body(text, name):
    """(start, end, params) of the definition of C function name (the body between its braces), or None. text: comments stripped."""
    for m in re.finditer(r'(?m)^[A-Za-z_][^;{}()]*?\b' + re.escape(name) + r'\s*\(', text):
        p = m.end() - 1
        q = match_close(text, p, '(', ')')
        if q < 0:
            continue
        rest = text[q + 1:q + 200].lstrip()
        if rest.startswith('{'):
            b = q + 1 + text[q + 1:].index('{')
            e = match_close(text, b, '{', '}')
            return b, e, text[p + 1:q]
    return None


def defines(texts):
    """name -> value text of every object-like #define in texts."""
    out = {}
    for t in texts:
        for m in re.finditer(r'(?m)^[ \t]*#[ \t]*define[ \t]+([A-Za-z_]\w*)[ \t]+([^\n]+)$', t):
            out.setdefault(m.group(1), m.group(2).strip())
    return out


_SAFE = re.compile(r'^[\d\s+\-*/()<>|&^~xXa-fA-FuUlL]*$')


def evaluate(expr, names, depth=0):
    """The integer value of a small C expression, substituting names (dict) and #defines; None when it is not a constant."""
    expr = re.sub(r'\(\s*(?:NSUInteger|int|uint32_t|unsigned|uint)\s*\)', '', expr).strip()
    if depth > 8:
        return None
    def sub(m):
        w = m.group(0)
        if w in names:
            v = evaluate(names[w], names, depth + 1)
            return '(' + str(v) + ')' if v is not None else w
        return w
    e = re.sub(r'\b[A-Za-z_]\w*\b', sub, expr)
    e = re.sub(r'(?<=\d)[uUlL]+\b', '', e)
    if re.search(r'[A-Za-z_]', re.sub(r'0[xX][0-9a-fA-F]+', '', e)) or not _SAFE.match(e):
        return None
    try:
        return int(eval(e.replace('/', '//'), {'__builtins__': {}}))
    except Exception:
        return None
