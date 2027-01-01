#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
# Struct layouts that Java writes by byte offset, against the compiler's offsets. Java fills GiPixelParams, the 144-byte GI
# cell record, GiParams and ShadeLook's GI fields with literal numbers; the C headers assert little more than their sizes,
# so a field added, moved or resized on one side leaves the other writing into the wrong field without any error.
#   python3 tools/shade/gipixelcheck/layouts.py <repository root> [output dir] [-v]     (-v: list the fields and writes)
# A small program built with clang from the real header (mcgi.h) prints offsetof and sizeof of every field of GiPixelParams,
# GiCell and GiParams; ShadeLook, GiPixelParams and GiCell as the shaders declare them (shade_look.metal with and without
# MCOPT_GI, ptgi_transport_types.metal, ptgi.metal) are compiled beside them with Metal's types mapped to their simd
# equivalents, which have Metal's sizes and alignments. Then:
#   GiPixelParams: the buffer ShadePixelGi allocates is sizeof; every offset ShadePixelGi and GiDimensions write into it
#     (p.putFloat/putInt(N), matrix.get(N, p), memAddress(p) + N) starts a 4-byte lane of one field, a float field for putFloat
#     and a matrix, an integer field for putInt; the shader's struct has the C struct's fields at the C offsets.
#   GiCell: ShadeGiMaterials.STRIDE is sizeof; FACE_OFFSET and EMISSION_OFFSET are offsetof faces and emission; every
#     "offset + N" ShadeGiMaterials and ShadeChunkGi write into the cell buffers is a float lane inside the record (all
#     lanes are floats, so which lane each number means is NOT checked: offset+12 being albedo.w rests on the comments);
#     the shader's struct matches the C struct.
#   GiParams: the buffer ShadeChunkGi allocates is sizeof; its putInt offsets land on integer lanes.
#   ShadeLook: every byte offset constant in ShadeLook.java (VIEW_PROJ ... GI_SCENE, GI_CONTROL) is the offset of the field
#     of the same name in shade_look.metal (with MCOPT_GI), and ShadeLook.SIZE is its size with and without MCOPT_GI.
# Writes through other buffers, or offsets Java computes at run time beyond "literal + index * 4" (whose base alone is
# checked), are not covered.
import os
import re
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True  # leave no __pycache__ beside the scripts
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import csource  # noqa: E402

args = [a for a in sys.argv[1:] if a != '-v']
VERBOSE = '-v' in sys.argv[1:]
ROOT = os.path.abspath(args[0] if args else '.')
OUT = args[1] if len(args) > 1 else tempfile.mkdtemp(prefix='mcopt-layouts.')
NATIVE = os.path.join(ROOT, 'metal/src/main/native')
SHADE = os.path.join(ROOT, 'metal/src/main/resources/mcopt/shade')
JAVA = os.path.join(ROOT, 'metal/src/main/java/mcopt/metal/shade')
C_STRUCTS = ['GiPixelParams', 'GiCell', 'GiParams']
MSL = {'float4x4': 'simd_float4x4', 'float3x3': 'simd_float3x3', 'float2x2': 'simd_float2x2', 'float4': 'simd_float4', 'float3': 'simd_float3',
       'float2': 'simd_float2', 'int4': 'simd_int4', 'int3': 'simd_int3', 'int2': 'simd_int2', 'uint4': 'simd_uint4', 'uint3': 'simd_uint3',
       'uint2': 'simd_uint2', 'uint': 'uint32_t', 'int': 'int32_t', 'float': 'float', 'ushort': 'uint16_t', 'short': 'int16_t'}
fails, skipped = [], []


def kind(ctype):
    return 'f' if 'float' in ctype else 'u' if ('uint' in ctype or 'unsigned' in ctype) else 'i'


def fields(body):
    """[(type, name)] of a struct body: 'type a, b[4], c;' lines (comments stripped)."""
    out = []
    for decl in body.split(';'):
        decl = ' '.join(decl.split())
        if not decl or decl.startswith('#'):
            continue
        m = re.match(r'((?:const\s+)?\w+)\s+(.*)$', decl)
        if not m:
            fails.append(f'cannot read the field declaration "{decl}"')
            continue
        for d in m.group(2).split(','):
            name = re.match(r'\s*(\w+)', d)
            if name:
                out.append((m.group(1), name.group(1)))
    return out


