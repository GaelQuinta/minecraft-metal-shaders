#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
"""Check that every label of the Path-traced lighting pages fits its button, in every language the menu ships.

  tools/shade/labelfit/check.py [--jar MINECRAFT_JAR] [--source ShadeGiOptions.java] [--all]

Widths come from the game's own default font, read from the Minecraft jar (assets/minecraft/font/include/default.json and
the bitmaps it names: each glyph's advance is its inked width scaled to the provider's height, plus one; a space is 4), the
way Font.width measures a string. A button's text is drawn with a 2-pixel margin on each side and scrolls when it is wider
(AbstractButton, AbstractSliderButton), so a label fits when its width is at most the button's width less 4: 146 for the
two-to-a-row options (150 wide), 306 for full-width rows (310). Section headers are bold (one pixel more per glyph) and must
fit the 310-pixel row. All of these are GUI pixels, so a label that fits does so at every GUI scale.

A label is "Caption: value" for the longest value of its option. Spanish is the option's own text; Chinese is the English
text through metal/src/main/resources/mcopt/shade/lang/zh_*.json (English where the table lacks it, as ShadeLang does).
Chinese glyphs come from the game's unifont, which is not in the jar: they are counted 9 pixels (the font's half-scale 16-pixel
glyphs plus one) and the full-width colon of the game's Chinese "%s：%s" likewise, an estimate. The "Force Unicode font"
accessibility option draws every text with unifont and is not checked. Exit 1 if any label does not fit.
"""
import argparse, importlib.util, json, pathlib, re, struct, sys, zipfile, zlib

ROOT = pathlib.Path(__file__).resolve().parents[3]
SHADE = ROOT / 'metal/src/main/java/mcopt/metal/shade'
LANG = ROOT / 'metal/src/main/resources/mcopt/shade/lang'
SMALL, BIG = 150 - 4, 310 - 4
CJK_ADVANCE = 9

spec = importlib.util.spec_from_file_location('langcheck', ROOT / 'tools/lang/check.py')
langcheck = importlib.util.module_from_spec(spec)
spec.loader.exec_module(langcheck)


def default_jar():
    version = re.search(r'^minecraft_version=(\S+)', (ROOT / 'gradle.properties').read_text(), re.M).group(1)
    return (pathlib.Path.home() / '.gradle/caches/fabric-loom/minecraftMaven/net/minecraft/minecraft-merged-deobf' / version
            / ('minecraft-merged-deobf-%s.jar' % version))


