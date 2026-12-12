#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
# Control bits that Java packs and the native code and shaders unpack by number, from the sources:
#   1. ShadeLook.giControl (ShadePixelGi writes it, the shared shaders read it): every component a shader reads is written and
#      every one written is read; every flag bit of .y that Java sets is tested by a shader ("uint(...giControl.y) & Nu") and
#      every bit tested is set; the value field Java shifts into .y ("strength << 5") is the one shaders shift out (">> 5u")
#      and lies above every flag; the fraction Java adds to .y is read (fract) and the reverse; every threshold a shader
#      compares .x, .z or .w against ("> 1.5") separates two values Java writes there (0, before anything is written, counts).
#   2. GiPixelParams.control.x's switch bits: every "1 << N" ShadePixelGi ORs into tries is a GI_TRY_*, GI_TEST_* or
#      GI_STEADY_* bit of mcgi.h, a define named in the line's comment has that bit, and every such define is set by Java
#      unless mcgi.h says the native code sets it ("set here, never by the caller").
#   3. The GI ray flags (GI_RAY_* in mcgipixel.m, defined there only): no two flags share a bit, and every flag bit that
#      giRayBuildVariant passes on as the function constant of the same number (its indices[] list) is a defined flag.
#   python3 tools/shade/gipixelcheck/controlbits.py <repository root> [-v]
import os
import re
import sys

sys.dont_write_bytecode = True  # leave no __pycache__ beside the scripts
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import csource  # noqa: E402

ROOT = sys.argv[1] if len(sys.argv) > 1 else '.'
VERBOSE = '-v' in sys.argv[2:]
SHADE = os.path.join(ROOT, 'metal/src/main/resources/mcopt/shade')
NATIVE = os.path.join(ROOT, 'metal/src/main/native')
JAVA = os.path.join(ROOT, 'metal/src/main/java/mcopt/metal/shade')
fails, summary = [], []


def bits(mask):
    return [b for b in range(32) if mask >> b & 1]


def call_args(text, i):
    """The arguments of the call whose '(' is at text[i], split at top-level commas."""
    depth, cur, out = 0, '', []
    for j in range(i, len(text)):
        c = text[j]
        if c in '([{':
            depth += 1
            if depth == 1:
                continue
        elif c in ')]}':
            depth -= 1
            if depth == 0:
                out.append(cur)
                return out
        if c == ',' and depth == 1:
            out.append(cur)
            cur = ''
        else:
            cur += c
    return out


