#!/usr/bin/env python3
"""NCGEN gate: a side request must not change what the chat around it reads back; dry-run unless --run.

The same requests run twice, one engine each. In the reference arm every request is a `GEN`; in the candidate arm the
two side requests are `NCGEN`. The chat's answers must be token for token the same in both arms. In the candidate arm
a side request reads its whole prompt again (reused 0), is never parked, and the chat that follows still comes back
from the cache (reused > 0). Greedy; run with --extra "--pcie-frac 0 --adapt-every 1000000" for exactness.

  python3 tools/ncgen_gate.py --exe engine/strata --config strata-<model>.json --run \
      --extra "--conversation-cache-mib 8192 --conversation-cache-slots 4 --pcie-frac 0 --adapt-every 1000000"
"""
import argparse
import hashlib
import json
import os
import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT), str(ROOT / 'tools')]
from batch_test import Engine, tokenizer       # noqa: E402

NAMES = ('A-head', 'A-answer', 'side', 'A-return', 'side-again', 'A-return-again')
CAND_CMDS = ('GEN', 'GEN', 'NCGEN', 'GEN', 'NCGEN', 'GEN')
CHAT_KEYS = ('A-head', 'A-answer', 'A-return', 'A-return-again')
SIDES = ('side', 'side-again')
DOC = ("The history of the printing press begins with movable type in East Asia and continues with Gutenberg's "
       "press in Mainz around 1450, which spread across Europe within decades, lowered the cost of books, changed "
       "how scholars, merchants and churches shared knowledge, and fed the Reformation and the scientific "
       "revolution. ")
SIDE_DOC = ("Notes from a survey of the northern ridge: the team logged the readings of each station, compared the "
            "two glaciers, wrote up what the weather did across the week, and sent the summary to the base camp. ")


def require(cond, message):
    if not cond:
        raise AssertionError(message)


def chat(user):
    return f"<|im_start|>user\n{user}<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"


def turn(user):
    """A new user turn after what the assistant has already said."""
    return '<|im_end|>\n' + chat(user)


def request(eng, stream, cmd, ids, max_new):
    """One `GEN` / `NCGEN` line: its tokens and the figures of its `DONE`."""
    eng.send(f"{cmd} {max_new} " + ",".join(map(str, ids)))
    out = []
    for line in stream:
        if line.startswith("T "):
            out.append(int(line.split()[1]))
        elif line.startswith("DONE"):
            f = line.split()
            require(len(f) >= 15, f'short DONE line: {line}')
            return {'out': out, 'finish': f[5], 'prompt_tokens': int(f[2]), 'reused': int(f[8]),
                    'prompt_read': int(f[14])}
        elif line.startswith("ERR"):
            raise SystemExit(f'the engine refused the request: {line}')
    raise SystemExit('the engine ended mid-request')


def log_counts(path, sides):
    """What the engine log says about the cache, as small counts the gate can check.

    `sides` are the token ranges a side conversation's park line can have; a park of the long
    conversation A is far outside them, so the two are not confused.  A conversation that comes back
    from the cache reports it in its own `DONE` figures, which is where the gate looks for that.
    """
    text = Path(path).read_text(encoding='utf-8', errors='replace')
    parked = [int(n) for n in re.findall(r"parked (\d+) tokens", text)]
    own = [n for lo, hi in sides for n in parked if lo <= n <= hi]
    return {'ncgen_lines': text.count('serve: NCGEN:'), 'after_lines': text.count('GEN after NCGEN'),
            'side_parks': len(own), 'parks': len(parked)}


def verify(data):
    arms = {a['name']: a for a in data['arms']}
    require({'gen', 'ncgen'} <= arms.keys(), 'missing comparison arms')
    base, cand = arms['gen'], arms['ncgen']
    require(base['args'] == cand['args'], 'engine arguments differ between arms')
    require(base['exe_sha256'] == cand['exe_sha256'], 'a different engine binary ran in each arm')
    for arm in (base, cand):
        require([r['name'] for r in arm['records']] == list(NAMES), 'incomplete request sequence')
        require(arm['request_digest'] == data['request_digest'], 'the two arms did not ask the same requests')
        for r in arm['records']:
            require(r['out'], f'{arm["name"]}/{r["name"]}: no tokens')
            require(r['finish'] in ('stop', 'length'), f'{arm["name"]}/{r["name"]}: unfinished request')
            require(r['prompt_tokens'] == len(r['ids']), f'{arm["name"]}/{r["name"]}: wrong prompt length')
    require([r['cmd'] for r in base['records']] == ['GEN'] * len(NAMES), 'the reference arm used NCGEN')
    require([r['cmd'] for r in cand['records']] == list(CAND_CMDS), 'the candidate arm did not use NCGEN')
    for name in CHAT_KEYS:     # the whole point: the side request changed nothing the chat reads back
        left = next(r for r in base['records'] if r['name'] == name)['out']
        right = next(r for r in cand['records'] if r['name'] == name)['out']
        require(left == right, f'{name}: the no-cache side request changed what the chat reads back')
    for arm in (base, cand):
        for name in ('A-answer', 'A-return', 'A-return-again'):
            require(next(r for r in arm['records'] if r['name'] == name)['reused'] > 0,
                    f'{arm["name"]}/{name}: the chat did not continue from the cache')
    for name in SIDES:
        r = next(x for x in cand['records'] if x['name'] == name)
        require(r['reused'] == 0, f'ncgen/{name}: a no-cache request continued from a cached start')
        require(r['prompt_read'] == r['prompt_tokens'],
                f'ncgen/{name}: a no-cache request did not read its whole prompt')
    require(cand['log']['side_parks'] == 0, 'ncgen: the no-cache conversation was parked anyway')
    require(base['log']['side_parks'] >= 1, 'gen: the side conversation never parked, so nothing is proven')
    require(base['log']['ncgen_lines'] == 0, 'the reference arm logged NCGEN')
    require(cand['log']['ncgen_lines'] == len(SIDES), 'a no-cache request left no log line')
    require(cand['log']['after_lines'] >= 1, 'no GEN after NCGEN was reported')
    require(cand['log']['parks'] >= 1, 'ncgen: the conversation that came before the no-cache request was never '
                                       'parked, so the GEN after it had nothing to come back to')


