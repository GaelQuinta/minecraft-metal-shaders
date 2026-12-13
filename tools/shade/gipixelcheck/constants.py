#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
# Function constants, from the sources: the native code sets them by number (MTLFunctionConstantValues setConstantValue:type:
# atIndex:), the shaders declare them by number ([[function_constant(N)]]) and use them by name. Nothing ties the two but the
# number: a constant set at a number its library does not declare is silently ignored (the feature stays off), and one a
# library declares without is_function_constant_defined and nobody sets fails the pipeline at run time.
#   python3 tools/shade/gipixelcheck/constants.py <repository root> [-v]     (-v: list every constant)
# For each library and the native files that specialise it (GROUPS below):
#   1. every number the native files set is declared in one of the group's libraries;
#   2. a constant declared without an is_function_constant_defined guard is set by the native files;
#   3. no library declares one number under two names, or one name at two numbers;
#   4. the type set (MTLDataTypeBool, ...) is the declared type, and the C variable passed has that type when it is
#      declared in the file;
#   5. every function_constant(name) attribute names a constant the library declares.
# A library is the list of files the mod concatenates for it (ShadeMsl.prelude and ownFragmentSource; ptgi_pipeline.txt).
# Not covered: whether a constant is set on every path that needs it (a set inside an "if" counts as set).
# A group whose files are not all there, or whose native files set no constant or libraries declare none (the sources were
# reorganised), prints SKIP and is left out, exit 0 if nothing else fails: the check needs updating, but nothing was found
# wrong. A number, name or type that differs still fails.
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
OWN = os.path.join(ROOT, 'metal/src/main/resources/mcopt/own')
# ShadeMsl.prelude(): what goes in front of every shaded stage (dynlight.metal and colorlight.metal: DynLightMsl.prelude)
PRELUDE = ['shade_look.metal', 'shade_common.metal', 'shade_clouds.metal', 'shade_m2.metal', 'shade_dims.metal', 'dynlight.metal',
           'colorlight.metal', 'shade_dynlight.metal']


def pipeline_list():
    path = os.path.join(SHADE, 'ptgi_pipeline.txt')
    if not os.path.exists(path):
        return [path]  # (reported missing with the group)
    return [l.strip() for l in csource.read(path).splitlines() if l.strip()]


if not os.path.isdir(NATIVE):
    print(f'SKIP function constants: no {os.path.relpath(NATIVE, ROOT)}; nothing was compared (update constants.py to the sources)')
    sys.exit(0)


# name: (native files that set the constants, {library: [its files]})
GROUPS = {
    'own terrain': (['mcown.m'], {
        # ShadeMsl.ownPrefix() + own/terrain.metal (own_vs, own_fs and the cull kernels)
        'own/terrain.metal': [os.path.join(SHADE, 'shade_look.metal'), os.path.join(SHADE, 'colorlight.metal'), os.path.join(OWN, 'terrain.metal')],
        # ShadeMsl.ownFragmentSource: prelude, ptgi_guides, the weather prelude, the water prelude, terrain_own.metal
        'terrain_own.metal': [os.path.join(SHADE, f) for f in PRELUDE + ['ptgi_guides.metal', 'weather_surface.metal', 'water.metal', 'terrain_own.metal']],
    }),
    # mcgipixel.m and the headers it includes (all but the shafts', which specialise vl.metal)
    'path-traced GI': (['mcgipixel.m', 'mcgi.m'] + [f for f in sorted(os.listdir(NATIVE)) if re.match(r'mcgi\w*\.h$', f) and f != 'mcgishafts.h'], {
        'ptgi_pipeline.txt': [os.path.join(SHADE, f) for f in pipeline_list()],
    }),
    'volumetric light': (['mcvl.m', 'mcgishafts.h'], {
        'vl.metal': [os.path.join(SHADE, f) for f in PRELUDE + ['vl.metal']],
    }),
}

