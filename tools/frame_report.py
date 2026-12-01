#!/usr/bin/env python3
"""Performance report of one nxnative run, from the files the profiling preset (profiles/env-profiler.txt) writes.

Inputs (any may be missing):
  frames.tsv   DM_NVN_TSV rows "frame<TAB>@metric<TAB>value": @t_s, @frame_ms, @presented_ms (-1 = dropped), @gpu_ms, @sub_cpu_ms, @draws
  memstat.tsv  DM_MEMSTAT: a header line, then one line per second
  log.txt      the host log (Documents/log.txt): [RED] lines, long frames, pipeline waits, hitch dumps, thermal lines

Frame-rate figures (window [--from, --from + --secs), whole run by default):
  average fps   frames / elapsed time of the window
  1% low        1000 / mean of the slowest 1% of frame times (0.1% low likewise); at least one frame
  pN            nearest-rank percentiles of frame, on-screen, GPU and submit CPU times (ms)
Usage: frame_report.py [--dir D | --frames F --memstat M --log L] [--from S] [--secs S] [--target FPS] [--json OUT]
"""
import argparse, json, math, re, statistics, sys
from collections import Counter
from pathlib import Path


def pct(xs, p):
    if not xs: return None
    s = sorted(xs); return s[min(len(s) - 1, max(0, math.ceil(p / 100 * len(s)) - 1))]


def low_fps(frame_ms, frac):
    if not frame_ms: return None
    worst = sorted(frame_ms, reverse=True)[:max(1, int(len(frame_ms) * frac))]
    return 1000.0 / statistics.fmean(worst)


def read_frames(path, t0, t1):
    rows = {}
    with open(path, encoding='utf-8', errors='replace') as fh:
        for ln in fh:
            c = ln.rstrip('\n').split('\t')
            if len(c) != 3 or not c[1].startswith('@'): continue
            try: rows.setdefault(int(c[0]), {})[c[1]] = float(c[2])
            except ValueError: continue
    sel = [r for _, r in sorted(rows.items()) if '@t_s' in r and t0 <= r['@t_s'] < t1]
    return sel


def frame_section(sel, target):
    ft = [r['@frame_ms'] for r in sel if r.get('@frame_ms', 0) > 0]
    shown = [r['@presented_ms'] for r in sel if r.get('@presented_ms', 0) > 0]
    gpu = [r['@gpu_ms'] for r in sel if r.get('@gpu_ms', -1) >= 0]
    cpu = [r['@sub_cpu_ms'] for r in sel if r.get('@sub_cpu_ms', -1) >= 0]
    dropped = sum(1 for r in sel if r.get('@presented_ms') == -1)
    ts = [r['@t_s'] for r in sel]
    span = (max(ts) - min(ts)) if len(ts) > 1 else 0
    budget = 1000.0 / target
    out = {'frames': len(sel), 'seconds': round(span, 2),
           'fps_avg': round((len(sel) - 1) / span, 2) if span > 0 else None,
           'fps_1pct_low': round(low_fps(ft, 0.01), 2) if ft else None,
           'fps_0_1pct_low': round(low_fps(ft, 0.001), 2) if ft else None,
           'dropped': dropped,
           'over_budget_1_5x': sum(1 for x in ft if x > budget * 1.5),
           'target_fps': target}
    for name, xs in (('frame_ms', ft), ('shown_ms', shown), ('gpu_ms', gpu), ('sub_cpu_ms', cpu)):
        for p in (50, 95, 99, 99.9): out[f'{name}_p{p}'] = round(pct(xs, p), 2) if xs else None
        out[f'{name}_max'] = round(max(xs), 2) if xs else None
    # Where the time goes: a frame bound by the GPU has GPU time near its frame time; one bound by the CPU side does not
    if ft and gpu:
        g50, f50 = pct(gpu, 50), pct(ft, 50)
        out['bound'] = 'gpu' if g50 >= 0.85 * f50 else ('cpu/sync' if f50 > budget * 1.05 else 'neither (at target)')
    return out