# ---- 1. giControl ----
spg = csource.strip_comments(csource.read(os.path.join(JAVA, 'ShadePixelGi.java')))
written = {}       # component -> set of values written (x, z, w)
y_flags, y_field, y_fraction = {}, None, False
for m in re.finditer(r'\.putFloat\s*\(', spg):
    a = call_args(spg, m.end() - 1)
    if len(a) != 2:
        continue
    o = re.fullmatch(r'\s*ShadeLook\.GI_CONTROL\s*(?:\+\s*(\d+))?\s*', a[0])
    if not o:
        continue
    comp = 'xyzw'[int(o.group(1) or 0) // 4]
    line = csource.line_of(spg, m.start())
    expr = a[1]
    if comp == 'y':
        if re.search(r'Math\.floor\s*\(', expr):
            y_fraction = True
            continue
        for n in re.findall(r'\?\s*(\d+)\s*:\s*0\b', expr):
            y_flags.setdefault(int(n), []).append(line)
        for n in re.findall(r'\b1\s*<<\s*(\d+)', expr):
            y_flags.setdefault(1 << int(n), []).append(line)
        sh = re.findall(r'\b[a-z]\w*\s*<<\s*(\d+)', expr)
        if sh:
            y_field = (int(sh[0]), line)
    else:
        vals = re.findall(r'\?\s*([\d.]+)f?\s*:\s*([\d.]+)f?', expr) or [(v, v) for v in re.findall(r'^\s*([\d.]+)f?\s*$', expr)]
        if not vals:
            fails.append(f'ShadePixelGi.java:{line}: giControl.{comp} = "{expr.strip()}": the check cannot read the values written')
        for pair in vals:
            written.setdefault(comp, set()).update(float(v) for v in pair)
shader_reads = {}  # component -> [where]
y_tests, y_shifts, y_fract, thresholds = {}, {}, [], {}
for name in sorted(os.listdir(SHADE)):
    if not name.endswith('.metal'):
        continue
    text = csource.strip_comments(csource.read(os.path.join(SHADE, name)))
    for m in re.finditer(r'giControl\s*\.\s*([xyzw])\b', text):
        where = f'{name}:{csource.line_of(text, m.start())}'
        shader_reads.setdefault(m.group(1), []).append(where)
        if m.group(1) != 'y':
            t = re.match(r'\s*(>=|<=|>|<)\s*([\d.]+)', text[m.end():])
            if t:
                thresholds.setdefault(m.group(1), []).append((float(t.group(2)), where))
            else:
                fails.append(f'{where}: giControl.{m.group(1)} read other than compared with a number: the check cannot follow it')
            continue
        after = text[m.end():m.end() + 40]
        before = text[max(0, m.start() - 40):m.start()]
        t = re.match(r'[^)]*\)\s*&\s*(\d+)u?', after)
        s = re.match(r'[^)]*\)\s*>>\s*(\d+)u?', after)
        if re.search(r'uint\s*\([\w.\->]*$', before) and t:
            for b in bits(int(t.group(1))):
                y_tests.setdefault(1 << b, []).append(where)
        elif re.search(r'uint\s*\([\w.\->]*$', before) and s:
            y_shifts.setdefault(int(s.group(1)), []).append(where)
        elif re.search(r'fract\s*\([\w.\->]*$', before):
            y_fract.append(where)
        else:
            fails.append(f'{where}: giControl.y read other than "uint(...) & N", "uint(...) >> N" or fract(...): the check cannot follow it')
for comp in 'xyzw':
    w = comp in written or (comp == 'y' and (y_flags or y_field))
    r = comp in shader_reads
    if w and not r:
        fails.append(f'ShadePixelGi.java writes giControl.{comp}, which no shader reads')
    if r and not w:
        fails.append(f'giControl.{comp} is read ({shader_reads[comp][0]}) but ShadePixelGi.java never writes it')
for bit, lines in sorted(y_flags.items()):
    if bit & (bit - 1):
        fails.append(f'ShadePixelGi.java:{lines[0]}: giControl.y flag {bit} is not a single bit')
    if bit not in y_tests:
        fails.append(f'ShadePixelGi.java:{lines[0]}: sets giControl.y bit {bit}, which no shader tests')
for bit, where in sorted(y_tests.items()):
    if bit not in y_flags:
        fails.append(f'{where[0]}: tests giControl.y bit {bit}, which ShadePixelGi.java never sets')
for shift, where in sorted(y_shifts.items()):
    if not y_field or shift != y_field[0]:
        fails.append(f'{where[0]}: reads giControl.y >> {shift}, ShadePixelGi.java shifts its value by {y_field[0] if y_field else "nothing"}')
if y_field:
    if not y_shifts:
        fails.append(f'ShadePixelGi.java:{y_field[1]}: shifts a value into giControl.y from bit {y_field[0]}, which no shader reads')
    over = [b for b in y_flags if b >= 1 << y_field[0]]
    if over:
        fails.append(f'ShadePixelGi.java:{y_field[1]}: giControl.y flag(s) {over} overlap the value shifted in from bit {y_field[0]}')
if y_fraction != bool(y_fract):
    fails.append('giControl.y\'s fraction is ' + ('written by ShadePixelGi.java but read by no shader' if y_fraction else f'read ({y_fract[0]}) but never written'))
for comp, ts in sorted(thresholds.items()):
    vals = written.get(comp, set()) | {0.0}
    for t, where in ts:
        if not (any(v > t for v in vals) and any(v <= t for v in vals)):
            fails.append(f'{where}: compares giControl.{comp} with {t}, but ShadePixelGi.java writes only {sorted(vals)} there (0 before it writes)')
summary.append(f'giControl: components {"".join(sorted(shader_reads))}, .y bits {sorted(y_flags)} and the field from bit {y_field[0] if y_field else "-"}, '
               f'{sum(len(t) for t in thresholds.values())} thresholds')

# ---- 2. control.x switch bits ----
mcgi = csource.read(os.path.join(NATIVE, 'mcgi.h'))
defs = {}
for m in re.finditer(r'(?m)^#define\s+(GI_(?:TRY|TEST|STEADY)_\w+|GI_\w+_READY)\s+\(1u\s*<<\s*(\d+)\)(.*)$', mcgi):
    defs[m.group(1)] = (int(m.group(2)), 'never by the caller' in m.group(3))
raw = csource.read(os.path.join(JAVA, 'ShadePixelGi.java'))
java_bits = {}
m = re.search(r'\bint\s+tries\s*=([^;]*);', raw)
if not m:
    fails.append('ShadePixelGi.java: no "int tries = ..." (the GI_TRY_* bits): the check no longer finds them')
else:
    spans = [(m.start(), m.end())] + [(x.start(), x.end()) for x in re.finditer(r'tries\s*\|=\s*1\s*<<\s*\d+\s*;[^\n]*', raw)]
    for a, b in spans:
        seg = raw[a:b]
        line = raw.count('\n', 0, a) + 1
        named = re.findall(r'//\s*(GI_\w+)', seg)
        found = [int(n) for n in re.findall(r'\b1\s*<<\s*(\d+)', seg)]
        for n in found:
            java_bits.setdefault(n, []).append(line)
        for name in named:
            if name not in defs:
                fails.append(f'ShadePixelGi.java:{line}: the comment names {name}, which mcgi.h does not define')
            elif len(found) == 1 and defs[name][0] != found[0]:
                fails.append(f'ShadePixelGi.java:{line}: sets bit {found[0]} for {name}, which mcgi.h defines as bit {defs[name][0]}')
by_bit = {}
for name, (bit, native_only) in defs.items():
    by_bit.setdefault(bit, []).append(name)
for bit, names in sorted(by_bit.items()):
    if len(names) > 1:
        fails.append(f'mcgi.h: control bit {bit} has more than one name: {", ".join(names)}')
for bit, lines in sorted(java_bits.items()):
    if bit not in by_bit:
        fails.append(f'ShadePixelGi.java:{lines[0]}: sets control bit {bit} in tries, which no GI_TRY_/GI_TEST_/GI_STEADY_ define of mcgi.h names')
for name, (bit, native_only) in sorted(defs.items()):
    if not native_only and bit not in java_bits:
        fails.append(f'mcgi.h: {name} (bit {bit}) is never set by ShadePixelGi.java')
summary.append(f'control.x: {len(java_bits)} switch bits against {len(defs)} defines')

# ---- 3. GI ray flags ----
pixel = csource.strip_comments(csource.read(os.path.join(NATIVE, 'mcgipixel.m')))
flags = {}
for m in re.finditer(r'\b(GI_RAY_\w+)\s*=\s*1u(?:ll)?\s*<<\s*(\d+)', pixel):
    flags.setdefault(m.group(1), []).append(int(m.group(2)))
elsewhere = [f for f in os.listdir(NATIVE) if f != 'mcgipixel.m' and f.endswith(('.m', '.h'))
             and re.search(r'\bGI_RAY_\w+\s*=\s*1u(?:ll)?\s*<<', csource.strip_comments(csource.read(os.path.join(NATIVE, f))))]
if elsewhere:
    fails.append(f'GI_RAY_* flags are also defined in {", ".join(elsewhere)}: compare them with mcgipixel.m')
fbits = {}
for name, bs in flags.items():
    if len(bs) > 1:
        fails.append(f'mcgipixel.m: {name} is defined more than once')
    fbits.setdefault(bs[0], []).append(name)
for bit, names in sorted(fbits.items()):
    if len(names) > 1:
        fails.append(f'mcgipixel.m: ray flag bit {bit} is shared by {", ".join(names)}')
r = csource.function_body(pixel, 'giRayBuildVariant')
ind = r and re.search(r'indices\s*\[\s*\]\s*=\s*\{([^}]*)\}', pixel[r[0]:r[1]])
if not ind:
    fails.append('mcgipixel.m: giRayBuildVariant has no indices[] list: the check no longer finds the flags passed as constants')
else:
    for n in [int(x) for x in ind.group(1).split(',') if x.strip()]:
        if n not in fbits:
            fails.append(f'mcgipixel.m: giRayBuildVariant passes ray flag bit {n} as function constant {n}, but no GI_RAY_* flag has that bit')
if len(flags) < 10:
    fails.append(f'only {len(flags)} GI_RAY_* flags found in mcgipixel.m: the check no longer reads them')
summary.append(f'{len(flags)} ray flags on distinct bits')

if VERBOSE:
    print(f'  giControl.y flags (Java): {sorted(y_flags)}; tested: {sorted(y_tests)}; field: {y_field}; shifts read: {sorted(y_shifts)}')
    print(f'  giControl written: { {k: sorted(v) for k, v in written.items()} }; thresholds: {thresholds}')
    print(f'  control.x bits (Java): {sorted(java_bits)}; defines: { {k: v[0] for k, v in defs.items()} }')
if fails:
    for f in fails:
        print('FAIL ' + f)
    print(f'FAIL control bits: {len(fails)} problem(s)')
    sys.exit(1)
print('PASS control bits agree between Java, native code and shaders: ' + '; '.join(summary))