def struct_body(text, name, c=True):
    m = re.search(r'typedef\s+struct\s*\{([^{}]*)\}\s*' + name + r'\s*;', text) if c else re.search(r'\bstruct\s+' + name + r'\s*\{([^{}]*)\}\s*;', text)
    return m.group(1) if m else None


def unifdef(text, *flags):
    r = subprocess.run(['unifdef', *flags], input=text, capture_output=True, text=True)
    return r.stdout


# ---- the program: the real header for the C structs, the shader structs translated ----
header = csource.strip_comments(csource.read(os.path.join(NATIVE, 'mcgi.h')))
prog = ['#import "mcgi.h"', '#include <stdio.h>', '#include <stddef.h>']
layout_fields = {}  # struct -> [(name, kind)]
for s in C_STRUCTS:
    body = struct_body(header, s)
    if body is None:
        fails.append(f'mcgi.h: no typedef struct {{...}} {s}')
        continue
    layout_fields[s] = [(n, kind(t)) for t, n in fields(body)]
msl_structs = {}  # C name -> (source label, body)
look = csource.strip_comments(csource.read(os.path.join(SHADE, 'shade_look.metal')))
look_body = struct_body(look, 'ShadeLook', c=False)
if look_body is None:
    fails.append('shade_look.metal: no struct ShadeLook')
else:
    msl_structs['MslShadeLookPbr'] = ('shade_look.metal (SHADE_PBR_SSR)', unifdef(look_body, '-UMCOPT_GI', '-DSHADE_PBR_SSR'))
    msl_structs['MslShadeLookGi'] = ('shade_look.metal (MCOPT_GI)', unifdef(look_body, '-DMCOPT_GI', '-USHADE_PBR_SSR'))
    msl_structs['MslShadeLookOff'] = ('shade_look.metal (no MCOPT_GI)', unifdef(look_body, '-UMCOPT_GI', '-USHADE_PBR_SSR'))
for name, path in (('GiPixelParams', 'ptgi_transport_types.metal'), ('GiCell', 'ptgi.metal')):
    body = struct_body(csource.strip_comments(csource.read(os.path.join(SHADE, path))), name, c=False)
    if body is None:
        fails.append(f'{path}: no struct {name}')
    else:
        msl_structs['Msl' + name] = (path, body)
for cname, (label, body) in msl_structs.items():
    fl = fields(body)
    for t, n in fl:
        if t not in MSL:
            fails.append(f'{label}: field {n} has type {t}, which the check cannot map to C')
    prog.append('typedef struct {\n' + ''.join(f'\t{MSL.get(t, t)} {n}{dims};\n' for (t, n), dims in zip(fl, [re.search(r'\b' + n + r'\s*((?:\[[^\]]*\])*)', body).group(1) for _, n in fl])) + '} ' + cname + ';')
    layout_fields[cname] = [(n, kind(MSL.get(t, t))) for t, n in fl]
prog.append('int main(void) {')
for s, fl in layout_fields.items():
    prog.append(f'\tprintf("{s} . %zu -\\n", sizeof({s}));')
    for n, k in fl:
        prog.append(f'\tprintf("{s} {n} %zu %zu {k}\\n", offsetof({s}, {n}), sizeof((({s} *) 0)->{n}));')
prog.append('\treturn 0;\n}')
os.makedirs(OUT, exist_ok=True)
src, exe = os.path.join(OUT, 'layouts.m'), os.path.join(OUT, 'layouts')
with open(src, 'w') as f:
    f.write('\n'.join(prog) + '\n')
cc = subprocess.run(['clang', '-x', 'objective-c', '-fno-objc-arc', '-mmacosx-version-min=15.0', '-I', NATIVE, src, '-o', exe], capture_output=True, text=True)
if cc.returncode != 0:
    print(cc.stderr[-3000:])
    print(f'FAIL struct layouts: the layout program ({src}) does not compile')
    sys.exit(1)
size, field = {}, {}
for line in subprocess.run([exe], capture_output=True, text=True, check=True).stdout.splitlines():
    s, n, a, b = line.split()[:4]
    if n == '.':
        size[s] = int(a)
    else:
        field.setdefault(s, []).append((n, int(a), int(b), line.split()[4]))


