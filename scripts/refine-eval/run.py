#!/usr/bin/env python3
"""Refine a case file through one model with the app's EXACT prompt.

The system prompt and the <transcript> wrapper are rebuilt from
Sources/HwhisperCore/OpenAICompatibleRefiner.swift on every run, so an
experiment always measures what the app ships (or a named variant of it).

usage:
  run.py <gemini|openai|anthropic> <model> <polish|structure> <cases.json> <out.json> [extra-json]

cases.json: [{"id": "...", "text": "..."}]   (real dictations: keep OUTSIDE the repo)
extra-json keys passed straight to the API body, plus:
  _system  path to a full replacement system prompt
  _suffix  path to text appended to the app prompt
  _pace    seconds between calls (default 1.0; Gemini free tier needs >= 4.3)

Gemini calls are counted per Pacific day in ~/.cache/hwhisper-eval/gemini-calls.json
and refused past 300/day (pitfall 32: the free tier is 500/day per model and is
the SAME key the user's app falls back to — evaluation must never starve it).
"""
import json, os, sys, time, datetime, urllib.request, urllib.error
from zoneinfo import ZoneInfo

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(ROOT, 'Sources/HwhisperCore/OpenAICompatibleRefiner.swift')
CRED = json.load(open(os.path.expanduser('~/Library/Application Support/Hwhisper/credentials.json')))
GEMINI_DAILY_CAP = 300
LEDGER = os.path.expanduser('~/.cache/hwhisper-eval/gemini-calls.json')


def swift_block(src, after):
    i = src.index(after); a = src.index('"""', i) + 3; b = src.index('"""', a)
    lines = src[a:b].strip('\n').split('\n')
    ind = min(len(l) - len(l.lstrip()) for l in lines if l.strip())
    return '\n'.join(l[ind:] for l in lines)


def gemini_budget(n_calls):
    day = datetime.datetime.now(ZoneInfo('America/Los_Angeles')).date().isoformat()
    os.makedirs(os.path.dirname(LEDGER), exist_ok=True)
    data = json.load(open(LEDGER)) if os.path.exists(LEDGER) else {}
    used = data.get(day, 0)
    if used + n_calls > GEMINI_DAILY_CAP:
        sys.exit(f"refused: {used} Gemini calls already today (Pacific {day}); +{n_calls} would pass the "
                 f"{GEMINI_DAILY_CAP}/day eval cap. Wait for the reset (17:00 KST, 16:00 in summer).")
    data[day] = used + n_calls
    json.dump(data, open(LEDGER, 'w'))


def main():
    provider, model, style, casefile, out = sys.argv[1:6]
    extra = json.loads(sys.argv[6]) if len(sys.argv) > 6 else {}
    pace = float(extra.pop('_pace', 1.0))
    sysfile = extra.pop('_system', '')
    suffix = extra.pop('_suffix', '')
    src = open(SRC).read()
    base = swift_block(src, 'var prompt =')
    struct = swift_block(src, 'if style == .structure {')
    wrap = swift_block(src, 'private static func wrapTranscript')
    if sysfile:
        system = open(sysfile).read()
    else:
        system = base + ('\n\n' + struct if style == 'structure' else '')
    if suffix:
        system += '\n\n' + open(suffix).read()
    cases = json.load(open(casefile))
    if provider == 'gemini':
        gemini_budget(len(cases))

    def call(text):
        user = wrap.replace('\\(text)', text)
        limit = min(8192, max(1024, len(text) * 6))
        if provider == 'anthropic':
            body = {'model': model, 'max_tokens': limit, 'system': system,
                    'messages': [{'role': 'user', 'content': user}], **extra}
            req = urllib.request.Request('https://api.anthropic.com/v1/messages', data=json.dumps(body).encode(),
                headers={'x-api-key': CRED['anthropic'], 'anthropic-version': '2023-06-01', 'content-type': 'application/json'})
            d = json.load(urllib.request.urlopen(req, timeout=120))
            txt = ''.join(b.get('text', '') for b in d['content'] if b['type'] == 'text').strip()
            return txt, d['usage']['input_tokens'], d['usage']['output_tokens']
        url = {'openai': 'https://api.openai.com/v1/chat/completions',
               'gemini': 'https://generativelanguage.googleapis.com/v1beta/openai/chat/completions'}[provider]
        body = {'model': model, 'messages': [{'role': 'system', 'content': system}, {'role': 'user', 'content': user}]}
        # OpenAI's current models reject max_tokens (pitfall 33).
        body['max_completion_tokens' if provider == 'openai' else 'max_tokens'] = limit
        body.update(extra)
        req = urllib.request.Request(url, data=json.dumps(body).encode(),
            headers={'Authorization': 'Bearer ' + CRED[provider], 'Content-Type': 'application/json'})
        d = json.load(urllib.request.urlopen(req, timeout=120))
        u = d.get('usage', {})
        return d['choices'][0]['message']['content'].strip(), u.get('prompt_tokens'), u.get('completion_tokens')

    results = []
    for c in cases:
        out_text = err = None; t = 0.0; tin = tout = None
        for back in (0, 10, 20):
            time.sleep(back + pace)
            t0 = time.time()
            try:
                out_text, tin, tout = call(c['text']); t = time.time() - t0; break
            except urllib.error.HTTPError as e:
                err = f"HTTP {e.code}"; t = time.time() - t0   # never echo the body (may contain the transcript)
            except Exception as e:
                err = type(e).__name__; t = time.time() - t0
        r = {'id': c['id'], 'output': out_text, 'seconds': round(t, 2)}
        r.update({'tin': tin, 'tout': tout} if out_text is not None else {'error': err})
        results.append(r)
        print(c['id'][:10], f"{t:.2f}s", 'ok' if out_text is not None else err, flush=True)
    json.dump(results, open(out, 'w'), ensure_ascii=False, indent=1)
    os.chmod(out, 0o600)


if __name__ == '__main__':
    main()
