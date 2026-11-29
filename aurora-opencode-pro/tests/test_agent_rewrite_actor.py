"""Offline scripted provider; no credentials or live model endpoint are used."""
import http.server
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import threading

package = Path(__file__).resolve().parents[1]
requests = []
counts = {}

class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        mode = request['model']
        counts[mode] = number = counts.get(mode, 0) + 1
        requests.append({'model': mode, 'attempt': number, 'tool_choice': request.get('tool_choice'),
                         'messages': len(request['messages']), 'bytes': len(json.dumps(request))})
        if number == 1:
            raw = b'{"error":{"message":"temporary fixture outage"}}'
            self.send_response(503)
            self.send_header('Content-Length', str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        delta = {}
        reason = 'stop'
        steps = [{'kind': 'tests', 'command': {'program': sys.executable,
                  'args': ['-B', '-c', "import runpy; assert runpy.run_path('controller.py')['VALUE'] == 42"]}}]
        def tool(name, arguments, call):
            nonlocal delta, reason
            delta = {'tool_calls': [{'index': 0, 'id': call, 'type': 'function',
                     'function': {'name': name, 'arguments': json.dumps(arguments)}}]}
            reason = 'tool_calls'
        planned = mode == 'rewrite-planned'
        attempt = number
        if planned and number >= 6:
            number -= 3
        if planned and attempt == 3:
            definitions = {t['function']['name']: t['function'] for t in request['tools']}
            assert 'parent_id' in definitions['update_plan']['parameters']['properties']
            tool('update_plan', {'plan': [
                {'id': 'implementation', 'step': 'Deliver the requested behavior', 'status': 'in_progress'},
                {'id': 'delivery', 'step': 'Verify the complete result', 'status': 'pending'}]}, 'main-plan')
        elif planned and attempt == 4:
            tool('update_plan', {'parent_id': 'implementation', 'plan': [
                {'id': 'source', 'step': 'Implement the behavior', 'status': 'in_progress'},
                {'id': 'behavior', 'step': 'Check and repair the result', 'status': 'pending'}]}, 'detail-plan')
        elif planned and attempt == 5:
            tool('update_plan', {'parent_id': 'implementation', 'plan': [
                {'id': 'source', 'step': 'Implement the existing module interface'}]}, 'refine-detail')
        elif planned and attempt == 11:
            tool('update_plan', {'parent_id': 'implementation', 'plan': [
                {'id': 'source', 'status': 'completed'}, {'id': 'behavior', 'status': 'completed'}]}, 'finish-detail')
        elif number == 2:
            delta = {'content': '<｜DSML｜calls><｜DSML｜invoke name="write"><｜DSML｜parameter name="filePath">controller.py</｜DSML｜parameter></｜DSML｜invoke></｜DSML｜calls>'}
        elif number == 3:
            if planned:
                text = '\n'.join(m.get('content', '') for m in request['messages'] if isinstance(m.get('content'), str))
                assert 'Subplan parent_id=implementation' in text and 'Detail [source]' in text
            tool('write', {'filePath': 'controller.py', 'content': 'VALUE = 41\n'}, 'create')
        elif number == 4:
            tool('verify', {'inputs': ['controller.py'], 'steps': steps}, 'failed-behavior')
        elif number == 5:
            delta = {'content': 'The program is complete and all checks passed.'}
        elif number == 6:
            tool('edit', {'filePath': 'controller.py', 'oldString': 'VALUE = 41', 'newString': 'VALUE = 42'}, 'repair')
        elif number == 7:
            text = '\n'.join(m.get('content', '') for m in request['messages'] if isinstance(m.get('content'), str))
            ids = list(dict.fromkeys(re.findall(r'User scope ([^:\s]+):', text)))
            assert ids, 'Current authoritative scope was absent from the actual provider request'
            delivery = {'summary': 'VALUE=42 is delivered and checked on the actual source.',
                        'coverage': [{'request_id': i, 'outcome': 'The requested Python behavior returns 42.', 'evidence': ['$check']} for i in ids],
                        'review': {'assessment': 'The existing single-module interface is preserved; no UI or unrelated files were added.',
                                   'evidence': ['$check'], 'findings': []}, 'remaining': []}
            tool('verify', {'inputs': ['controller.py'], 'steps': steps, 'delivery': delivery}, 'passed-behavior')
        elif number == 8 and mode == 'rewrite-goal':
            tool('goal_complete', {'summary': 'controller.py returns the requested value and its behavior check passed.',
                                   'evidence': ['passed-behavior']}, 'finish-goal')
        else:
            delta = {'content': 'controller.py now provides VALUE=42; its behavior check passed.'}
        chunks = [{'choices': [{'index': 0, 'delta': delta, 'finish_reason': None}]},
                  {'choices': [{'index': 0, 'delta': {}, 'finish_reason': reason}],
                   'usage': {'prompt_tokens': 100, 'completion_tokens': 20, 'total_tokens': 120}}]
        raw = ''.join('data: ' + json.dumps(c) + '\n\n' for c in chunks).encode() + b'data: [DONE]\n\n'
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()
env = dict(os.environ, AURORA_CONTRACT_PROVIDER_BASE=f'http://127.0.0.1:{server.server_port}/v1')
try:
    completed = subprocess.run([sys.executable, 'tests/run_architecture_checks.py', 'agent_rewrite_actor_contracts'],
                               cwd=package, env=env, timeout=900)
    if completed.returncode:
        folder = package / 'build/agent-rewrite-offline'; folder.mkdir(exist_ok=True)
        (folder/'requests.json').write_text(json.dumps(requests,indent=2))
        print('FAILED at',len(requests),'provider attempts; requests saved to',folder,flush=True)
    assert completed.returncode == 0, 'Native actor fixture failed'
    assert counts == {'rewrite-task': 8, 'rewrite-goal': 9, 'rewrite-restored': 8, 'rewrite-planned': 12}, f'Unexpected work/recovery loop: {counts}'
    assert all(r.get('tool_choice') != 'required' and not isinstance(r.get('tool_choice'), dict) for r in requests), 'Unfinished work forced tool selection'
    folder = package / 'build/agent-control-rewrite'; folder.mkdir(exist_ok=True)
    (folder/'offline-actor-requests.json').write_text(json.dumps(requests,indent=2))
    planning = package / 'build/two-level-planning'; planning.mkdir(exist_ok=True)
    (planning/'offline-actor-requests.json').write_text(json.dumps(requests,indent=2))
    print('PASS offline provider: task=8 attempts, goal=9, restored=8, two-level plan=12; provider/tool failures recover on actual source; no required tool choice, Continue or user input')
finally:
    server.shutdown()