def run(a, cfg, tok, ncgen):
    name = 'ncgen' if ncgen else 'gen'
    log = (a.output.parent / f'{name}-engine.log') if a.output else Path(tempfile.gettempdir()) / f'{name}-engine.log'
    os.environ['BATCH_TEST_LOG'] = str(log)
    eng = Engine(str(Path(a.exe).resolve()), cfg, 0, {'STRATA_IQ_MT_MIN': '1'}, a.extra.split())
    A = tok.encode(chat(DOC * a.repeat + '\nSummarize this text in five sentences.'), parse_special=True)
    end = tok.encode('<|im_end|>\n', parse_special=True)
    SIDE = tok.encode(chat(SIDE_DOC * a.side_repeat + 'Summarize these notes in two sentences.'), parse_special=True)
    arm = {'name': name, 'exe': str(Path(a.exe).resolve()), 'args': a.extra.split(), 'log_path': str(log),
           'records': []}
    with Path(a.exe).open('rb') as source:
        arm['exe_sha256'] = hashlib.file_digest(source, 'sha256').hexdigest()
    stream = eng.lines()

    def ask(label, cmd, ids, max_new):
        r = request(eng, stream, cmd, ids, max_new)
        arm['records'].append(dict(name=label, cmd=cmd, ids=ids, max_new=max_new, **r))
        return r['out']

    head = ask('A-head', 'GEN', A, 1)
    ask('A-answer', 'GEN', A + head + tok.encode(turn('Two keywords for that text.'), parse_special=True), a.max_new)
    ask('side', 'NCGEN' if ncgen else 'GEN', SIDE, a.max_new)
    answer = arm['records'][1]['out']
    back = A + answer + ([] if answer and answer[-1] in end else end) + \
        tok.encode(turn('Three keywords for that text, with one sentence each.'), parse_special=True)
    ask('A-return', 'GEN', back, a.max_new)
    ask('side-again', 'NCGEN' if ncgen else 'GEN', SIDE, a.max_new)
    ask('A-return-again', 'GEN', back, a.max_new)
    eng.send('QUIT')
    eng.p.wait(timeout=180)
    eng.log.close()
    side_len = len(SIDE)
    arm['log'] = log_counts(log, [(side_len, side_len + a.max_new + len(arm['records'][2]['out']))])
    payload = [{'ids': r['ids'], 'max_new': r['max_new']} for r in arm['records']]
    arm['request_digest'] = hashlib.sha256(json.dumps(payload, sort_keys=True).encode()).hexdigest()
    return arm


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--exe', required=True)
    ap.add_argument('--config', required=True)
    ap.add_argument('--output', type=Path, help='new file; the evidence and the verdict are written here')
    ap.add_argument('--repeat', type=int, default=60, help='copies of the paragraph in conversation A')
    ap.add_argument('--side-repeat', type=int, default=8, help='copies of the paragraph in the side request')
    ap.add_argument('--max-new', type=int, default=48)
    ap.add_argument('--extra', default='', help='engine flags, e.g. "--conversation-cache-mib 8192"')
    ap.add_argument('--run', action='store_true')
    a = ap.parse_args()
    if a.repeat < 1 or a.side_repeat < 1 or a.max_new < 1:
        ap.error('repeat, side_repeat and max_new must be positive')
    if not a.run:
        print('Dry run: the same requests as GEN and as NCGEN; the chat answers must match, the side request must '
              'prefill, park never and leave the cache to the chat; no model loaded.')
        return
    cfg = json.loads(Path(a.config).read_text(encoding='utf-8'))
    tok = tokenizer(cfg['tokenizer'])
    data = {'arms': [run(a, cfg, tok, False), run(a, cfg, tok, True)]}
    require(len({arm['request_digest'] for arm in data['arms']}) == 1, 'the two arms asked different requests')
    data['request_digest'] = data['arms'][0]['request_digest']
    data['chat_fields'] = list(CHAT_KEYS)
    verify(data)
    if a.output:
        if a.output.exists():
            ap.error(f'{a.output} exists')
        a.output.parent.mkdir(parents=True, exist_ok=True)
        a.output.write_text(json.dumps(data, indent=2) + '\n', encoding='utf-8')
    print('PASS: NCGEN leaves the chat where it was; it reads its own prompt and its conversation never parks')


if __name__ == '__main__':
    main()
