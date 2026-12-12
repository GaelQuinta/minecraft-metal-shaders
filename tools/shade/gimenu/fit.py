#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
"""Measure the labels GiMenuCheck wrote ("lang TAB room TAB bold TAB name TAB label" a line) with the game's font, through
tools/shade/labelfit/check.py's widths, and print those that do not fit. Exit 1 if any does not.
  tools/shade/gimenu/fit.py LABELS [MINECRAFT_JAR]"""
import importlib.util, pathlib, sys

ROOT = pathlib.Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('labelfit', ROOT / 'tools/shade/labelfit/check.py')
labelfit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(labelfit)

advances = labelfit.font(pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else labelfit.default_jar())
seen, over, widest = set(), [], {}
for line in pathlib.Path(sys.argv[1]).read_text(encoding='utf-8').splitlines():
    lang, room, bold, name, label = line.split('\t')
    if (lang, label) in seen:
        continue
    seen.add((lang, label))
    w = labelfit.width(label, advances, bold == '1')
    if w > int(room):
        over.append('%-6s %3d/%3s  %s' % (lang, w, room, label))
    if int(room) == labelfit.SMALL and w > widest.get(lang, (0, ''))[0]:
        widest[lang] = (w, label)
for o in over:
    print('     OVER ' + o)
for lang, (w, label) in widest.items():
    print('     widest half-row label (%s): %d/%d px  %s' % (lang, w, labelfit.SMALL, label))
print(('PASS' if not over else 'FAIL') + ' labels: %d labels in %d languages fit their buttons%s'
      % (len(seen), len({s[0] for s in seen}), '' if not over else ' but %d' % len(over)))
sys.exit(1 if over else 0)
