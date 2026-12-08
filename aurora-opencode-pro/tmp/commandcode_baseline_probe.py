"""Same frame+tool round on the CommandCode provider (normal vs -fast)."""
import base64
import json
import os
import time
import uuid
import urllib.request
from pathlib import Path

settings = json.loads((Path(os.environ['APPDATA']) / 'Aurora OpenCode' /
                       'settings.json').read_text(encoding='utf-8'))
base = 'https://api.commandcode.ai/provider/v1'
entry = next((e for e in settings.get('providerKeys', [])
              if e.get('baseUrl', '').rstrip('/') == base), None)
if entry is None:
    raise SystemExit('no commandcode entry')
keys = [entry.get('apiKey', ''), entry.get('additionalApiKey', '')] + entry.get('extraApiKeys', [])
active = entry.get('activeKeyIndex', int(entry.get('additionalKeyActive', False)))
key = keys[active] if 0 <= active < len(keys) and keys[active] else keys[0]
if not key:
    raise SystemExit('no commandcode key')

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

for model in ('deepseek/deepseek-v4.1-flash', 'deepseek/deepseek-v4.1-flash-fast'):
    body = json.dumps({'model': model, 'stream': True,
                       'stream_options': {'include_usage': True},
                       'messages': [
                           {'role': 'system', 'content': system},
                           {'role': 'user', 'content': [
                               {'type': 'text', 'text': 'Press the Continue button.'},
                               {'type': 'image_url', 'image_url': {
                                   'url': 'data:image/jpeg;base64,' + image}}]}],
                       'tools': [tool], 'tool_choice': 'auto'}).encode()
    request = urllib.request.Request(base + '/chat/completions', data=body, headers={
        'Authorization': 'Bearer ' + key,
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        'User-Agent': ('Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                       'AppleWebKit/537.36 (KHTML, like Gecko) '
                       'Chrome/120.0.0.0 Safari/537.36'),
        'x-opencode-session': 'aurora-cu-cc-' + uuid.uuid5(
            uuid.NAMESPACE_URL, model).hex})
    started = time.monotonic()
    status = None
    first_token = first_content = None
    content = reasoning = tools = 0
    usage = {}
    errors = []
    try:
        with urllib.request.urlopen(request, timeout=90) as response:
            status = response.status
            for raw in response:
                line = raw.decode('utf-8', 'replace').strip()
                if not line.startswith('data:'):
                    continue
                data = line[5:].strip()
                if data == '[DONE]':
                    break
                try:
                    event = json.loads(data)
                except ValueError:
                    continue
                if event.get('usage'):
                    usage = event['usage']
                for choice in event.get('choices', []):
                    delta = choice.get('delta', {})
                    r = delta.get('reasoning_content') or delta.get('reasoning') or ''
                    c = delta.get('content') or ''
                    t = delta.get('tool_calls') or []
                    if (r or c or t) and first_token is None:
                        first_token = time.monotonic() - started
                    if c and first_content is None:
                        first_content = time.monotonic() - started
                    reasoning += len(r)
                    content += len(c)
                    tools += sum(len(x.get('function', {}).get('arguments', '')) for x in t)
    except Exception as error:
        errors.append(str(error)[:300])
    print(json.dumps({
        'model': model, 'status': status,
        'first_token_s': round(first_token, 3) if first_token else None,
        'first_content_s': round(first_content, 3) if first_content else None,
        'total_s': round(time.monotonic() - started, 3),
        'reasoning_chars': reasoning, 'content_chars': content,
        'tool_chars': tools,
        'reasoning_tokens': (usage.get('completion_tokens_details') or {}).get('reasoning_tokens'),
        'errors': errors}), flush=True)
