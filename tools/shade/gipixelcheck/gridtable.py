#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0. Dev tool, not part of the mod.
# Tables from gridscale.sh's output: per capture and configuration, the stage times (the median over runs of each run's
# median, from `replay ... stages` lines prefixed "TIMING ... cfg=[...]") and the `replay ... grid` measurements held and
# under the fake pan, against each reference.
#   python3 tools/shade/gipixelcheck/gridtable.py <log> [<log> ...]
import re
import statistics
import sys

sys.dont_write_bytecode = True

grid, timing, order = {}, {}, {}
for path in sys.argv[1:]:
    for line in open(path):
        if line.startswith('GRID '):
            f = dict(re.findall(r'(\w+)=(\S+)', line))
            name = f['grid'] + (' ' + f['filter'] if f['filter'] != 'compute' else '') + \
                (' up' + f['upscale'] if f['upscale'] != '0' else '') + (' energy' + f['energy'] if f.get('energy', '1') != '1' and f['filter'] == 'metalfx' else '') + \
                (' bounce' + f['bounce'] if f.get('bounce', '100') != '100' else '')
            if f.get('loop', '0') != '0':
                name += ' loop'
            mode = 'pan' if f['pan'] != '0' else 'held'
            # (one run prints a line per reference in GI_GRID_REFERENCE's order; references may share a file name)
            key = (f['capture'], name, mode, f['reference'])
            order[key] = order.get(key, 0) + 1
            ref = f"{f['reference']} #{order[key]}"
            grid.setdefault((f['capture'], ref), {}).setdefault(name, {})[mode] = f
        elif line.startswith('TIMING '):
            cap = re.search(r'capture=(\S+)', line).group(1)
            cfg = dict(re.findall(r'(GI_\w+)=(\S+)', re.search(r'cfg=\[([^\]]*)\]', line).group(1)))
            name = cfg.get('GI_GRID', '') + (' ' + cfg['GI_FILTER'] if 'GI_FILTER' in cfg else '') + \
                (' up' + cfg['GI_METALFX_UPSCALE'] if 'GI_METALFX_UPSCALE' in cfg else '') + \
                (' bounce' + cfg['GI_BOUNCE_SCALE'] if cfg.get('GI_BOUNCE_SCALE', '100') != '100' else '')
            stages = dict((k, float(v)) for k, v in re.findall(r' (\w+) ([\d.]+) \[', line))
            others = re.search(r'others=\[([^\]]*)\]', line).group(1).strip()
            if stages:
                timing.setdefault(cap, {}).setdefault(name, []).append((stages, others))

for cap in sorted(timing):
    print(f'\n### {cap}: stage medians, ms (median over runs)\n')
    print('| config | runs | trace | denoise | compose | sum | GI total | runs with others on the GPU |')
    print('| --- | --- | --- | --- | --- | --- | --- | --- |')
    for name, runs in timing[cap].items():
        med = {k: statistics.median(r[0].get(k, 0) for r in runs) for k in ('trace', 'denoise', 'compose', 'GI')}
        s = statistics.median(r[0]['trace'] + r[0]['denoise'] + r[0]['compose'] for r in runs)
        busy = sum(1 for r in runs if r[1])
        print(f"| {name} | {len(runs)} | {med['trace']:.2f} | {med['denoise']:.2f} | {med['compose']:.2f} | {s:.2f} | {med['GI']:.2f} | {busy} |")

for (cap, ref), rows in sorted(grid.items()):
    print(f'\n### {cap} against {ref}\n')
    print('| config | trace | error | edge | geo | light | mean err | bias | dark | flicker | specks | sharp | pan error | pan edge | pan flicker | pan specks |')
    print('| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |')
    for name, r in rows.items():
        h, p = r.get('held', {}), r.get('pan', {})
        g = lambda d, k: d.get(k, '-')
        print(f"| {name} | {g(h, 'trace')} m{g(h, 'method')} | {g(h, 'error')} | {g(h, 'edge')} | {g(h, 'geo')} | {g(h, 'light')} | "
              f"{g(h, 'mean_error')} | {g(h, 'bias')} | {g(h, 'dark')} | {g(h, 'flicker')} | {g(h, 'specks')} | {g(h, 'sharp')} | "
              f"{g(p, 'error')} | {g(p, 'edge')} | {g(p, 'flicker')} | {g(p, 'specks')} |")
