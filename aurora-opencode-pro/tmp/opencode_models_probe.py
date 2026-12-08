"""List the models the configured OpenCode endpoint serves. Prints ids only."""
import json
import os
import urllib.request
from pathlib import Path

settings = json.loads((Path(os.environ['APPDATA']) / 'Aurora OpenCode' /
                       'settings.json').read_text(encoding='utf-8'))
base = settings['baseUrl'].rstrip('/')
key = settings['apiKey']
request = urllib.request.Request(base + '/models', headers={
    'Authorization': 'Bearer ' + key,
    'User-Agent': 'aurora-opencode/0.66.9',
    'x-opencode-session': 'aurora-computer-use-model-probe'})
with urllib.request.urlopen(request, timeout=60) as response:
    payload = json.load(response)
items = payload.get('data', payload if isinstance(payload, list) else [])
print('endpoint:', base)
print('models:', len(items))
for item in items:
    if isinstance(item, str):
        print(' ', item)
    else:
        print(' ', item.get('id'), '|', item.get('owned_by', ''))
