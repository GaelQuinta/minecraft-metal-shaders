#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
# Every slot bound on a shaded render encoder, from the sources (slots.sh's check for all binders, not only the water's GI
# textures). A shaded encoder gets the globals of several modules one after the other, ShadeBindings.bind on the Java side and
# reopenBind (mcshade.m) for the encoders own terrain reopens: the shade globals, the water, the coloured and dynamic lights.
# A later module binding the same slot of the same stage replaces the earlier one for every draw that follows, and nothing
# in the fixture composes with all of them bound (a coloured-light texture once took the traced water mirror's slot so).
# Then own terrain's draws (mco_draw, mcown.m) bind their own arguments over that.
#   python3 tools/shade/gipixelcheck/bindings.py <repository root> [-v]     (-v: list every slot found)
# Checks:
#   1. no two global binders bind the same (stage, kind, index): kind texture, buffer (setXBuffer and setXBytes) or sampler;
#   2. own terrain's per-draw bindings replace a global only at the slots listed in OVERRIDES below (own_vs reads its
#      own argument there; ShadeBindings rebinds the globals after own terrain draws, MetalRenderPass.reapplyPipeline);
#   3. every texture, buffer and sampler that own terrain's shaded stages declare (own_vs in own/terrain.metal, shade_own_fs in
#      terrain_own.metal, every #ifdef branch) is bound by a global binder or by the draw.
# The binders are found from reopenBind by following calls to functions with "bind" in their name, so a new module's
# binder joins the check by itself. An index the check cannot reduce to a number fails: make it a literal or a #define.
# Indices bound only by the backend for the game's own pipelines (mcmetal.m, at indices chosen in Java) and by far terrain's
# draws (mclod.m, lodseam.m) are not covered: they draw other pipelines and ShadeBindings rebinds after them.
# A function, file or entry point the check starts from that is not there at all (the sources were reorganised) prints SKIP
# and exits 0: the check needs updating, but nothing was found wrong. A clash or a slot nothing binds still fails.
import os
import re
import sys

sys.dont_write_bytecode = True  # leave no __pycache__ beside the scripts
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import csource  # noqa: E402

ROOT = sys.argv[1] if len(sys.argv) > 1 else '.'
VERBOSE = '-v' in sys.argv[2:]
NATIVE = os.path.join(ROOT, 'metal/src/main/native')
SHADE = os.path.join(ROOT, 'metal/src/main/resources/mcopt/shade')
OWN = os.path.join(ROOT, 'metal/src/main/resources/mcopt/own/terrain.metal')
START = ('mcshade.m', 'reopenBind')   # what ShadeBindings.bind binds, for an encoder the backend reopened (mcshade.m)
DRAW = ('mcown.m', 'mco_draw')        # own terrain's draw
ENTRIES = [('vertex', OWN, 'own_vs'), ('fragment', os.path.join(SHADE, 'terrain_own.metal'), 'shade_own_fs')]

# (stage, kind, index): why own terrain's draw may bind its own argument over the global there.
OVERRIDES = {
    ('vertex', 'buffer', 16): 'own_vs reads its vertex arena there, not ShadeFrame',
    ('vertex', 'buffer', 17): 'own_vs reads its sections there, not ShadeLook',
    ('vertex', 'buffer', 18): 'own_vs reads its records there, not ShadeGpu',
    ('vertex', 'buffer', 19): 'own_vs reads its draw lists there, not ShadeResources',
    ('vertex', 'buffer', 24): 'own_vs reads its fog block there (F_FOGVERT), not the dynamic lights',
    ('vertex', 'texture', 17): 'own_vs reads the lightmap there, not the sky LUT',
}



def skip(why):
    print(f'SKIP the shaded encoder\'s bindings: {why}; nothing was compared (update bindings.py to the sources)')
    sys.exit(0)


if not os.path.isdir(NATIVE):
    skip(f'no {os.path.relpath(NATIVE, ROOT)}')
for _, path, entry in ENTRIES:
    if not os.path.exists(path):
        skip(f'{os.path.relpath(path, ROOT)} (with {entry}) not found')

STAGES = {'Vertex': 'vertex', 'Fragment': 'fragment', 'Mesh': 'mesh', 'Object': 'object', 'Tile': 'tile'}
KINDS = {'Texture': 'texture', 'Buffer': 'buffer', 'Bytes': 'buffer', 'SamplerState': 'sampler'}
BIND = re.compile(r'\bset(Vertex|Fragment|Mesh|Object|Tile)(Texture|Buffer|Bytes|SamplerState)(s?)\s*:')

