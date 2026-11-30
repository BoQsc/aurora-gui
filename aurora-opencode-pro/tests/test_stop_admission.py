"""Deterministic desktop Stop race with an isolated loopback provider."""
import argparse
import json
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

package = Path(__file__).resolve().parents[1]
repo = package.parent
parser = argparse.ArgumentParser()
parser.add_argument('--build', action='store_true')
parser.add_argument('--output', type=Path, default=package/'build/stop-admission/result.json')
args = parser.parse_args()
folder = args.output.resolve().parent
folder.mkdir(parents=True, exist_ok=True)
exe = folder/'stop_admission_contracts.exe'
if args.build:
    command = ['dmd', '-i', '-verrors=20', *[f'-I{p}' for p in
        [package/'source', package/'shared', package/'tests', repo/'aurora-opencode-core/source', repo/'vendor/aurora-d-0.4.5/source']],
        f'-J{package/"assets"}', f'-of{exe}', str(package/'tests/stop_admission_contracts.d'),
        'user32.lib', 'gdi32.lib', 'shell32.lib', 'wininet.lib', 'winmm.lib']
    with (folder/'build.log').open('w') as log:
        subprocess.run(command, cwd=folder, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=180)
    raise SystemExit(0)

requests = []
release = threading.Event()
stream_release = threading.Event()
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_GET(self):
        raw = b'{"data":[{"id":"stop-admission"}]}'
        try:
            self.send_response(200); self.send_header('Content-Length', str(len(raw))); self.end_headers(); self.wfile.write(raw)
        except (BrokenPipeError,ConnectionResetError,ConnectionAbortedError): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests.append(body)
        text = next(m['content'] for m in reversed(body['messages'])
                    if m['role']=='user' and isinstance(m.get('content'),str) and m['content'].startswith('Say '))
        if 'STOPPED_REQUEST' in text or 'QUEUED_REQUEST' in text:
            release.wait(15)
        def delta(text):
            return ('data: '+json.dumps({'choices':[{'delta':{'content':text},'finish_reason':None}]})+'\n\n').encode()
        if 'STREAMING_REQUEST' in text:
            stream_release.clear()
            try:
                self.send_response(200); self.send_header('Content-Type','text/event-stream'); self.end_headers()
                self.wfile.write(delta('PARTIAL_OLD')); self.wfile.flush()
                stream_release.wait(15)
                self.wfile.write(delta('LATE_OLD_RESULT')); self.wfile.flush()
            except (BrokenPipeError,ConnectionResetError,ConnectionAbortedError): pass
            return
        stream_release.set()
        raw = ('data: ' + json.dumps({'choices':[{'delta':{'content':'FRESH_REPLY'},'finish_reason':None}]}) +
               '\n\ndata: ' + json.dumps({'choices':[{'delta':{},'finish_reason':'stop'}]}) + '\n\ndata: [DONE]\n\n').encode()
        try:
            self.send_response(200); self.send_header('Content-Type','text/event-stream')
            self.send_header('Content-Length',str(len(raw))); self.end_headers(); self.wfile.write(raw)
        except (BrokenPipeError, ConnectionResetError): pass

server = ThreadingHTTPServer(('127.0.0.1',0),Handler)
thread = threading.Thread(target=server.serve_forever,daemon=True); thread.start()
try:
    result = subprocess.run([str(exe),f'http://127.0.0.1:{server.server_port}/v1'],
                            cwd=folder,capture_output=True,text=True,timeout=30)
    (folder/'run.log').write_text(result.stdout+result.stderr)
    report={'passed':result.returncode==0 and len(requests)==4,'providerRequests':len(requests),'liveProviderRequests':0,
            'orderings':['before durable acknowledgement','after admission before transport start','during streaming'],
            'freshTurnsCompleted':3 if result.returncode==0 else 0}
    args.output.write_text(json.dumps(report,indent=2))
    assert result.returncode==0,(result.stdout,result.stderr)
    assert len(requests)==4, 'A stopped admission reached the provider or fresh work was repeated'
    print(result.stdout.strip())
finally:
    release.set(); stream_release.set(); server.shutdown(); server.server_close(); thread.join(timeout=5)