def memstat_section(path):
    lines = [l.rstrip('\n') for l in open(path, encoding='utf-8', errors='replace') if l.strip() and not l.startswith('#')]
    if len(lines) < 2: return {}
    head = lines[0].split('\t'); peak = {}
    for ln in lines[1:]:
        for k, v in zip(head, ln.split('\t')):
            try: x = float(v)
            except ValueError: continue
            if k not in peak or x > peak[k]: peak[k] = x
    keep = {k: v for k, v in peak.items() if re.search(r'foot|phys|metal|gpu|resident|wired|guest|avail|charged', k, re.I)}
    return {'seconds': len(lines) - 1, 'peaks': keep or peak}


RED = re.compile(r'\[RED\]\s*(.*)')
def norm(msg):   # group messages that differ only by numbers or addresses
    return re.sub(r'0x[0-9a-fA-F]+|\b\d+(\.\d+)?\b', '#', msg)[:160]


def log_section(path):
    txt = open(path, encoding='utf-8', errors='replace').read().splitlines()
    red = Counter(norm(m.group(1)) for l in txt if (m := RED.search(l)))
    cat = {
        'unimplemented': sum(n for k, n in red.items() if re.search(r'unimpl|not implemented|unknown (command|service|svc)|stub', k, re.I)),
        'long_frames': sum(1 for l in txt if re.search(r'long frame|longframe', l, re.I)),
        'pso_waits': sum(1 for l in txt if re.search(r'pso.*wait|waited .* for its pipeline', l, re.I)),
        'hitch_dumps': sum(1 for l in txt if re.search(r'hitch', l, re.I)),
        'thermal_lines': sum(1 for l in txt if re.search(r'thermal', l, re.I)),
        'shader_compiles': sum(1 for l in txt if re.search(r'compil(ed|ing) .*(pipeline|shader)|pipeline build', l, re.I)),
    }
    return {'lines': len(txt), 'red_total': sum(red.values()), 'red_top': red.most_common(15), **cat}


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--dir', type=Path, help='folder holding frames.tsv, memstat.tsv and log.txt')
    ap.add_argument('--frames', type=Path); ap.add_argument('--memstat', type=Path); ap.add_argument('--log', type=Path)
    ap.add_argument('--from', dest='t0', type=float, default=0.0); ap.add_argument('--secs', type=float, default=float('inf'))
    ap.add_argument('--target', type=float, default=60.0); ap.add_argument('--json', type=Path)
    a = ap.parse_args(argv)
    if a.dir:
        a.frames = a.frames or a.dir / 'frames.tsv'; a.memstat = a.memstat or a.dir / 'memstat.tsv'; a.log = a.log or a.dir / 'log.txt'
    rep = {}
    if a.frames and a.frames.is_file(): rep['frames'] = frame_section(read_frames(a.frames, a.t0, a.t0 + a.secs), a.target)
    if a.memstat and a.memstat.is_file(): rep['memory'] = memstat_section(a.memstat)
    if a.log and a.log.is_file(): rep['log'] = log_section(a.log)
    if not rep: sys.exit('no input found (frames.tsv, memstat.tsv or log.txt)')
    if a.json: a.json.write_text(json.dumps(rep, indent=1))
    f = rep.get('frames')
    if f:
        print(f"frames {f['frames']} in {f['seconds']} s: avg {f['fps_avg']} fps, 1% low {f['fps_1pct_low']}, 0.1% low {f['fps_0_1pct_low']}, dropped {f['dropped']}, bound: {f.get('bound')}")
        for n in ('frame_ms', 'shown_ms', 'gpu_ms', 'sub_cpu_ms'):
            print(f"  {n:11} p50 {f[n + '_p50']}  p95 {f[n + '_p95']}  p99 {f[n + '_p99']}  p99.9 {f[n + '_p99.9']}  max {f[n + '_max']}")
    m = rep.get('memory')
    if m: print(f"memory over {m['seconds']} s, peaks: " + ', '.join(f'{k}={v:g}' for k, v in m['peaks'].items()))
    lg = rep.get('log')
    if lg:
        print(f"log {lg['lines']} lines: [RED] {lg['red_total']} (unimplemented {lg['unimplemented']}), long frames {lg['long_frames']}, "
              f"pipeline waits {lg['pso_waits']}, hitch dumps {lg['hitch_dumps']}, thermal {lg['thermal_lines']}")
        for k, n in lg['red_top']: print(f'  {n:5}  {k}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