sources = {}
for name in sorted(os.listdir(NATIVE)):
    if name.endswith(('.m', '.h', '.c')):
        sources[name] = csource.strip_comments(csource.read(os.path.join(NATIVE, name)))
DEFINES = csource.defines(sources.values())
fails = []


def find(name, prefer=None):
    order = ([prefer] if prefer else []) + [f for f in sources if f != prefer]
    for f in order:
        r = csource.function_body(sources[f], name)
        if r:
            return f, r
    return None, None


def top_split(s, keyword):
    """s split at the first top-level occurrence of keyword (e.g. ' atIndex:'), or (s, None)."""
    depth = 0
    for j in range(len(s)):
        c = s[j]
        if c in '([':
            depth += 1
        elif c in ')]':
            depth -= 1
        elif depth == 0 and s.startswith(keyword, j):
            return s[:j], s[j + len(keyword):]
    return s, None


def shaded(expr):
    """The shaded branch of 'w->shade ? A : B' (own terrain while shading); other text unchanged."""
    return re.sub(r'\b\w+->shade\s*\?\s*([^:?]+?)\s*:\s*[^\],;]+', r'\1', expr)


def binds(fname, func, args=None, seen=None):
    """[(stage, kind, index or None, resource, where)] bound by func and the *bind* functions it calls, args: param -> value."""
    seen = seen if seen is not None else set()
    f, r = find(func, fname)
    if not r or (f, func) in seen:
        return []
    seen.add((f, func))
    text = sources[f]
    b, e, params = r
    body = text[b:e]
    names = dict(DEFINES)
    names.update({k: shaded(v) for k, v in re.findall(r'\bint\s+(\w+)\s*=\s*([^;]+);', body)})
    names.update(args or {})
    out = []
    for m in BIND.finditer(body):
        stage, kind = STAGES[m.group(1)], KINDS[m.group(2)]
        end = csource.message_end(body, m.end())
        call = body[m.end():end]
        where = f'{f}:{csource.line_of(text, b + m.start())} {func}'
        if m.group(3):  # setXTextures:list withRange:NSMakeRange(a, n)
            res, rng = top_split(call, ' withRange:')
            nums = re.findall(r'NSMakeRange\s*\(([^,]+),([^)]+)\)', rng or '')
            lo = csource.evaluate(nums[0][0], names) if nums else None
            cnt = csource.evaluate(nums[0][1], names) if nums else None
            if lo is None or cnt is None:
                out.append((stage, kind, None, res.strip(), where + ' (range ' + (rng or '?').strip() + ')'))
            else:
                out += [(stage, kind, lo + k, f'{res.strip()}[{k}]', where) for k in range(cnt)]
            continue
        head, idx = top_split(call, 'atIndex:')
        if idx is None:
            continue
        res = re.split(r'\s+(?:offset|length):', head.strip())[0].strip()
        value = csource.evaluate(shaded(idx), names)
        out.append((stage, kind, value, ' '.join(res.split()), where + ('' if value is not None else f' (index "{idx.strip()}")')))
    # the binders it calls, with literal arguments carried into their parameters
    for m in re.finditer(r'\b(\w*[Bb]ind\w*)\s*\(', body):
        callee = m.group(1)
        if callee == func:
            continue
        cf, cr = find(callee)
        if not cr:
            continue
        close = csource.match_close(body, m.end() - 1, '(', ')')
        actual = [a.strip() for a in split_args(body[m.end():close])]
        formal = [p.strip().split()[-1].lstrip('*') if p.strip() else '' for p in split_args(cr[2])]
        sub = {p: shaded(a) for p, a in zip(formal, actual) if csource.evaluate(shaded(a), names) is not None}
        out += binds(cf, callee, sub, seen)
    return out


def split_args(s):
    parts, depth, cur = [], 0, ''
    for c in s:
        if c in '([{':
            depth += 1
        elif c in ')]}':
            depth -= 1
        if c == ',' and depth == 0:
            parts.append(cur)
            cur = ''
        else:
            cur += c
    if cur.strip():
        parts.append(cur)
    return parts