def lane(s, off):
    """(field name, offset in it, kind) of the field of struct s holding byte off, or None."""
    for n, o, sz, k in field.get(s, []):
        if o <= off < o + sz:
            return n, off - o, k
    return None


# ---- Java ----
def java(path):
    return csource.strip_comments(csource.read(os.path.join(JAVA, path)))


def first_arg(text, i):
    """The first argument of the call whose '(' is at text[i]."""
    depth, j = 0, i
    while j < len(text):
        c = text[j]
        if c in '([':
            depth += 1
        elif c in ')]':
            depth -= 1
            if depth == 0:
                return text[i + 1:j]
        elif c == ',' and depth == 1:
            return text[i + 1:j]
        j += 1
    return ''


def base(expr, names):
    """The literal byte offset of expr: a number or named constant, plus terms 'index * 4' that the base alone stands for."""
    e = re.sub(r'\s*\+\s*(?:\d+\s*\*\s*)?[a-z]\w*(?:\s*\*\s*\d+)?\b', '', expr.strip())  # drop "+ k*4", "+ 4 * c"
    e = re.sub(r'\b(?:offset|off)\b\s*\+?', '', e).strip() or '0'
    return csource.evaluate(e, names)


def root(text, dot):
    """The variable a call chain starts from, scanning back from the '.' at text[dot] over '.name(...)' links."""
    i = dot
    while True:
        j = i - 1
        while j >= 0 and text[j].isspace():
            j -= 1
        if j >= 0 and text[j] == ')':  # a call: back over its arguments to the method's name
            depth = 0
            while j >= 0:
                if text[j] == ')':
                    depth += 1
                elif text[j] == '(':
                    depth -= 1
                    if depth == 0:
                        break
                j -= 1
            j -= 1
            while j >= 0 and text[j].isspace():
                j -= 1
        k = j
        while k >= 0 and (text[k].isalnum() or text[k] == '_'):
            k -= 1
        name = text[k + 1:j + 1]
        b = k
        while b >= 0 and text[b].isspace():
            b -= 1
        if b >= 0 and text[b] == '.' and text[j] != ')':
            i = b
            continue
        if b >= 0 and text[b] == '.':
            i = b
            continue
        return name


def writes(text, buf, names, label):
    """[(offset, 'f'|'i'|'raw'|'mat', where)] written into ByteBuffer buf in text."""
    out = []
    for m in re.finditer(r'\.\s*put(Float|Int)\s*\(', text):
        if root(text, m.start()) != buf:
            continue
        expr = first_arg(text, m.end() - 1)
        v = base(expr, names)
        where = f'{label}:{csource.line_of(text, m.start())}'
        if v is None:  # computed at run time (a face's or channel's offset): not covered
            skipped.append(f'{where}: {buf}.put{m.group(1)}({expr.strip()})')
            continue
        out.append((v, 'f' if m.group(1) == 'Float' else 'i', where))
    for m in re.finditer(r'\.get\s*\(\s*(\d+)\s*,\s*' + buf + r'\s*\)', text):  # JOML Matrix4f.get(index, buffer): 16 floats
        out.append((int(m.group(1)), 'mat', f'{label}:{csource.line_of(text, m.start())}'))
    for m in re.finditer(r'memAddress\s*\(\s*' + buf + r'\s*\)\s*\+\s*(\d+)', text):
        out.append((int(m.group(1)), 'raw', f'{label}:{csource.line_of(text, m.start())}'))
    return out


