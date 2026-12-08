"""Same frame round with explicit thinking efforts, to size the chat-level cost."""
import base64
import json
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'benchmarks'))
from latency import credentials, probe  # noqa: E402

base, key = credentials()
frame = Path('C:/Users/windows10/AppData/Roaming/Aurora OpenCode/image-previews/'
             'preview-009f739deda4eecc.jpg')
image = base64.b64encode(frame.read_bytes()).decode('ascii')
tool = {'type': 'function', 'function': {
    'name': 'computer',
    'description': 'Desktop interaction; one tiny verified step at a time.',
    'parameters': {'type': 'object', 'properties': {
        'action': {'type': 'string', 'enum': ['click', 'type', 'key', 'scroll']},
        'x': {'type': 'integer'}, 'y': {'type': 'integer'},
        'text': {'type': 'string'}, 'name': {'type': 'string'}},
        'required': ['action']}}}
system = ('You operate the desktop using the computer tool. Reply with one '
          'short sentence about the frame and exactly one action call.')
for effort in ('medium', 'high'):
    body = {'model': 'deepseek-v4.1-flash', 'stream': True,
            'stream_options': {'include_usage': True},
            'reasoning_effort': effort,
            'messages': [
                {'role': 'system', 'content': system},
                {'role': 'user', 'content': [
                    {'type': 'text', 'text': 'Press the Continue button.'},
                    {'type': 'image_url', 'image_url': {
                        'url': 'data:image/jpeg;base64,' + image}}]}],
            'tools': [tool], 'tool_choice': 'auto'}
    measured = probe(base, key, body,
                     'aurora-cu-effort-' + uuid.uuid5(uuid.NAMESPACE_URL, effort).hex)
    print(json.dumps({
        'effort': effort, 'status': measured.get('http_status'),
        'first_token_s': measured.get('first_token_s'),
        'total_s': measured.get('total_s'),
        'reasoning_tokens': (measured.get('usage') or {}).get(
            'completion_tokens_details', {}).get('reasoning_tokens'),
        'errors': measured.get('errors')}), flush=True)
