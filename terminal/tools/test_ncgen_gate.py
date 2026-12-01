"""Offline checks for the NCGEN gate: its evidence checks, its log counting, and its dry run."""
import copy
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))   # runnable as tools/test_x.py from the repo root too

from tools.ncgen_gate import CAND_CMDS, NAMES, SIDES, log_counts, verify

GEN_CMDS, SIDE_TOKS, CHAT_TOKS = ['GEN'] * len(NAMES), 200, 2400


def arm(name, cmds, log=None):
    records = []
    for request, cmd in zip(NAMES, cmds):
        toks = SIDE_TOKS if request in SIDES else CHAT_TOKS
        reused = 0 if cmd == 'NCGEN' or request == 'A-head' else toks - 50
        records.append({'name': request, 'cmd': cmd, 'ids': list(range(toks)), 'max_new': 8,
                        'out': [700 + i for i in range(6)], 'finish': 'length', 'prompt_tokens': toks,
                        'reused': reused, 'prompt_read': toks - reused})
    parked = {'gen': {'ncgen_lines': 0, 'after_lines': 0, 'side_parks': 1, 'parks': 3},
              'ncgen': {'ncgen_lines': 2, 'after_lines': 2, 'side_parks': 0, 'parks': 2}}[name]
    return {'name': name, 'exe': f'/engine/{name}', 'exe_sha256': 'a' * 64,
            'args': ['--conversation-cache-mib', '8192'],
            'records': records, 'log': dict(parked, **(log or {})), 'request_digest': 'a'*64}


def evidence():
    base, cand = arm('gen', GEN_CMDS), arm('ncgen', CAND_CMDS)
    return {'arms': [base, cand], 'request_digest': base['request_digest'], 'chat_fields': ['A-answer']}


def record(data, arm_name, request):
    arm = next(a for a in data['arms'] if a['name'] == arm_name)
    return next(r for r in arm['records'] if r['name'] == request)


class NcgenGate(unittest.TestCase):
    def test_complete_evidence(self):
        verify(evidence())

    def test_wrong_evidence_rejected(self):
        cases = {
            'no-cache request continued from a cache': lambda d: record(d, 'ncgen', 'side').update(reused=64),
            'no-cache request read part of its prompt': lambda d: record(d, 'ncgen', 'side').update(
                prompt_read=SIDE_TOKS - 40),
            'no-cache conversation parked': lambda d: d['arms'][1]['log'].update(side_parks=1),
            'nothing was parked for the chat to come back to': lambda d: d['arms'][1]['log'].update(parks=0),
            'cached side conversation never parked': lambda d: d['arms'][0]['log'].update(side_parks=0),
            'the chat reads something else after NCGEN': lambda d: record(d, 'ncgen', 'A-return').update(out=[1]),
            'the reference arm used NCGEN': lambda d: d['arms'][0]['records'][2].update(cmd='NCGEN'),
            'a no-cache request left no log line': lambda d: d['arms'][1]['log'].update(ncgen_lines=1),
            'no GEN after NCGEN reported': lambda d: d['arms'][1]['log'].update(after_lines=0),
            'the chat never came back from the cache': lambda d: record(d, 'ncgen', 'A-return').update(reused=0),
            'the two arms asked different requests': lambda d: d['arms'][1].update(request_digest='b' * 64),
            'an unfinished request': lambda d: record(d, 'ncgen', 'side').update(finish='cancel'),
            'no tokens': lambda d: record(d, 'gen', 'A-answer').update(out=[]),
            'wrong prompt length': lambda d: record(d, 'gen', 'side').update(prompt_tokens=1),
            'engine arguments differ': lambda d: d['arms'][1].update(args=['--conversation-cache-mib', '1']),
            'a different engine binary ran': lambda d: d['arms'][1].update(exe_sha256='b' * 64),
        }
        for name, mutate in cases.items():
            with self.subTest(case=name):
                data = evidence()
                mutate(data)
                with self.assertRaises(AssertionError):
                    verify(data)

    def test_log_counting(self):
        text = '\n'.join([
            'strata serve: NCGEN: this request reads no conversation cache (what the session holds now is one)',
            'strata serve: GEN after NCGEN: the session it found was written by a no-cache conversation',
            'strata serve: NCGEN: this request reads no conversation cache (what the session holds now is one)',
            'strata serve: GEN after NCGEN: the session it found was written by a no-cache conversation',
            'strata serve: conversation cache: parked 214 tokens in 31.2 ms; parked=1 bytes=4096 evictions=0 '
            'snapshot_bytes=4096 reused_kv_bytes=0',
            'strata serve: conversation cache: parked 2404 tokens in 210.0 ms; parked=2 bytes=8192 evictions=0 '
            'snapshot_bytes=8192 reused_kv_bytes=99',
            'strata serve: conversation cache: parked 2410 tokens in 205.0 ms; parked=2 bytes=8192 evictions=0 '
            'snapshot_bytes=8192 reused_kv_bytes=99',
            'strata serve: session restored 2404 tokens, 3 checkpoints, 4096 bytes from /tmp/a.ses in 118.4 ms '
            '(read+check 40.0 ms)',
            'strata serve: session restored 2410 tokens, 3 checkpoints, 4096 bytes from /tmp/a.ses in 121.0 ms '
            '(read+check 41.0 ms)',
        ]) + '\n'
        with tempfile.TemporaryDirectory(prefix='strata-ncgen-log-') as directory:
            path = Path(directory) / 'engine.log'
            path.write_text(text, encoding='utf-8')
            counts = log_counts(path, [(208, 214)])
            self.assertEqual(log_counts(path, [(9000, 9100)])['side_parks'], 0)
        self.assertEqual(counts, {'ncgen_lines': 2, 'after_lines': 2, 'side_parks': 1, 'parks': 3})

    def test_evidence_of_a_good_run_survives_copy(self):
        verify(copy.deepcopy(evidence()))

    def test_dry_run_does_not_read_missing_config(self):
        with tempfile.TemporaryDirectory(prefix='strata-ncgen-dry-') as directory:
            p = Path(directory)
            result = subprocess.run([sys.executable, str(Path(__file__).with_name('ncgen_gate.py')),
                                     '--exe', str(p / 'missing'), '--config', str(p / 'missing.json'),
                                     '--output', str(p / 'not-created')], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('no model loaded', result.stdout)
            self.assertFalse((p / 'not-created').exists())


if __name__ == '__main__':
    unittest.main()
