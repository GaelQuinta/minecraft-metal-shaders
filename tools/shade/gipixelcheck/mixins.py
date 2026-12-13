#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
# The path-traced GI mixins' targets exist in the game jar the build compiles against: a renamed or re-typed method in a new
# Minecraft release otherwise shows only when the game starts (or, for a mixin marked optional, never).
#   python3 tools/shade/gipixelcheck/mixins.py <repository root> [-v]
# For every mixin in metal/src/main/java/mcopt/metal/mixin/ptgi, read as text, and the classes javap lists from the jar:
#   - each @Mixin target class exists;
#   - each method an injector names (@Inject, @Redirect, @Modify*, @WrapOperation) exists in it; for @Inject the
#     handler's parameters before its CallbackInfo give the target's parameter types, which must match one overload;
#   - each @At target "Lowner;name(descriptor)" exists with that exact descriptor;
#   - each @Accessor and @Shadow field, and each @Invoker method, exists.
# The jar: GI_MINECRAFT_JAR, else Loom's merged jar for minecraft_version (gradle.properties) in the Gradle user home
# (GRADLE_USER_HOME or ~/.gradle). Without the jar or a javap (JAVA_HOME, else PATH) the check prints SKIP and exits 0:
# run a Gradle build once to fill Loom's cache.
import glob
import os
import re
import shutil
import subprocess
import sys

ROOT = sys.argv[1] if len(sys.argv) > 1 else '.'
VERBOSE = '-v' in sys.argv[2:]
MIXINS = os.path.join(ROOT, 'metal/src/main/java/mcopt/metal/mixin/ptgi')
PRIM = {'void': 'V', 'boolean': 'Z', 'byte': 'B', 'char': 'C', 'short': 'S', 'int': 'I', 'long': 'J', 'float': 'F', 'double': 'D'}
INJECTORS = r'Inject|Redirect|ModifyArg|ModifyArgs|ModifyVariable|ModifyConstant|ModifyExpressionValue|ModifyReturnValue|WrapOperation|WrapWithCondition'


def skip(why):
    print(f'SKIP mixin targets: {why}')
    sys.exit(0)


def find_jar():
    if os.environ.get('GI_MINECRAFT_JAR'):
        return os.environ['GI_MINECRAFT_JAR']
    props = open(os.path.join(ROOT, 'gradle.properties')).read()
    m = re.search(r'(?m)^minecraft_version\s*=\s*(\S+)', props)
    if not m:
        return None
    ver = m.group(1)
    home = os.environ.get('GRADLE_USER_HOME') or os.path.join(os.path.expanduser('~'), '.gradle')
    for pattern in (f'caches/fabric-loom/minecraftMaven/net/minecraft/minecraft-merged-deobf/{ver}/minecraft-merged-deobf-{ver}.jar',
                    f'caches/fabric-loom/minecraftMaven/net/minecraft/minecraft-merged*/{ver}*/minecraft-merged*-{ver}*.jar',
                    f'caches/fabric-loom/{ver}/minecraft-merged.jar'):
        hits = sorted(glob.glob(os.path.join(home, pattern)))
        if hits:
            return hits[0]
    return None


jar = find_jar()
if not jar or not os.path.exists(jar):
    skip('no Minecraft jar found (set GI_MINECRAFT_JAR, or build once so Loom caches it)')
javap = os.path.join(os.environ['JAVA_HOME'], 'bin', 'javap') if os.environ.get('JAVA_HOME') else shutil.which('javap')
if not javap or subprocess.run([javap, '-version'], capture_output=True).returncode != 0:
    skip('no working javap (set JAVA_HOME)')


def strip(text):
    text = re.sub(r'/\*.*?\*/', lambda m: re.sub(r'[^\n]', ' ', m.group(0)), text, flags=re.S)
    return re.sub(r'//[^\n]*', '', text)


def descriptor(typ, imports, pkg):
    """The JVM descriptor of a Java source type, or None when it cannot be resolved from the imports."""
    typ = re.sub(r'<.*>', '', typ).replace('final ', '').replace('...', '[]').strip()
    dims = typ.count('[]')
    base = typ.replace('[]', '').strip()
    if base in PRIM:
        return '[' * dims + PRIM[base]
    head, _, rest = base.partition('.')
    if head in imports:
        fq = imports[head] + ('$' + rest.replace('.', '$') if rest else '')
    elif '.' in base and base[0].islower():
        fq = base
    elif base in ('String', 'Object', 'Integer', 'Float', 'Long', 'Boolean', 'Double', 'Class', 'Runnable'):
        fq = 'java.lang.' + base
    else:
        return None
    return '[' * dims + 'L' + fq.replace('.', '/') + ';'


def params(sig):
    out, depth, cur = [], 0, ''
    for c in sig:
        if c == '<':
            depth += 1
        elif c == '>':
            depth -= 1
        if c == ',' and depth == 0:
            out.append(cur)
            cur = ''
        else:
            cur += c
    if cur.strip():
        out.append(cur)
    types = []
    for p in out:
        p = re.sub(r'@\w+(\([^)]*\))?\s*', '', p).strip()
        types.append(p.rsplit(None, 1)[0] if ' ' in p else p)
    return types