MSL_TYPE = {'bool': 'Bool', 'float': 'Float', 'half': 'Half', 'int': 'Int', 'uint': 'UInt', 'short': 'Short', 'ushort': 'UShort',
            'char': 'Char', 'uchar': 'UChar', 'float2': 'Float2', 'float3': 'Float3', 'float4': 'Float4', 'int2': 'Int2', 'uint2': 'UInt2'}
C_TYPE = {'bool': 'Bool', 'float': 'Float', 'int': 'Int', 'int32_t': 'Int', 'uint32_t': 'UInt', 'unsigned': 'UInt', 'uint16_t': 'UShort',
          'int16_t': 'Short', 'uint8_t': 'UChar', 'int8_t': 'Char', '__fp16': 'Half', '_Float16': 'Half'}
fails = []


def rel(path):
    return os.path.relpath(path, ROOT)


def native_sets(files):
    """[(index, MTLDataType suffix, variable, where)] of every setConstantValue in files."""
    out = []
    texts = {f: csource.strip_comments(csource.read(os.path.join(NATIVE, f))) for f in files if os.path.exists(os.path.join(NATIVE, f))}
    names = csource.defines(texts.values())
    for f, text in texts.items():
        for m in re.finditer(r'setConstantValue:\s*&?\s*([\w.\->\[\]]+)\s+type:\s*MTLDataType(\w+)\s+atIndex:', text):
            var, typ = m.group(1), m.group(2)
            idx = text[m.end():csource.message_end(text, m.end())].strip()
            where = f'{f}:{csource.line_of(text, m.start())}'
            values = []
            v = csource.evaluate(idx, names)
            if v is not None:
                values = [v]
            else:
                a = re.match(r'(\w+)\s*\[\s*\w+\s*\]$', idx)  # NAME[i]: every entry of the array NAME[] = {...} in the file
                init = a and re.search(r'\b' + a.group(1) + r'\s*\[\s*\]\s*=\s*\{([^}]*)\}', text[:m.start()])
                if init:
                    values = [csource.evaluate(x, names) for x in init.group(1).split(',') if x.strip()]
                if not values or None in values:
                    fails.append(f'{where}: constant index "{idx}" is not a number, a #define or an entry of a constant array')
                    continue
            ctype = None
            decls = list(re.finditer(r'\b(' + '|'.join(C_TYPE) + r')\b[^;{}]*?[\s,*]' + re.escape(var) + r'\s*(?:=|,|;|\[)', text[:m.start()]))
            if decls and re.match(r'^\w+$', var):
                ctype = C_TYPE[decls[-1].group(1)]
            for v in values:
                out.append((v, typ, var, ctype, where))
    return out


def library(files):
    """(constants: {index: [(name, type suffix, where)]}, names: {name: [index]}, guarded names, attribute names, derived names)"""
    consts, names, guarded, attrs, derived = {}, {}, set(), [], set()
    texts = [(p, csource.strip_comments(csource.read(p))) for p in files if os.path.exists(p)]
    defs = csource.defines([t for _, t in texts])
    for p, text in texts:
        for m in re.finditer(r'\bconstant\s+(\w+)\s+(\w+)\s*\[\[\s*function_constant\s*\(\s*([^)]+?)\s*\)\s*\]\]', text):
            typ, name, idx = m.group(1), m.group(2), m.group(3)
            where = f'{rel(p)}:{csource.line_of(text, m.start())}'
            v = csource.evaluate(idx, defs)
            if v is None:
                fails.append(f'{where}: function constant {name}: index "{idx}" is not a number')
                continue
            consts.setdefault(v, []).append((name, MSL_TYPE.get(typ, typ), where))
            names.setdefault(name, set()).add(v)
        guarded |= set(re.findall(r'is_function_constant_defined\s*\(\s*(\w+)\s*\)', text))
        derived |= set(re.findall(r'\bconstant\s+\w+\s+(\w+)\s*=', text))
        for m in re.finditer(r'\[\[[^\]]*?\bfunction_constant\s*\(\s*([A-Za-z_]\w*)\s*\)', text):
            attrs.append((m.group(1), f'{rel(p)}:{csource.line_of(text, m.start())}'))
        derived |= set(re.findall(r'(?m)^[ \t]*#[ \t]*define[ \t]+(\w+)', text))
    return consts, names, guarded, attrs, derived