def png(data):
    """(width, height, alpha(x, y) > 0) of an 8-bit RGBA or a palette PNG."""
    assert data[:8] == b'\x89PNG\r\n\x1a\n'
    pos, idat, palette_alpha = 8, b'', None
    while pos < len(data):
        n, kind = struct.unpack('>I4s', data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + n]
        if kind == b'IHDR':
            w, h, depth, color = struct.unpack('>IIBB', body[:10])
        elif kind == b'tRNS':
            palette_alpha = body
        elif kind == b'IDAT':
            idat += body
        pos += 12 + n
    raw = zlib.decompress(idat)
    channels = {3: 1, 6: 4, 0: 1, 4: 2, 2: 3}[color]
    bpp = max(1, channels * depth // 8)
    stride = (w * channels * depth + 7) // 8
    rows, prev, i = [], bytearray(stride), 0
    for _ in range(h):
        f, line = raw[i], bytearray(raw[i + 1:i + 1 + stride])
        i += 1 + stride
        for x in range(stride):
            a = line[x - bpp] if x >= bpp else 0
            b = prev[x]
            c = prev[x - bpp] if x >= bpp else 0
            if f == 1: line[x] = (line[x] + a) & 255
            elif f == 2: line[x] = (line[x] + b) & 255
            elif f == 3: line[x] = (line[x] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append(line)
        prev = line

    def alpha(x, y):
        if color == 6:
            return rows[y][x * 4 + 3]
        if color == 3:
            bit = x * depth
            index = (rows[y][bit // 8] >> (8 - depth - bit % 8)) & ((1 << depth) - 1)
            return palette_alpha[index] if palette_alpha is not None and index < len(palette_alpha) else 255
        raise ValueError('unsupported PNG colour type %d' % color)
    return w, h, alpha


def font(jar):
    """Character -> advance in GUI pixels, from the jar's default font."""
    advances = {' ': 4, '‌': 0}
    with zipfile.ZipFile(jar) as z:
        for p in json.loads(z.read('assets/minecraft/font/include/default.json'))['providers']:
            if p['type'] != 'bitmap':
                continue
            ns, path = p['file'].split(':') if ':' in p['file'] else ('minecraft', p['file'])
            w, h, alpha = png(z.read('assets/%s/textures/%s' % (ns, path)))
            rows = p['chars']
            cw, ch = w // len(rows[0]), h // len(rows)
            scale = p.get('height', 8) / ch
            for r, line in enumerate(rows):
                for c, char in enumerate(line):
                    if char in ('\u0000', ' ') or char in advances:
                        continue
                    inked = 0
                    for x in range(cw - 1, -1, -1):
                        if any(alpha(c * cw + x, r * ch + y) for y in range(ch)):
                            inked = x + 1
                            break
                    advances[char] = int(0.5 + inked * scale) + 1
    return advances


def width(text, advances, bold=False):
    total = 0
    for ch in text:
        a = advances.get(ch)
        if a is None:
            a = CJK_ADVANCE if ord(ch) >= 0x2E80 else 6  # (unifont: not in the jar)
        total += a + (1 if bold else 0)
    return total


def options(path):
    """[(name, es caption, en caption, [(es value, en value)], kind)] of the ShadeOption fields in a source file."""
    src = path.read_text(encoding='utf-8')
    masked = langcheck.mask(src)
    out = []
    for m in re.finditer(r'static final ShadeOption (\w+) = (?:\w+\.)?(\w+)\(', masked):
        name, builder = m.group(1), m.group(2)
        a = [x.strip() for x in langcheck.args(src, masked, m.end() - 1)]
        es, en = langcheck.literal(a[1]), langcheck.literal(a[2])
        if es is None or en is None:
            continue  # (a part of a merged row, ShadeGiOptions.Merged: it carries its row's texts, which are checked with the row)

        def strings(expr):
            items = re.fullmatch(r'new\s+String\s*\[\s*\]\s*\{(.*)\}', expr, re.S)
            return [langcheck.literal(e.strip()) for e in langcheck.args('(' + items.group(1) + ')', langcheck.mask('(' + items.group(1) + ')'), 0)]
        if builder == 'toggle':
            values = [('No', 'Off'), ('Sí', 'On')]
        elif builder == 'choice':
            values = list(zip(strings(a[6]), strings(a[7])))
        elif builder in ('pct', 'pctInt', 'pctOf'):
            values = [('%d%%' % int(v), '%d%%' % int(v)) for v in (a[5], a[6])]
        elif builder == 'num':
            lo, hi, div = int(a[5]), int(a[6]), int(a[8])
            unit = langcheck.literal(a[9]) if a[9].startswith('"') else None
            values = []
            for p in range(lo, hi + 1):
                v = str(p) if div == 1 else ('%.1f' if div == 10 else '%.2f') % (p / div)
                values.append((v + (' bloques' if unit is None else unit), v + (' blocks' if unit is None else unit)))
        else:
            continue
        out.append((name, es, en, values, builder))
    return out


def headers(path):
    src = path.read_text(encoding='utf-8')
    return [(langcheck.literal(e), langcheck.literal(n)) for e, n in re.findall(r'\bh\(("(?:[^"\\]|\\.)*"),\s*("(?:[^"\\]|\\.)*")\)', src)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--jar', default=None)
    ap.add_argument('--source', default=str(SHADE / 'ShadeGiOptions.java'))
    ap.add_argument('--all', action='store_true', help='print every label, not only those that do not fit')
    args = ap.parse_args()
    jar = pathlib.Path(args.jar) if args.jar else default_jar()
    advances = font(jar)
    tables = {p.stem: json.loads(p.read_text(encoding='utf-8')) for p in sorted(LANG.glob('zh_*.json'))}

    def text(lang, es, en):
        return es if lang == 'es' else en if lang == 'en' else tables[lang].get(en, en)

    def colon(lang):
        return '：' if lang.startswith('zh') else ': '

    source = pathlib.Path(args.source)
    # (label, width allowed, bold) by language
    rows = []
    for name, es, en, values, builder in options(source):
        room = BIG if name == 'PATH_TRACING' else SMALL
        if name == 'LEVEL':
            continue  # (shown by ShadeGiPage's preset row, below)
        for lang in ['en', 'es'] + list(tables):
            label = max((text(lang, es, en) + colon(lang) + text(lang, ve, vn) for ve, vn in values), key=lambda s: width(s, advances))
            rows.append((lang, name, label, room, False))
    for es, en in headers(source):
        for lang in ['en', 'es'] + list(tables):
            rows.append((lang, 'header', text(lang, es, en), BIG, True))
    page = source.parent / 'ShadeGiPage.java'
    if page.exists() and source.name == 'ShadeGiOptions.java':
        level = next(o for o in options(source) if o[0] == 'LEVEL')
        preset = re.search(r'PRESET = choice\(.*?new String\[\] \{"performance".*?\},\s*(new String\[\] \{[^}]*\}),\s*(new String\[\] \{[^}]*\})',
                           (SHADE / 'ShadeOptions.java').read_text(encoding='utf-8'), re.S)
        names = list(zip(*[[langcheck.literal(x.strip()) for x in g[g.index('{') + 1:g.rindex('}')].split(',')] for g in preset.groups()]))
        same, none = level[3][0], level[3][5]
        for lang in ['en', 'es'] + list(tables):
            cap = text(lang, level[1], level[2]) + colon(lang)
            for ne, nn in names:
                n = text(lang, ne, nn)
                for label in (cap + text(lang, 'Personalizado', 'Custom') + ' (' + n + ')', cap + text(lang, *same) + ' (' + n + ')', cap + text(lang, *none)):
                    rows.append((lang, 'preset row', label, BIG, False))
            rows.append((lang, 'back to preset', text(lang, 'Volver al preset', 'Back to preset'), SMALL, False))
            rows.append((lang, 'advanced button', text(lang, 'Trazado avanzado', 'Advanced tracing') + '...', BIG, False))
    bad = 0
    seen = set()
    for lang, name, label, room, bold in rows:
        if (lang, label) in seen:
            continue
        seen.add((lang, label))
        w = width(label, advances, bold)
        over = w > room
        bad += over
        if over or args.all:
            print('%-6s %-4s %3d/%3d  %-18s %s' % (lang, 'OVER' if over else 'ok', w, room, name, label))
    print('%d labels checked, %d do not fit' % (len(seen), bad))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
