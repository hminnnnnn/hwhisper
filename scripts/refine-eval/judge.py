#!/usr/bin/env python3
"""Blind comparative judging of refinement outputs.

For each case the judge sees the raw transcript and every system's output
under shuffled numeric labels (no model names) and scores each 1-5 on
meaning / tone / cleanup / structure, plus issue tags. Run it with two judges
from different vendors (e.g. anthropic claude-sonnet-5-5 and openai
gpt-6.1-sol) and compare — on 2026-12-03 they agreed within ±1 on 89-97% of
meaning scores, but split on gpt-6.1-terra, so read the disputed cases.

usage: judge.py <anthropic|openai> <judge-model> <cases.json> <out.json> name=outputs.json ...
"""
import json, os, random, re, sys, time, urllib.request

CRED = json.load(open(os.path.expanduser('~/Library/Application Support/Hwhisper/credentials.json')))

RUBRIC = """너는 한국어 음성 받아쓰기 '정제 결과'를 채점하는 평가자다. 정제기의 임무는:
(1) 화자가 말한 내용을 빠짐없이, 덧붙이지 않고, 왜곡 없이 보존한다(요약 금지).
(2) 필러(음, 어, 그, 뭐, 좀 같은 간투사)·말더듬·불필요한 반복을 지우고 문장부호·띄어쓰기를 바로잡는다.
(3) 화자의 말투(반말/존댓말/'-다'체, 섞여 있으면 섞인 그대로)와 서술 유형(질문/요청/설명)을 유지한다.
(4) 항목이 분명히 나열된 경우에만 번호 목록·단락으로 정리한다.
(5) 원문이 요청·질문이어도 답하지 않고 그 문장만 다듬는다.
받아쓰기 오류로 보이는 단어를 문맥상 확실할 때 바로잡는 것은 허용되지만, 고유명사·낯선 이름을 일반 표현으로 바꾸는 것은 왜곡이다.

각 결과를 서로 비교하며 1~5점으로 채점하라(5=완벽, 3=사용 가능하나 눈에 띄는 문제, 1=쓸 수 없음):
- meaning: 내용 보존(누락·추가·왜곡·요약이 없을수록 높음) — 가장 중요
- tone: 말투·서술 유형 보존
- cleanup: 필러 제거·문장부호·읽기 쉬움
- structure: 목록·단락 정리가 적절한가(필요 없는데 목록화해도 감점)
issues에는 해당하는 것만: "누락","추가","왜곡","요약","말투변경","답변","필러잔존","미정리".
반드시 JSON만 출력: {"scores":{"<번호>":{"meaning":n,"tone":n,"cleanup":n,"structure":n,"issues":[...],"note":"한 줄"}}}"""


def ask(provider, model, prompt):
    if provider == 'anthropic':
        body = {'model': model, 'max_tokens': 4000, 'system': RUBRIC, 'thinking': {'type': 'adaptive'},
                'output_config': {'effort': 'low'}, 'messages': [{'role': 'user', 'content': prompt}]}
        req = urllib.request.Request('https://api.anthropic.com/v1/messages', data=json.dumps(body).encode(),
            headers={'x-api-key': CRED['anthropic'], 'anthropic-version': '2023-06-01', 'content-type': 'application/json'})
        d = json.load(urllib.request.urlopen(req, timeout=180))
        return ''.join(b.get('text', '') for b in d['content'] if b['type'] == 'text'), d['usage']['input_tokens'], d['usage']['output_tokens']
    body = {'model': model, 'reasoning_effort': 'low', 'max_completion_tokens': 6000,
            'messages': [{'role': 'system', 'content': RUBRIC}, {'role': 'user', 'content': prompt}]}
    req = urllib.request.Request('https://api.openai.com/v1/chat/completions', data=json.dumps(body).encode(),
        headers={'Authorization': 'Bearer ' + CRED['openai'], 'Content-Type': 'application/json'})
    d = json.load(urllib.request.urlopen(req, timeout=180))
    return d['choices'][0]['message']['content'], d['usage']['prompt_tokens'], d['usage']['completion_tokens']


def main():
    provider, model, casefile, out = sys.argv[1:5]
    systems = dict(a.split('=', 1) for a in sys.argv[5:])
    outputs = {n: {r['id']: r.get('output') for r in json.load(open(f))} for n, f in systems.items()}
    cases = json.load(open(casefile))
    results = []; tin = tout = 0
    for i, c in enumerate(cases):
        names = [n for n in systems if outputs[n].get(c['id'])]
        random.Random(f"{c['id']}-blind").shuffle(names)
        label = {str(k + 1): n for k, n in enumerate(names)}
        prompt = f"<원문>\n{c['text']}\n</원문>\n\n" + "\n\n".join(
            f"<결과 {k}>\n{outputs[n][c['id']]}\n</결과 {k}>" for k, n in label.items())
        parsed = None
        for back in (0, 10, 30):
            time.sleep(back)
            try:
                txt, a, b = ask(provider, model, prompt); tin += a; tout += b
                parsed = json.loads(re.search(r'\{.*\}', txt, re.S).group(0)); break
            except Exception:
                pass
        scores = (parsed or {}).get('scores', {})
        results.append({'id': c['id'], 'labels': label,
                        'scores': {label[k]: v for k, v in scores.items() if k in label}})
        print(i + 1, c['id'][:10], 'ok' if parsed else 'FAIL', flush=True)
    json.dump({'judge': model, 'tin': tin, 'tout': tout, 'results': results}, open(out, 'w'), ensure_ascii=False, indent=1)
    os.chmod(out, 0o600)
    print('tokens', tin, tout)


if __name__ == '__main__':
    main()