total_set = total_decl = 0
checked, skipped = [], []
for group, (setters, libs) in GROUPS.items():
    missing = [f for f in setters if not os.path.exists(os.path.join(NATIVE, f))]
    missing += [rel(p) for files in libs.values() for p in files if not os.path.exists(p)]
    sets = [] if missing else native_sets(list(dict.fromkeys(setters)))
    parsed = {} if missing else {lib: library(files) for lib, files in libs.items()}
    if not missing and not sets:
        missing = [f'any setConstantValue in {", ".join(setters)}']
    if not missing and not any(consts for consts, *_ in parsed.values()):
        missing = [f'any [[function_constant(N)]] in {", ".join(libs)}']
    if missing:
        skipped.append(group)
        print(f'SKIP function constants, {group}: not found: {", ".join(dict.fromkeys(missing))}; this group was not compared (update constants.py to the sources)')
        continue
    checked.append(group)
    total_set += len(sets)
    declared_any = set()
    for consts, *_ in parsed.values():
        declared_any |= set(consts)
    set_types = {}
    for idx, typ, var, ctype, where in sets:
        set_types.setdefault(idx, []).append((typ, where))
        if idx not in declared_any:
            fails.append(f'{where}: {group}: sets function constant {idx} ({var}), which no library of the group declares ({", ".join(libs)})')
        if ctype and ctype != typ:
            fails.append(f'{where}: {group}: constant {idx} is set as MTLDataType{typ} from {var}, a C {ctype.lower()}')
    for lib, (consts, names, guarded, attrs, derived) in parsed.items():
        total_decl += sum(len(v) for v in consts.values())
        for idx, decls in sorted(consts.items()):
            if len({d[0] for d in decls}) > 1:
                fails.append(f'{lib}: function constant {idx} is declared under more than one name: '
                             + ', '.join(f'{n} ({w})' for n, _, w in decls))
            for name, typ, where in decls:
                for st, sw in set_types.get(idx, []):
                    if st != typ:
                        fails.append(f'{sw}: {group}: constant {idx} is set as MTLDataType{st}, {where} declares {name} as {typ}')
                if name not in guarded and idx not in set_types:
                    fails.append(f'{where}: {lib}: {name} [[function_constant({idx})]] has no is_function_constant_defined guard '
                                 f'and no native file of the group ({group}) sets it')
        for name, idxs in sorted(names.items()):
            if len(idxs) > 1:
                fails.append(f'{lib}: function constant {name} is declared at more than one number: {sorted(idxs)}')
        known = set(names) | derived
        for name, where in attrs:
            if name not in known:
                fails.append(f'{where}: function_constant({name}) names no constant the library {lib} declares')
        if VERBOSE:
            for idx in sorted(set(consts) | {s[0] for s in sets}):
                d = ', '.join(f'{n} {t}' + ('' if n in guarded else ' (unguarded)') for n, t, _ in consts.get(idx, [])) or '-'
                s = ', '.join(sorted({w for t, w in set_types.get(idx, [])})) or '-'
                print(f'  {lib:20} {idx:3}  declared: {d:50}  set: {s}')

if fails:
    for f in fails:
        print('FAIL ' + f)
    print(f'FAIL function constants: {len(fails)} problem(s)')
    sys.exit(1)
if not checked:
    print('SKIP function constants: no group could be compared')
    sys.exit(0)
print(f'PASS function constants: {total_set} native settings and {total_decl} declarations in {len(checked)} groups '
      f'({", ".join(checked)}) agree on number, name and type; every unguarded constant is set'
      + (f' (skipped: {", ".join(skipped)})' if skipped else ''))
