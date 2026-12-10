#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0. Dev tool, not part of the mod.
# Which commits changed what path-traced GI compiles in the shared shaders (docs/dev/PTGI_ISOLATION.md), for review once GI is
# part of main and other commits edit the same files:
#   python3 tools/shade/gioffcheck/fences.py <repository> <since> [<until>]     (run.sh calls it with GIOFF_SINCE)
# For each first-parent commit in since..until and each shared shader it changes (a file with an MCOPT_GI fence that is not
# ptgi_*), compares the parent's file and the commit's in two ways:
#   off: the text without the fences (unifdef -UMCOPT_GI): what the renderer compiles without path tracing;
#   GI:  the lines in which the text with MCOPT_GI defined differs from the text without it: the fences' lines, and the
#        originals that a fence's #else keeps. A change here changes the GI variant other than the off text does.
# Prints one line per commit and file, "off", "GI" or "off+GI", and under -v the GI lines that changed. "off" alone is an
# edit GI's variant shares as written. "GI" means the commit edited inside a fence, or edited an original whose GI copy kept
# the old line: read it. Exit status 0 either way: this is a list for review, not a check.
import difflib
import subprocess
import sys

repo, since = sys.argv[1], sys.argv[2]
until = sys.argv[3] if len(sys.argv) > 3 and not sys.argv[3].startswith('-') else 'HEAD'
verbose = '-v' in sys.argv
SHADE = 'metal/src/main/resources/mcopt/shade/'
OFF = ['-UMCOPT_GI', '-USO_GI_RECEIVER', '-UMCOPT_GI_ENTITY']
ON = ['-DMCOPT_GI']


def git(*args):
    return subprocess.run(['git', '-C', repo, *args], capture_output=True, text=True).stdout


def show(commit, path):
    r = subprocess.run(['git', '-C', repo, 'show', f'{commit}:{path}'], capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None


def unifdef(text, flags):
    return subprocess.run(['unifdef', *flags], input=text, capture_output=True, text=True).stdout


def gi_lines(text):
    off, on = unifdef(text, OFF).splitlines(), unifdef(text, ON).splitlines()
    return [l for l in difflib.unified_diff(off, on, lineterm='', n=0) if l[:1] in '+-' and not l.startswith(('+++', '---'))]


for commit in git('rev-list', '--reverse', '--first-parent', f'{since}..{until}').split():
    rows = []
    for path in git('diff', '--name-only', f'{commit}^1', commit, '--', SHADE).split():
        if not path.endswith('.metal') or '/ptgi' in path:
            continue
        before, after = show(f'{commit}^1', path), show(commit, path)
        if before is None or after is None or ('MCOPT_GI' not in before and 'MCOPT_GI' not in after):
            continue
        off = unifdef(before, OFF) != unifdef(after, OFF)
        a, b = gi_lines(before), gi_lines(after)
        tag = 'off+GI' if off and a != b else 'off' if off else 'GI' if a != b else ''
        if not tag:
            continue
        rows.append(f'  {tag:6} {path}')
        if verbose and a != b:
            rows += ['      ' + l[:160] for l in difflib.unified_diff(a, b, lineterm='', n=0)
                     if l[:1] in '+-' and not l.startswith(('+++', '---'))]
    if rows:
        print('REVIEW ' + git('log', '-1', '--format=%h %s', commit).strip()[:100] if any('GI ' in r for r in rows)
              else 'NOTE   ' + git('log', '-1', '--format=%h %s', commit).strip()[:100])
        print('\n'.join(rows))