def declared(path, entry):
    """[(kind, index, name, line)] of the [[texture/buffer/sampler(N)]] arguments of entry, in every #ifdef branch."""
    raw = csource.read(path)
    text = csource.strip_comments(raw)
    m = re.search(r'\b(?:vertex|fragment)\s+[\w:<>, ]+?\s+' + re.escape(entry) + r'\s*\(', text)
    if not m:
        skip(f'no entry point {entry} in {os.path.relpath(path, ROOT)}')
    region = text[m.end():text.index('{', m.end())]
    names = csource.defines([text])
    out = []
    for a in re.finditer(r'(\w+)\s*\[\[\s*(texture|buffer|sampler)\s*\(\s*([^)]+?)\s*\)', region):
        v = csource.evaluate(a.group(3), names)
        if v is None:
            fails.append(f'{entry}: argument {a.group(1)}: index "{a.group(3)}" is not a number')
            continue
        out.append((a.group(2), v, a.group(1), csource.line_of(text, m.end() + a.start())))
    return out


# 1. the global binders
for f, func in (START, DRAW):
    if not find(func, f)[1]:
        skip(f'function {func} not found in the native sources (looked first in {f})')
glob = binds(*START)
if not glob:
    skip(f'no binds found from {START[1]} ({START[0]}): the check no longer sees the shaded encoder\'s binders')
draw = binds(*DRAW)
if not draw:
    skip(f'no binds found in {DRAW[1]} ({DRAW[0]})')
for stage, kind, idx, res, where in glob + draw:
    if idx is None:
        fails.append(f'{where}: {stage} {kind} for {res}: index is not a literal or #define')
by_slot = {}
for stage, kind, idx, res, where in glob:
    if idx is not None:
        by_slot.setdefault((stage, kind, idx), []).append((where.split()[-1], res, where))
for slot, users in sorted(by_slot.items()):
    funcs = sorted({u[0] for u in users})
    if len(funcs) > 1:
        fails.append(f'{slot[0]} {slot[1]} {slot[2]} is bound by more than one global binder (the later one replaces the earlier for every draw):\n'
                     + '\n'.join(f'      {u[2]}: {u[1]}' for u in users))

# 2. own terrain's draw over the globals
overridden = set()
for stage, kind, idx, res, where in draw:
    slot = (stage, kind, idx)
    if idx is None or slot not in by_slot:
        continue
    overridden.add(slot)
    if slot not in OVERRIDES:
        fails.append(f'{where}: own terrain binds {stage} {kind} {idx} ({res}) over the global '
                     f'{by_slot[slot][0][1]} ({by_slot[slot][0][2]}); if own_vs/shade_own_fs reads its own argument there, add it to OVERRIDES')
notes = [f'override no longer happens: {s[0]} {s[1]} {s[2]} ({why})' for s, why in OVERRIDES.items() if s not in overridden]

# 3. what the shaded stages declare
bound = {(s, k, i) for s, k, i, _, _ in glob + draw if i is not None}
ndecl = 0
for stage, path, entry in ENTRIES:
    for kind, idx, name, line in declared(path, entry):
        ndecl += 1
        if (stage, kind, idx) not in bound:
            fails.append(f'{os.path.relpath(path, ROOT)}:{line} {entry} declares {name} [[{kind}({idx})]], which no binder of the shaded encoder binds')

funcs = sorted({w.split()[-1] for *_, w in glob})
if VERBOSE:
    for tag, rows in (('global', glob), ('draw', draw)):
        for stage, kind, idx, res, where in sorted(rows, key=lambda r: (r[0], r[1], r[2] if r[2] is not None else -1)):
            print(f'  {tag:6} {stage:8} {kind:7} {idx!s:>4}  {res}  ({where})')
    for stage, path, entry in ENTRIES:
        for kind, idx, name, line in declared(path, entry):
            print(f'  {entry:12} {stage:8} {kind:7} {idx:>4}  {name}')
for n in notes:
    print('note ' + n)
if fails:
    for f in fails:
        print('FAIL ' + f)
    print(f'FAIL the shaded encoder\'s bindings: {len(fails)} problem(s)')
    sys.exit(1)
print(f'PASS the shaded encoder\'s bindings: {len(by_slot)} global slots from {", ".join(funcs)} without a clash; own terrain\'s draw '
      f'binds over {len(overridden)} of them, each an allowed override; all {ndecl} slot arguments of own_vs and shade_own_fs are bound')
