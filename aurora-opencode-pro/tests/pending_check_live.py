"""Live check on the deployed binary: an unresolved failed check must travel
with the next provider request, and the completion refusal must name it. The
same check, rerun successfully, then settles the task."""
import argparse
import hashlib
import http.server
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading

package = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--executable", type=Path, default=package / "aurora-opencode-pro.exe")
args = parser.parse_args()
executable = args.executable.resolve(strict=True)
requests = []
failed_call = "call_probe_failure"
probe = ("import pathlib,sys; m=pathlib.Path('checked.marker'); "
         "code=0 if m.exists() else 1; m.write_text('ran'); sys.exit(code)")
recipe = {"check": "tests", "inputs": ["deliverable.txt"], "steps": [
    {"kind": "tests", "command": {"program": "python", "args": ["-B", "-c", probe]}}]}


def call(call_id, name, arguments):
    return {"tool_calls": [{"index": 0, "id": call_id, "type": "function",
            "function": {"name": name, "arguments": json.dumps(arguments)}}]}, "tool_calls"


def names(body):
    result = []
    for message in body.get("messages", []):
        if message.get("role") != "assistant":
            continue
        for tool_call in message.get("tool_calls") or []:
            result.append((tool_call.get("function") or {}).get("name"))
    return result


class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def respond(self, text, kind):
        data = text.encode()
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.respond('{"data":[{"id":"pending-check-fixture"}]}', "application/json")

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append(body)
        used = names(body)
        if "write" not in used:
            delta, finish = call("call_deliverable_edit", "write",
                {"filePath": "deliverable.txt", "content": "delivered bytes checked\n"})
        elif "verify" not in used:
            delta, finish = call(failed_call, "verify", recipe)
        elif "task" not in used:
            delta, finish = call("call_incomplete_assessment", "task", {
                "action": "complete", "summary": "The fixture work is delivered.",
                "remaining": [],
                "review": {"assessment": "reviewed", "evidence": [], "findings": []}})
        elif used.count("verify") < 2:
            delta, finish = call("call_corrected_rerun", "verify", recipe)
        else:
            delta, finish = {"content": "The recorded check was repaired and passes."}, "stop"
        row = {"choices": [{"delta": delta, "finish_reason": finish}]}
        self.respond("data: " + json.dumps(row) + "\n\ndata: [DONE]\n\n", "text/event-stream")


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()
directory = Path(tempfile.mkdtemp(prefix="pending-check-live-"))
print("ARTIFACTS", directory, flush=True)
try:
    state = directory / "appdata" / "Aurora OpenCode"
    state.mkdir(parents=True)
    workspace = directory / "workspace"
    workspace.mkdir()
    (workspace / "deliverable.txt").write_text("delivered bytes\n", encoding="utf-8")
    settings = {"baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "apiKey": "fixture",
                "model": "pending-check-fixture", "workspace": str(workspace),
                "toolsEnabled": True, "quickTitle": False, "thinking": False}
    (state / "settings.json").write_text(json.dumps(settings), encoding="utf-8")
    try:
        result = subprocess.run([str(executable), "--headless-loop-json"],
            input="Add the checked note to deliverable.txt and verify the change.\nexit\n", text=True,
            encoding="utf-8", errors="replace", capture_output=True, cwd=workspace,
            env=dict(os.environ, APPDATA=str(directory / "appdata"), AURORA_STRICT_PLAN="0"),
            timeout=150)
    except subprocess.TimeoutExpired as error:
        (directory / "output.log").write_text((error.stdout or "") + (error.stderr or ""), encoding="utf-8")
        raise
    (directory / "output.log").write_text(result.stdout + result.stderr, encoding="utf-8")
    assert result.returncode == 0, result.stdout + result.stderr

    pending = []
    for body in requests:
        for message in body.get("messages", []):
            if message.get("role") == "system" and "# Pending failed checks" in str(message.get("content", "")):
                pending.append(str(message["content"]))
    assert pending, "No request carried the pending failed check"
    assert failed_call in pending[0], "The pending block did not name the exact failed invocation"
    assert "check_revisions" in pending[0], "The pending block did not carry the correction route"

    refusals = []
    for body in requests:
        for message in body.get("messages", []):
            content = str(message.get("content", ""))
            if message.get("role") == "tool" and "Actual named failed checks remain unresolved" in content:
                refusals.append(content)
    assert refusals, "The completion refusal did not name the pending failed check"
    assert failed_call in refusals[0], "The completion refusal omitted the failed call"
    assert "still needs its relevant verification" not in refusals[0], \
        "The generic verification objection displaced the actionable obstacle"

    repaired = 0
    for body in requests:
        carried = any(m.get("role") == "system" and "# Pending failed checks" in str(m.get("content", ""))
                      for m in body.get("messages", []))
        accepted = any(m.get("role") == "tool" and '"acceptedForCurrentSource": true' in str(m.get("content", ""))
                       for m in body.get("messages", []))
        if not carried and accepted:
            repaired += 1
    assert repaired, "The corrected rerun did not resolve verification in a later request"

    histories = [json.loads(p.read_text(encoding="utf-8")) for p in (state / "threads").glob("*.json")]
    transcript = [m for history in histories for m in history["messages"]]
    assert any(m.get("failed") and m.get("toolName") == "verify" for m in transcript), \
        "The failed invocation was not recorded"
    (directory / "result.json").write_text(json.dumps({
        "status": "passed", "requests": len(requests),
        "binarySha256": hashlib.sha256(executable.read_bytes()).hexdigest(),
        "pendingPromptBytes": len(pending[0]), "refusal": refusals[0][:400]}, indent=2))
    print("PASS deployed binary exposes the pending failed check, names it on refusal, "
          "and settles after the corrected rerun", flush=True)
finally:
    server.shutdown()
    server.server_close()