def check_writes(s, ws, what):
    for off, k, where in ws:
        hit = lane(s, off)
        width = 64 if k == 'mat' else 4
        if hit is None or (off + width > size.get(s, 0)):
            fails.append(f'{where}: {what} writes byte {off}, outside {s} ({size.get(s)} bytes)')
            continue
        n, inner, fk = hit
        if inner % 4:
            fails.append(f'{where}: {what} writes byte {off}, {inner} bytes into {s}.{n}: not a 4-byte lane')
        elif k == 'raw' and inner:
            fails.append(f'{where}: {what} hands native code byte {off}, {inner} bytes into {s}.{n}: not the start of a field')
        elif k == 'f' and fk != 'f':
            fails.append(f'{where}: {what} writes a float at byte {off}, {s}.{n} is an integer field')
        elif k == 'i' and fk == 'f':
            fails.append(f'{where}: {what} writes an int at byte {off}, {s}.{n} is a float field')
        elif k == 'mat':
            end = lane(s, off + 63)
            if fk != 'f' or not end or end[0] != n:
                fails.append(f'{where}: {what} writes a 64-byte matrix at byte {off}, which does not lie in one float field of {s} ({n})')
        if VERBOSE:
            print(f'  {s}: {where} writes {k} at {off} -> {n}+{inner}')


def alloc(text, buf):
    m = re.search(r'\bByteBuffer\s+' + buf + r'\s*=\s*\w+\s*\.\s*calloc\s*\(\s*(\d+)\s*\)', text)
    return int(m.group(1)) if m else None


def compare_struct(cname, mslname, label):
    a = [(n, o, sz) for n, o, sz, _ in field.get(cname, [])]
    b = [(n, o, sz) for n, o, sz, _ in field.get(mslname, [])]
    if a != b or size.get(cname) != size.get(mslname):
        diff = [f'{x} / {y}' for x, y in zip(a, b) if x != y][:3]
        fails.append(f'{label}: struct {cname} differs from mcgi.h (size {size.get(mslname)} / {size.get(cname)}; first differences, C / shader: '
                     + ('; '.join(diff) if diff else f'{len(b)} / {len(a)} fields') + ')')


covered = []
# GiPixelParams
spg, dims = java('ShadePixelGi.java'), java('GiDimensions.java')
n = alloc(spg, 'p')
if n != size.get('GiPixelParams'):
    fails.append(f'ShadePixelGi.java allocates {n} bytes for GiPixelParams, sizeof is {size.get("GiPixelParams")}')
w = writes(spg, 'p', {}, 'ShadePixelGi.java') + writes(dims, 'p', {}, 'GiDimensions.java')
if len(w) < 10:
    fails.append(f'only {len(w)} writes into GiPixelParams found in ShadePixelGi.java and GiDimensions.java: the check no longer reads them')
check_writes('GiPixelParams', w, 'GiPixelParams')
hit = sorted({lane('GiPixelParams', o)[0] for o, *_ in w if lane('GiPixelParams', o)})
covered.append(f'GiPixelParams {len(w)} writes into {len(hit)} of {len(field.get("GiPixelParams", []))} fields')
compare_struct('GiPixelParams', 'MslGiPixelParams', 'ptgi_transport_types.metal')
# GiCell
mat, chunk = java('ShadeGiMaterials.java'), java('ShadeChunkGi.java')
consts = {k: v for k, v in re.findall(r'\b([A-Z][A-Z0-9_]*)\s*=\s*(\d+)\b', mat)}
cell = {n: o for n, o, _, _ in field.get('GiCell', [])}
for name, want, what in (('STRIDE', size.get('GiCell'), 'sizeof(GiCell)'), ('FACE_OFFSET', cell.get('faces'), 'offsetof(GiCell, faces)'),
                         ('EMISSION_OFFSET', cell.get('emission'), 'offsetof(GiCell, emission)')):
    if name not in consts:
        fails.append(f'ShadeGiMaterials.java: no constant {name}')
    elif int(consts[name]) != want:
        fails.append(f'ShadeGiMaterials.java: {name} = {consts[name]}, {what} = {want}')
w = writes(mat, 'cells', consts, 'ShadeGiMaterials.java') + writes(chunk, 'cells', {}, 'ShadeChunkGi.java')
if len(w) < 10:
    fails.append(f'only {len(w)} writes into the cell records found: the check no longer reads them')
check_writes('GiCell', w, 'a GI cell record')
covered.append(f'GiCell {len(w)} writes (range and float lanes only)')
compare_struct('GiCell', 'MslGiCell', 'ptgi.metal')
# GiParams
n = alloc(chunk, 'params')
if n != size.get('GiParams'):
    fails.append(f'ShadeChunkGi.java allocates {n} bytes for GiParams, sizeof is {size.get("GiParams")}')
