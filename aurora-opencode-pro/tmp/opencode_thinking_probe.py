"""Measure the OpenCode Go round latency for the computer loop's payload shapes.

Reuses benchmarks/latency.py's credential loading and curl transport. Prints one
JSON line per request (no credentials, no conversation text).
"""
import json
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'benchmarks'))
from latency import credentials, probe  # noqa: E402

base, key = credentials()
if not key:
    raise SystemExit('no key')

TINY = 'Reply with exactly OK. Do not explain.'
cases = [
    # (label, model, extra body fields)
    ('4.1-flash absent', 'deepseek-v4.1-flash', {}),
    ('4.1-flash none', 'deepseek-v4.1-flash', {'reasoning_effort': 'none'}),
    ('4.1-flash off', 'deepseek-v4.1-flash', {'reasoning_effort': 'off'}),
    ('4.1-flash low', 'deepseek-v4.1-flash', {'reasoning_effort': 'low'}),
    ('glm-5.3-flash absent', 'glm-5.3-flash', {}),
]
for label, model, extra in cases:
    body = {'model': model, 'stream': True,
            'stream_options': {'include_usage': True},
            'messages': [{'role': 'user', 'content': TINY}]}
    body.update(extra)
    measured = probe(base, key, body, 'aurora-computer-use-probe-' + str(uuid.uuid4()))
    print(json.dumps({
        'case': label, 'model': model, 'status': measured.get('http_status'),
        'first_token_s': measured.get('first_token_s'),
        'first_content_s': measured.get('first_content_s'),
        'total_s': measured.get('total_s'),
        'reasoning_tokens': (measured.get('usage') or {}).get(
            'completion_tokens_details', {}).get('reasoning_tokens'),
        'content_chars': measured.get('content_chars'),
        'errors': measured.get('errors'),
    }), flush=True)
