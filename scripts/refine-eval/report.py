#!/usr/bin/env python3
"""Summarize refinement runs: automatic metrics per system, and (optionally)
two blind-judge files side by side.

usage:
  report.py metrics <cases.json> name=outputs.json ...
  report.py judges  <cases.json> <judgeA.json> <judgeB.json>

Metrics are coarse screens, not verdicts: "음/어/뭐" also matches meaningful
uses ("누가 뭐 있고"), and length ratio can't tell trimmed fillers from lost
content. Read the outputs — and translate the scores into what the user will
see ("punctuation only, no paragraphs") before recommending a model (pitfall 36).
"""
import collections, json, re, statistics as st, sys

STRICT = re.compile(r'(?<![가-힣])(음|어|뭐)(?![가-힣])')
COARSE = re.compile(r'(?<![가-힣])(음|어|그|뭐|좀|막|약간|되게|이제|그러니까|한)(?![가-힣])')
DA = re.compile(r'(?<!습니)(?<!입니)(?<!합니)(?<!됩니)다(?=[.!]\s|[.!]$|\.\n)')
YO = re.compile(r'요(?=[.?!\s]|$)')


def bucket(n):
    return '<60' if n < 60 else '60-199' if n < 200 else '200-499' if n < 500 else '500-999' if n < 1000 else '1000+'


def metrics(cases, systems):
    print(f"{'system':<22}{'n':>4}{'fail':>5}{'same':>5}{'음어뭐':>7}{'필러류':>7}{'len':>6}{'요Δ':>5}{'다+':>5}  latency p50/p95/max")
    for name, f in systems.items():
        n = fail = same = yo = da = 0; s0 = s1 = c0 = c1 = 0; lens = []; secs = []
        for r in json.load(open(f)):
            raw = cases[r['id']]; o = r.get('output'); n += 1
            if not o: fail += 1; continue
            secs.append(r.get('seconds') or 0)
            same += o.strip() == raw.strip()
            s0 += len(STRICT.findall(raw)); s1 += len(STRICT.findall(o))
            c0 += len(COARSE.findall(raw)); c1 += len(COARSE.findall(o))
            yo += len(YO.findall(raw)) != len(YO.findall(o))
            da += len(DA.findall(o)) > len(DA.findall(raw))
            lens.append(len(o) / len(raw))
        lens.sort(); secs.sort()
        lat = f"{secs[len(secs)//2]:.1f}/{secs[max(0, int(len(secs)*.95)-1)]:.1f}/{secs[-1]:.1f}s" if secs else '-'
        print(f"{name:<22}{n:>4}{fail:>5}{same:>5}{100*s1/max(s0,1):>6.0f}%{100*c1/max(c0,1):>6.0f}%"
              f"{(lens[len(lens)//2] if lens else 0):>6.2f}{yo:>5}{da:>5}  {lat}")


def judges(cases, fa, fb):
    J = [json.load(open(fa)), json.load(open(fb))]
    names = sorted({m for r in J[0]['results'] for m in r['scores']})
    for d in J:
        print(f"\n### judge {d['judge']} (tokens {d['tin']:,}/{d['tout']:,})")
        agg = collections.defaultdict(lambda: collections.defaultdict(list)); iss = collections.defaultdict(collections.Counter)
        byb = collections.defaultdict(lambda: collections.defaultdict(list))
        for r in d['results']:
            for m, s in r['scores'].items():
                for k in ('meaning', 'tone', 'cleanup', 'structure'): agg[m][k].append(s.get(k, 0))
                byb[m][bucket(len(cases[r['id']]))].append(s.get('meaning', 0))
                for i in s.get('issues', []): iss[m][i] += 1
        for m in names:
            a = agg[m]; n = len(a['meaning']); low = sum(1 for x in a['meaning'] if x <= 3)
            print(f"{m:<20}{n:>4} meaning {st.mean(a['meaning']):.2f} tone {st.mean(a['tone']):.2f} "
                  f"cleanup {st.mean(a['cleanup']):.2f} structure {st.mean(a['structure']):.2f} ≤3 {100*low/n:.0f}%  "
                  f"{dict(iss[m].most_common(4))}")
            print(f"{'':<24}meaning by length {{{', '.join(f'{b}:{st.mean(v):.2f}' for b, v in sorted(byb[m].items()))}}}")
    other = {r['id']: r['scores'] for r in J[1]['results']}
    pairs = []; both = collections.Counter()
    for r in J[0]['results']:
        for m, s in r['scores'].items():
            t = other.get(r['id'], {}).get(m)
            if t:
                pairs.append((s.get('meaning', 0), t.get('meaning', 0)))
                if s.get('meaning', 5) <= 3 and t.get('meaning', 5) <= 3: both[m] += 1
    within = sum(1 for x, y in pairs if abs(x - y) <= 1)
    print(f"\nboth judges meaning ≤3: {dict(both)}   agreement ±1: {100*within/max(1,len(pairs)):.0f}% (n={len(pairs)})")


if __name__ == '__main__':
    mode, casefile = sys.argv[1], sys.argv[2]
    cases = {c['id']: c['text'] for c in json.load(open(casefile))}
    if mode == 'metrics':
        metrics(cases, dict(a.split('=', 1) for a in sys.argv[3:]))
    else:
        judges(cases, sys.argv[3], sys.argv[4])