w = writes(chunk, 'params', {}, 'ShadeChunkGi.java')
check_writes('GiParams', w, 'GiParams')
covered.append(f'GiParams {len(w)} writes')
# ShadeLook
sl = java('ShadeLook.java')
m = re.search(r'public\s+static\s+final\s+int\s+(VIEW_PROJ\s*=.*?);', sl, re.S)
look_fields = {re.sub('_', '', n).lower(): (n, o) for n, o, _, _ in field.get('MslShadeLookGi', [])}
for n, o, _, _ in field.get('MslShadeLookPbr', []):
    look_fields.setdefault(re.sub('_', '', n).lower(), (n, o))
ALIASES = {'VIEW_PROJ': 'viewProjNoJitter', 'PREV_VIEW_PROJ': 'prevViewProjNoJitter'}
nlook = 0
if not m:
    fails.append('ShadeLook.java: no "public static final int VIEW_PROJ = ..." offset list')
else:
    for name, value in re.findall(r'\b([A-Z][A-Z0-9_]*)\s*=\s*(\d+)', m.group(1)):
        nlook += 1
        key = (ALIASES.get(name) or name.replace('_', '')).lower()
        if key not in look_fields:
            fails.append(f'ShadeLook.java: {name} = {value} names no field of shade_look.metal\'s ShadeLook')
        elif look_fields[key][1] != int(value):
            fails.append(f'ShadeLook.java: {name} = {value}, shade_look.metal puts {look_fields[key][0]} at {look_fields[key][1]}')
sm3 = re.search(r'\bSIZE\s*=\s*[\w.]+\s*\?\s*(\d+)\s*:\s*[\w.]+\s*\?\s*(\d+)\s*:\s*(\d+)\s*;', sl)
sm2 = None if sm3 else re.search(r'\bSIZE\s*=\s*[\w.]+\s*\?\s*(\d+)\s*:\s*(\d+)\s*;', sl)
fixed = re.search(r'\bSIZE\s*=\s*(\d+)\s*;', sl)
if fixed:
    for s in ('MslShadeLookPbr', 'MslShadeLookGi', 'MslShadeLookOff'):
        if int(fixed.group(1)) != size.get(s):
            fails.append(f"ShadeLook.java: SIZE is {fixed.group(1)}, {s} is {size.get(s)} bytes")
    covered.append(f'ShadeLook {nlook} offsets and all three sizes')
elif sm3:
    for value, s, what in ((sm3.group(1), 'MslShadeLookPbr', 'with SHADE_PBR_SSR'), (sm3.group(2), 'MslShadeLookGi', 'with MCOPT_GI'), (sm3.group(3), 'MslShadeLookOff', 'without MCOPT_GI/SHADE_PBR_SSR')):
        if int(value) != size.get(s):
            fails.append(f'ShadeLook.java: SIZE {what} is {value}, shade_look.metal\'s ShadeLook is {size.get(s)} bytes')
    covered.append(f'ShadeLook {nlook} offsets and all three sizes')
elif sm2:
    for value, s, what in ((sm2.group(1), 'MslShadeLookGi', 'with MCOPT_GI'), (sm2.group(2), 'MslShadeLookOff', 'without MCOPT_GI')):
        if int(value) != size.get(s):
            fails.append(f'ShadeLook.java: SIZE {what} is {value}, shade_look.metal\'s ShadeLook is {size.get(s)} bytes')
    covered.append(f'ShadeLook {nlook} offsets and both sizes')
else:
    fails.append('ShadeLook.java: no supported SIZE declaration')

if VERBOSE:
    for x in skipped:
        print(f'  not covered (offset computed at run time): {x}')
    for s in field:
        print(f'  {s} ({size[s]} bytes): ' + ', '.join(f'{n}@{o}' for n, o, _, _ in field[s]))
if len(args) < 2:
    shutil.rmtree(OUT, ignore_errors=True)
if fails:
    for f in fails:
        print('FAIL ' + f)
    print(f'FAIL struct layouts: {len(fails)} problem(s)')
    sys.exit(1)
print('PASS struct layouts Java writes by offset agree with the compiler\'s: ' + '; '.join(covered)
      + f'; the shaders\' GiPixelParams and GiCell match mcgi.h ({len(skipped)} writes at computed offsets not covered)')
