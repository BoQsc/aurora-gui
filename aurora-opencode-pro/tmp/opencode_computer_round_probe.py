"""Measure one computer-use round on the OpenCode Go gateway.

Same shape as the streaming loop: a system prompt, one user message carrying the
current frame, one `computer` tool, stream enabled. Compares the loop's current
payload (no reasoning field) with thinking-off and a faster vision model.
Prints timings only; no credentials or conversation text.
"""
import base64
import json
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'benchmarks'))
from latency import credentials, probe  # noqa: E402

base, key = credentials()
if not key:
    raise SystemExit('no key')

frame = Path('C:/Users/windows10/AppData/Roaming/Aurora OpenCode/image-previews/'
             'preview-009f739deda4eecc.jpg')
image = base64.b64encode(frame.read_bytes()).decode('ascii')

tool = {
    'type': 'function',
    'function': {
        'name': 'computer',
        'description': (
            'Adaptive desktop interaction. Actions read the live screenshot '
            'and take one tiny, verifiable step at a time. Aim from the latest '
            'screen; coordinates are screenshot pixels. Verify progress in the '
            'latest screenshot; never treat an attempted action as proof.'),
        'parameters': {
            'type': 'object',
            'properties': {
                'action': {'type': 'string', 'enum': [
                    'screen', 'click', 'double_click', 'right_click',
                    'mouse_move', 'drag', 'focus', 'key', 'type', 'scroll',
                    'wait_for_change', 'wait', 'steps']},
                'x': {'type': 'integer'}, 'y': {'type': 'integer'},
                'text': {'type': 'string'}, 'name': {'type': 'string'},
                'amount': {'type': 'integer'},
                'duration_ms': {'type': 'integer'},
                'title': {'type': 'string'},
            },
            'required': ['action'],
        },
    },
}

system = ('You operate the desktop using the computer tool. Each frame shows the '
          'bound window, not the whole desktop. Inspect the current screenshot '
          'before each decision. Work in sentence-sized cycles: reply with one '
          'short sentence about the frame and exactly one action call.')

cases = [
    ('flash absent', 'deepseek-v4.1-flash', {}),
    ('flash off', 'deepseek-v4.1-flash', {'reasoning_effort': 'off'}),
    ('glm-5.3-flash absent', 'glm-5.3-flash', {}),
]
records = []
for attempt in (1, 2):
    for label, model, extra in cases:
        body = {
            'model': model, 'stream': True,
            'stream_options': {'include_usage': True},
            'messages': [
                {'role': 'system', 'content': system},
                {'role': 'user', 'content': [
                    {'type': 'text', 'text':
                     'Current screen (same pixel space as click coordinates). '
                     'Press the Continue button and report one action.'},
                    {'type': 'image_url', 'image_url': {
                        'url': 'data:image/jpeg;base64,' + image}},
                ]},
            ],
            'tools': [tool], 'tool_choice': 'auto',
        }
        body.update(extra)
        # Stable per case so the second attempt hits the same prompt cache,
        # exactly like the loop's fixed routing session.
        session = 'aurora-cu-round-' + uuid.uuid5(
            uuid.NAMESPACE_URL, label).hex
        measured = probe(base, key, body, session)
        record = {
            'case': label, 'model': model, 'attempt': attempt,
            'status': measured.get('http_status'),
            'request_bytes': measured.get('request_bytes'),
            'first_token_s': measured.get('first_token_s'),
            'first_content_s': measured.get('first_content_s'),
            'total_s': measured.get('total_s'),
            'reasoning_chars': measured.get('reasoning_chars'),
            'content_chars': measured.get('content_chars'),
            'tool_chars': measured.get('tool_chars'),
            'reasoning_tokens': (measured.get('usage') or {}).get(
                'completion_tokens_details', {}).get('reasoning_tokens'),
            'errors': measured.get('errors'),
        }
        records.append(record)
        print(json.dumps(record), flush=True)

Path('tmp/opencode_computer_round_results.json').write_text(
    json.dumps(records, indent=2), encoding='utf-8')