# ---- read the mixins ----
checks = []   # (mixin file, line, kind, class, name, descriptor or None)
classes = set()
for name in sorted(os.listdir(MIXINS)):
    if not name.endswith('.java'):
        continue
    text = strip(open(os.path.join(MIXINS, name), encoding='utf-8').read())
    m = re.search(r'@Mixin\s*\(([^)]*)\)', text)
    if not m:
        continue
    imports = {i.rsplit('.', 1)[1]: i for i in re.findall(r'(?m)^import\s+([\w.]+)\s*;', text)}
    pkg = re.search(r'(?m)^package\s+([\w.]+)', text).group(1)
    targets = [descriptor(t, imports, pkg) for t in re.findall(r'(\w[\w.]*)\.class', m.group(1))]
    targets += ['L' + t.replace('.', '/') + ';' for t in re.findall(r'"([\w.$]+)"', m.group(1))]
    line = text.count('\n', 0, m.start()) + 1
    if None in targets or not targets:
        checks.append((name, line, 'unresolved', m.group(1), '', None))
        continue
    owners = [t[1:-1] for t in targets]
    for o in owners:
        checks.append((name, line, 'class', o, '', None))
    for a in re.finditer(r'@(' + INJECTORS + r')\s*\(', text):
        # the annotation's text up to the handler's parameter list
        depth, j = 0, a.end() - 1
        while j < len(text):
            depth += {'(': 1, ')': -1}.get(text[j], 0)
            if depth == 0:
                break
            j += 1
        ann = text[a.end():j]
        hl = re.search(r'\b\w+\s*\(([^)]*)\)\s*(?:throws[^{]*)?\{', text[j:])
        handler = params(hl.group(1)) if hl else []
        aline = text.count('\n', 0, a.start()) + 1
        for meth in re.findall(r'method\s*=\s*(?:\{\s*)?"([^"]+)"', ann):
            mname, _, mdesc = meth.partition('(')
            desc = '(' + mdesc if mdesc else None
            if desc is None and a.group(1) == 'Inject':
                cut = [i for i, t in enumerate(handler) if t.startswith('CallbackInfo')]
                if cut and cut[0] > 0:  # a handler with only its CallbackInfo may leave the target's parameters out
                    ds = [descriptor(t, imports, pkg) for t in handler[:cut[0]]]
                    desc = '(' + ''.join(ds) + ')' if None not in ds else None
            for o in owners:
                checks.append((name, aline, 'method', o, mname, desc))
        for t in re.findall(r'target\s*=\s*"L([\w/$]+);([\w<>$]+)(\([^"]*)"', ann):
            checks.append((name, aline, 'exact', t[0], t[1], t[2]))
            classes.add(t[0])
    for a in re.finditer(r'@(Accessor|Invoker)\s*\(\s*(?:value\s*=\s*)?"([^"]+)"', text):
        for o in owners:
            checks.append((name, text.count('\n', 0, a.start()) + 1, 'field' if a.group(1) == 'Accessor' else 'method', o, a.group(2), None))
    for a in re.finditer(r'@Shadow\b(?:\s*@\w+)*\s+(?:(?:public|private|protected|static|final|abstract)\s+)*([\w.<>\[\], ]+?)\s+(\w+)\s*([;(=])', text):
        for o in owners:
            checks.append((name, text.count('\n', 0, a.start()) + 1, 'field' if a.group(3) != '(' else 'method', o, a.group(2), None))
    classes.update(owners)

# ---- the jar's members ----
listing = subprocess.run([javap, '-p', '-s', '-cp', jar] + sorted(c.replace('/', '.') for c in classes), capture_output=True, text=True)
members, current = {}, None
for line in listing.stdout.splitlines():
    m = re.match(r'(?:.*\s)?(?:class|interface|enum|record)\s+([\w.$]+)', line)
    if m and line.rstrip().endswith('{'):
        current = m.group(1).replace('.', '/')
        members[current] = []
        continue
    d = re.match(r'\s+descriptor:\s*(\S+)', line)
    if d and current and members[current]:
        members[current][-1][1] = d.group(1)
        continue
    mm = re.match(r'\s+(?:[\w.<>\[\]$?, ]+\s)?([\w.$<>]+)\s*(\(|;)', line) if current else None
    if mm:
        n = mm.group(1)
        if mm.group(2) == '(' and n.replace('/', '.') == current.replace('/', '.'):
            n = '<init>'  # javap names a constructor by its class
        n = n.split('.')[-1]
        members[current].append([n, None, mm.group(2) == '('])

fails, passed = [], 0
for f, line, kind, cls, name, desc in checks:
    where = f'{f}:{line}'
    if kind == 'unresolved':
        fails.append(f'{where}: cannot resolve the @Mixin target {cls} from the imports')
        continue
    if cls not in members:
        fails.append(f'{where}: class {cls.replace("/", ".")} is not in {os.path.basename(jar)}')
        continue
    ms = members[cls]
    if kind == 'class':
        passed += 1
        continue
    if kind == 'field':
        ok = any(n == name and not is_m for n, _, is_m in ms)
    else:
        cands = [d for n, d, is_m in ms if n == name and is_m]
        if not cands:
            fails.append(f'{where}: {cls.replace("/", ".")} has no method {name}')
            continue
        ok = desc is None or any(d and (d == desc or (kind == 'method' and d.startswith(desc.rstrip(')') + ')'))) for d in cands)
        if not ok:
            fails.append(f'{where}: {cls.replace("/", ".")}.{name} has no overload {desc}; the jar has {", ".join(str(d) for d in cands)}')
            continue
    if not ok:
        fails.append(f'{where}: {cls.replace("/", ".")} has no field {name}')
        continue
    passed += 1
    if VERBOSE:
        print(f'  ok {where}: {kind} {cls}.{name} {desc or ""}')
if listing.returncode != 0 and not fails:
    fails.append('javap: ' + listing.stderr.strip()[-500:])
if fails:
    for x in fails:
        print('FAIL ' + x)
    print(f'FAIL mixin targets: {len(fails)} problem(s) against {os.path.basename(jar)}')
    sys.exit(1)
print(f'PASS mixin targets: {passed} classes, methods, descriptors and fields named by the GI mixins exist in {os.path.basename(jar)}')
