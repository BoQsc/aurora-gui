"""Offline HTTP fixture with a native file-tool case in a private workspace."""
import argparse,json,subprocess,threading
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path

package=Path(__file__).resolve().parents[1];repo=package.parent
parser=argparse.ArgumentParser();parser.add_argument('--build',action='store_true');parser.add_argument('--output',type=Path,default=package/'build/operation-dispatch-transport/result.json');args=parser.parse_args()
folder=args.output.resolve().parent;folder.mkdir(parents=True,exist_ok=True)
exe=folder/'operation_dispatch_transport.exe'
if args.build:
 for name in ['operation_dispatch_transport','operation_dispatch_actor']:
  command=['dmd','-i','-verrors=20',*[f'-I{p}' for p in [package/'source',package/'shared',package/'tests',repo/'aurora-opencode-core/source',repo/'vendor/aurora-d-0.4.5/source']],f'-J{package/"assets"}',f'-of{folder/(name+".exe")}',str(package/'tests'/(name+'.d')),'user32.lib','gdi32.lib','shell32.lib','wininet.lib','winmm.lib']
  with (folder/(name+'.build.log')).open('w') as log:subprocess.run(command,cwd=folder,stdout=log,stderr=subprocess.STDOUT,check=True,timeout=180)
 raise SystemExit(0)
bodies=[];model_attempts={}
class Handler(BaseHTTPRequestHandler):
 def log_message(self,*_):pass
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));bodies.append(body)
  if body.get('model')=='actor-operation':
   model_attempts['actor-operation']=model_attempts.get('actor-operation',0)+1;n=model_attempts['actor-operation']
   if n==1:
    data=b'{"error":{"message":"Temporary offline provider outage"}}';self.send_response(503);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
   if n==4:delta={'role':'assistant','tool_calls':[{'index':0,'id':'offline-write','type':'function','function':{'name':'write','arguments':json.dumps({'filePath':'report.md','content':'Done'})}}]}
   else:delta={'role':'assistant','content':{2:'PREMATURE_COMPLETION',3:'UNDELIVERED_REPEAT',5:'COMPLETED_WITH_REPORT'}.get(n,'UNEXPECTED_EXTRA_WORK')}
   first={'choices':[{'index':0,'delta':delta,'finish_reason':None}]};last={'choices':[{'index':0,'delta':{},'finish_reason':'tool_calls' if n==4 else 'stop'}]}
   data=('data: '+json.dumps(first)+'\n\ndata: '+json.dumps(last)+'\n\ndata: [DONE]\n\n').encode();self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  if body.get('model')=='fallback-model' and body.get('tool_choice')=='required':
   data=json.dumps({'error':{'message':'tool_choice required is not supported by this endpoint'}}).encode();self.send_response(400);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  model=body['model'];model_attempts[model]=model_attempts.get(model,0)+1
  prose=model=='ordinary-model' or (model=='ignore-required-model' and model_attempts[model]==1)
  delta={'role':'assistant','content':'The same final summary was returned again. offline-fixture'} if prose else {'role':'assistant','tool_calls':[{'index':0,'id':'offline-read','type':'function','function':{'name':'read','arguments':'{"filePath":"fixture.txt"}'}}]}
  first={'choices':[{'index':0,'delta':delta,'finish_reason':None}]}
  last={'choices':[{'index':0,'delta':{},'finish_reason':'stop' if prose else 'tool_calls'}]}
  data=('data: '+json.dumps(first)+'\n\ndata: '+json.dumps(last)+'\n\ndata: [DONE]\n\n').encode()
  self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
server=ThreadingHTTPServer(('127.0.0.1',0),Handler);thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
try:
 result=subprocess.run([str(exe),f'http://127.0.0.1:{server.server_port}/v1'],cwd=folder,capture_output=True,text=True,timeout=40)
 (folder/'run.log').write_text(result.stdout+result.stderr);assert result.returncode==0,(result.stdout,result.stderr)
 assert len(bodies)==7,len(bodies)
 assert [b.get('tool_choice') for b in bodies]==['required',None,None,'required','required','required',None]
 assert bodies[0]['messages']==bodies[1]['messages'] and all(b['tools']==bodies[0]['tools'] for b in bodies)
 rejected=(folder/'logs/errors.log').read_text(errors='replace');assert 'provider-operation' in rejected and '[redacted]' in rejected and 'offline-fixture' not in rejected
 actor=subprocess.run([str(folder/'operation_dispatch_actor.exe'),f'http://127.0.0.1:{server.server_port}/v1'],cwd=folder,capture_output=True,text=True,timeout=40)
 (folder/'actor.log').write_text(actor.stdout+actor.stderr);assert actor.returncode==0,(actor.stdout,actor.stderr)
 actor_bodies=[b for b in bodies if b['model']=='actor-operation'];assert len(actor_bodies)==5,len(actor_bodies)
 assert [b.get('tool_choice') for b in actor_bodies]==[None,None,'required','required',None]
 assert [b.get('reasoning_effort')=='none' for b in actor_bodies]==[False,False,True,True,False]
 args.output.write_text(json.dumps({'passed':True,'transportRequests':7,'operations':4,'rejectedToolFreeReplies':2,'ordinaryReplies':1,'actorRequests':5,'actualFilesWritten':1,'liveProviderRequests':0,'requestBodies':bodies},indent=2))
 print(result.stdout.strip());print('PASS 400 compatibility recovery and per-model cache; zero live provider requests')
 print(actor.stdout.strip())
finally:server.shutdown();server.server_close();thread.join(timeout=5)
