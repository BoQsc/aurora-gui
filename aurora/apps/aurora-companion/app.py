"""Aurora Companion controller for Aurora Host.

A growing AI companion: streams DeepSeek replies in real time, uses tools
(remember, recall, calculate, workspace files), keeps long-term memory and a
confined workspace, and feeds both back into the next model call. The shared
host owns the window, Vulkan UI, layout, focus and native text editors.
Provider settings come from Aurora OpenCode Pro's settings.json; keys never
enter app state, UI or logs.
"""
from __future__ import annotations

import ast
import json
import math
import os
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

MAX_CONTEXT_MESSAGES = 16
MAX_TOOL_STEPS = 6
MAX_FILE_CHARS = 20000
MAX_READ_CHARS = 4000
MAX_MEMORY_CHARS = 500
MAX_ACTIVITY_ENTRIES = 60
DISPLAY_MESSAGES = 12
REQUEST_TIMEOUT = 30.0
SESSION_ID = "aurora-companion"

TOOL_NAMES = ("remember", "recall", "calculate", "write_file", "read_file", "list_files")

SYSTEM_PROMPT = """You are Aurora Companion, a warm, capable AI companion that grows with the user over time.
You can remember durable facts, recall them, calculate, and read or write files in your private workspace.

TOOLS — to call a tool, reply with ONLY one JSON object and nothing else (no markdown fences, no prose):
{"tool":"name","args":{...}}

Available tools:
- remember {"fact":"a durable fact, preference or goal about the user or project worth keeping"} — call this whenever you learn something worth remembering across conversations.
- recall {"query":"keywords"} — search your long-term memory, recent conversation and workspace file names.
- calculate {"expression":"arithmetic expression such as (12+8)*3 or sqrt(81)"}
- write_file {"path":"relative/path.ext","content":"text"} — create or overwrite a file in your workspace.
- read_file {"path":"relative/path.ext"} — read a file from your workspace.
- list_files {} — list files in your workspace.

RULES:
- After a tool call you will receive a message starting with TOOL RESULT. Then either call another tool with ONLY the JSON object, or give the user your final reply as plain prose.
- For normal user-facing replies, write plain prose only — never JSON, never mention the tool syntax.
- Use remember when the user shares preferences, facts about themselves, goals, or important project context. Do not remember trivial small talk.
- Use tools when they genuinely help; otherwise just answer warmly and concisely. You may explain what you learned and what you did.
- Your long-term memory and workspace listing below are always current."""

_LOCK = threading.Lock()
_RT = {
    "active": False,
    "phase": "idle",
    "callId": 0,
    "working": [],
    "steps": 0,
    "streamShown": "",
    "startedAt": 0.0,
}
_STREAM_LOCK = threading.Lock()
_STREAM = {
    "callId": 0,
    "buffer": "",
    "done": False,
    "error": "",
    "model": "",
    "ttfbMs": 0,
    "latencyMs": 0,
}


class CompanionError(Exception):
    """A human-readable failure while talking to DeepSeek."""


# --------------------------------------------------------------------------
# Provider configuration (Aurora OpenCode Pro settings)
# --------------------------------------------------------------------------

def _settings_path() -> Path:
    override = os.environ.get("AURORA_COMPANION_SETTINGS", "").strip()
    if override:
        return Path(override)
    appdata = os.environ.get("APPDATA") or str(Path.home() / "AppData" / "Roaming")
    return Path(appdata) / "Aurora OpenCode" / "settings.json"


def _model_for_endpoint(base_url: str, model: str) -> str:
    host = (urllib.parse.urlparse(base_url).hostname or "").lower()
    if "opencode.ai" in host:
        return model.split("/")[-1] if "/" in model else model
    if "commandcode.ai" in host:
        return model if "/" in model else "deepseek/" + model
    return model


def _provider_candidates() -> list[dict]:
    path = _settings_path()
    try:
        settings = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise CompanionError(
            "Aurora OpenCode Pro settings weren't found — configure DeepSeek there."
        )
    except Exception:
        raise CompanionError(
            "Aurora OpenCode Pro settings couldn't be read — check the settings file."
        )
    if not isinstance(settings, dict):
        raise CompanionError("Aurora OpenCode Pro settings weren't understood.")

    candidates: list[dict] = []
    seen: set[tuple[str, str, str]] = set()
    top_model = settings.get("model") if isinstance(settings.get("model"), str) else ""

    def add(provider: str, base, key, model: str) -> None:
        if not isinstance(base, str) or not isinstance(key, str) or not model:
            return
        base = base.strip().rstrip("/")
        key = key.strip()
        model = model.strip()
        if not base or not key or not model:
            return
        resolved = _model_for_endpoint(base, model)
        signature = (base, key, resolved)
        if signature in seen:
            return
        seen.add(signature)
        candidates.append(
            {"provider": provider, "baseUrl": base, "apiKey": key, "model": resolved}
        )

    add("settings", settings.get("baseUrl"), settings.get("apiKey"), top_model)
    providers = settings.get("providerKeys")
    if isinstance(providers, list):
        for entry in providers:
            if not isinstance(entry, dict):
                continue
            base = entry.get("baseUrl") or settings.get("baseUrl")
            provider = str(entry.get("providerId") or "provider")
            primary = entry.get("apiKey")
            additional = entry.get("additionalApiKey")
            keys = []
            if entry.get("additionalKeyActive") and isinstance(additional, str) and additional.strip():
                keys += [additional, primary]
            else:
                keys += [primary, additional]
            extra_keys = entry.get("extraApiKeys")
            if isinstance(extra_keys, list):
                keys += [value for value in extra_keys if isinstance(value, str)]
            for key in keys:
                add(provider, base, key, top_model)
    return candidates[:8]


def _timeout_for(candidate: dict) -> float:
    host = (urllib.parse.urlparse(candidate["baseUrl"]).hostname or "").lower()
    if host.startswith("127.") or host == "localhost":
        return 8.0
    return REQUEST_TIMEOUT


def _session_headers(candidate: dict) -> dict:
    base = candidate["baseUrl"]
    host = (urllib.parse.urlparse(base).hostname or "").lower()
    headers = {
        "Authorization": "Bearer " + candidate["apiKey"],
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
        "User-Agent": "aurora-opencode/0.66.9",
    }
    if "opencode.ai" in host:
        headers["x-opencode-session"] = SESSION_ID
    elif "commandcode.ai" in host:
        headers["CommandCode-Session-Id"] = SESSION_ID
    return headers


def _http_error_message(code: int) -> str:
    if code in (401, 403):
        return "DeepSeek rejected the key — check Aurora OpenCode Pro."
    if code == 429:
        return "DeepSeek is rate-limited — try again in a moment."
    if code == 400:
        return "DeepSeek couldn't use the active model — check Aurora OpenCode Pro."
    return f"DeepSeek returned an error (HTTP {code})."


def _stream_from_candidate(call_id: int, candidate: dict, messages: list[dict]) -> None:
    body = {
        "model": candidate["model"],
        "messages": messages,
        "max_tokens": 700,
        "temperature": 0.4,
        "stream": True,
    }
    request = urllib.request.Request(
        candidate["baseUrl"] + "/chat/completions",
        data=json.dumps(body).encode("utf-8"),
        headers=_session_headers(candidate),
        method="POST",
    )
    started = time.monotonic()
    try:
        response = urllib.request.urlopen(request, timeout=_timeout_for(candidate))
    except urllib.error.HTTPError as error:
        raise CompanionError(_http_error_message(error.code))
    except (urllib.error.URLError, TimeoutError, OSError):
        raise CompanionError("Can't reach DeepSeek — check your connection and try again.")
    got_any = False
    first_token_at = 0.0
    with response:
        content_type = (response.headers.get("Content-Type") or "").lower()
        if "text/event-stream" in content_type:
            try:
                for raw_line in response:
                    line = raw_line.decode("utf-8", "replace").strip()
                    if not line or not line.startswith("data:"):
                        continue
                    payload = line[5:].strip()
                    if payload == "[DONE]":
                        break
                    try:
                        obj = json.loads(payload)
                    except Exception:
                        continue
                    choices = obj.get("choices") or []
                    if not choices:
                        continue
                    delta = choices[0].get("delta") or {}
                    piece = delta.get("content")
                    if isinstance(piece, str) and piece:
                        if not got_any:
                            got_any = True
                            first_token_at = time.monotonic()
                        with _STREAM_LOCK:
                            if _STREAM["callId"] != call_id:
                                return
                            if not _STREAM["model"]:
                                _STREAM["model"] = candidate["model"]
                                _STREAM["ttfbMs"] = int((first_token_at - started) * 1000)
                            _STREAM["buffer"] += piece
            except (OSError, TimeoutError):
                if got_any:
                    _mark_stream_done(call_id, candidate, started, first_token_at)
                    return
                raise CompanionError("DeepSeek's response was interrupted — try again.")
            if not got_any:
                raise CompanionError("DeepSeek returned an empty response — try again.")
            _mark_stream_done(call_id, candidate, started, first_token_at)
            return
        raw = response.read().decode("utf-8", "replace")
        try:
            payload = json.loads(raw)
            content = payload["choices"][0]["message"].get("content") or ""
        except Exception:
            raise CompanionError("DeepSeek sent an unexpected response.")
        if isinstance(content, list):
            content = "".join(
                str(part.get("text", "")) for part in content if isinstance(part, dict)
            )
        if not isinstance(content, str) or not content.strip():
            raise CompanionError("DeepSeek returned an empty response — try again.")
        with _STREAM_LOCK:
            if _STREAM["callId"] != call_id:
                return
            _STREAM["buffer"] = content
            _STREAM["model"] = candidate["model"]
            _STREAM["latencyMs"] = int((time.monotonic() - started) * 1000)
            _STREAM["ttfbMs"] = _STREAM["latencyMs"]
            _STREAM["done"] = True
            _STREAM["error"] = ""


def _mark_stream_done(call_id: int, candidate: dict, started: float, first_token_at: float) -> None:
    with _STREAM_LOCK:
        if _STREAM["callId"] != call_id:
            return
        _STREAM["model"] = candidate["model"]
        _STREAM["latencyMs"] = int((time.monotonic() - started) * 1000)
        if first_token_at:
            _STREAM["ttfbMs"] = int((first_token_at - started) * 1000)
        _STREAM["done"] = True


def _call_worker(call_id: int, messages: list[dict]) -> None:
    try:
        candidates = _provider_candidates()
        if not candidates:
            raise CompanionError("Aurora OpenCode Pro has no DeepSeek provider configured.")
    except CompanionError as error:
        _finish_error(call_id, str(error))
        return
    last_error = "DeepSeek couldn't answer right now."
    for candidate in candidates:
        try:
            with _STREAM_LOCK:
                if _STREAM["callId"] != call_id:
                    return
                _STREAM["model"] = candidate["model"]
            _stream_from_candidate(call_id, candidate, messages)
            with _STREAM_LOCK:
                if _STREAM["callId"] != call_id:
                    return
                if _STREAM["done"] and not _STREAM["error"]:
                    return
            # A candidate that produced no text falls through to the next one.
            last_error = "DeepSeek returned an empty response — try again."
        except CompanionError as error:
            last_error = str(error)
            with _STREAM_LOCK:
                if _STREAM["callId"] != call_id:
                    return
                _STREAM["buffer"] = ""
                _STREAM["done"] = False
                _STREAM["error"] = ""
            continue
        except Exception:
            last_error = "Something went wrong while talking to DeepSeek."
            continue
    _finish_error(call_id, last_error)


def _finish_error(call_id: int, message: str) -> None:
    with _STREAM_LOCK:
        if _STREAM["callId"] != call_id:
            return
        _STREAM["error"] = message
        _STREAM["buffer"] = ""
        _STREAM["done"] = True


# --------------------------------------------------------------------------
# Knowledge, memory and workspace tools
# --------------------------------------------------------------------------

def _project_build() -> Path:
    return Path(__file__).resolve().parent / "build"


def _workspace_root() -> Path:
    return _project_build() / "workspace"


def _knowledge_file() -> Path:
    return _project_build() / "knowledge.json"


def _safe_workspace_path(relative) -> Path:
    if not isinstance(relative, str):
        raise ValueError("path must be text")
    raw = relative.strip().replace("\\", "/")
    while raw.startswith("./"):
        raw = raw[2:]
    if not raw or raw.startswith("/") or ":" in raw:
        raise ValueError("path must be relative to the workspace")
    parts = [part for part in raw.split("/") if part not in ("", ".")]
    if not parts or any(part == ".." for part in parts):
        raise ValueError("path must stay inside the workspace")
    root = _workspace_root().resolve()
    target = root.joinpath(*parts).resolve()
    if target != root and root not in target.parents:
        raise ValueError("path must stay inside the workspace")
    return target


def _display_path(path: Path) -> str:
    return path.relative_to(_workspace_root().resolve()).as_posix()


def _workspace_files() -> list[tuple[str, int]]:
    root = _workspace_root()
    if not root.exists():
        return []
    files = []
    try:
        for path in sorted(root.rglob("*")):
            if path.is_file():
                files.append((path.relative_to(root.resolve()).as_posix(), path.stat().st_size))
                if len(files) >= 50:
                    break
    except OSError:
        return []
    return files


def _load_knowledge_file() -> list[str]:
    path = _knowledge_file()
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        memories = data.get("memories") if isinstance(data, dict) else None
        if isinstance(memories, list):
            return [str(item).strip() for item in memories if isinstance(item, str) and item.strip()][:120]
    except Exception:
        pass
    return []


def _write_knowledge_file(state: dict) -> None:
    try:
        path = _knowledge_file()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({
            "memories": list(state.get("memory", [])),
            "turns": int(state.get("turns", 0) or 0),
            "updated": time.strftime("%Y-%m-%d %H:%M:%S"),
        }, indent=2, ensure_ascii=False), encoding="utf-8")
    except OSError:
        pass


_ALLOWED_FUNCS = {
    "sqrt": math.sqrt,
    "abs": abs,
    "round": round,
    "min": min,
    "max": max,
    "sin": math.sin,
    "cos": math.cos,
    "tan": math.tan,
    "log": math.log,
    "log10": math.log10,
    "exp": math.exp,
    "floor": math.floor,
    "ceil": math.ceil,
    "pow": pow,
}
_ALLOWED_CONSTANTS = {"pi": math.pi, "e": math.e}


def _safe_eval(expression: str):
    if not isinstance(expression, str) or not expression.strip():
        raise ValueError("expression is empty")
    if len(expression) > 200:
        raise ValueError("expression is too long")
    source = expression.strip().replace("^", "**")
    try:
        tree = ast.parse(source, mode="eval")
    except SyntaxError:
        raise ValueError("expression has invalid syntax")

    def evaluate(node):
        if isinstance(node, ast.Expression):
            return evaluate(node.body)
        if isinstance(node, ast.Constant) and isinstance(node.value, (int, float)) and not isinstance(node.value, bool):
            return node.value
        if isinstance(node, ast.Name) and node.id in _ALLOWED_CONSTANTS:
            return _ALLOWED_CONSTANTS[node.id]
        if isinstance(node, ast.UnaryOp) and isinstance(node.op, (ast.UAdd, ast.USub)):
            value = evaluate(node.operand)
            return value if isinstance(node.op, ast.UAdd) else -value
        if isinstance(node, ast.BinOp):
            left = evaluate(node.left)
            right = evaluate(node.right)
            if isinstance(node.op, ast.Add):
                result = left + right
            elif isinstance(node.op, ast.Sub):
                result = left - right
            elif isinstance(node.op, ast.Mult):
                result = left * right
            elif isinstance(node.op, ast.Div):
                result = left / right
            elif isinstance(node.op, ast.FloorDiv):
                result = left // right
            elif isinstance(node.op, ast.Mod):
                result = left % right
            elif isinstance(node.op, ast.Pow):
                if abs(right) > 1000:
                    raise ValueError("exponent is too large")
                result = left ** right
            else:
                raise ValueError("unsupported operator")
        elif isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in _ALLOWED_FUNCS and not node.keywords:
            args = [evaluate(arg) for arg in node.args]
            if len(args) > 6:
                raise ValueError("too many arguments")
            result = _ALLOWED_FUNCS[node.func.id](*args)
        else:
            raise ValueError("unsupported expression")
        if isinstance(result, complex):
            raise ValueError("result is not a real number")
        if isinstance(result, float) and (math.isnan(result) or math.isinf(result)):
            raise ValueError("result is not finite")
        if isinstance(result, (int, float)) and abs(result) > 1e15:
            raise ValueError("result is too large")
        return result

    try:
        value = evaluate(tree)
    except ZeroDivisionError:
        raise ValueError("division by zero")
    except (TypeError, OverflowError, ValueError) as error:
        raise ValueError(str(error) or "unsupported expression")
    if isinstance(value, float) and value.is_integer():
        return int(value)
    return value


def _format_number(value) -> str:
    if isinstance(value, float):
        return str(round(value, 10))
    return str(value)


def _execute_tool(host, state: dict, name: str, args: dict) -> str:
    tool = str(name or "").strip().lower()
    if not isinstance(args, dict):
        args = {}
    entry = ""
    try:
        if tool == "remember":
            fact = args.get("fact")
            if not isinstance(fact, str) or not fact.strip():
                entry = "remember · skipped an empty fact"
                return "Couldn't remember: the fact was empty."
            fact = fact.strip()[:MAX_MEMORY_CHARS]
            memory = state.setdefault("memory", [])
            folded = fact.casefold()
            if any(str(item).casefold() == folded for item in memory):
                entry = f"remember · already knew \"{fact[:80]}\""
                return f"Already remembered: {fact}"
            memory.append(fact)
            if len(memory) > 120:
                del memory[:-120]
            _write_knowledge_file(state)
            entry = f"remember · learned \"{fact[:90]}\""
            return f"Remembered: {fact}"
        if tool == "recall":
            query = args.get("query")
            query = query.strip() if isinstance(query, str) else ""
            if not query:
                entry = "recall · skipped an empty query"
                return "Couldn't recall: the query was empty."
            terms = [t for t in re.split(r"[^\w']+", query.casefold()) if len(t) > 1] or [query.casefold()]
            matches: list[str] = []
            for fact in reversed(state.get("memory", [])):
                if any(term in str(fact).casefold() for term in terms):
                    matches.append("Long-term memory: " + str(fact))
            for message in reversed(state.get("messages", [])[-24:]):
                content = str(message.get("content", ""))
                if any(term in content.casefold() for term in terms):
                    role = "You said" if message.get("role") == "user" else "Companion said"
                    matches.append(f"{role}: {content[:240]}")
            for relpath, _size in _workspace_files():
                if any(term in relpath.casefold() for term in terms):
                    matches.append("Workspace file: " + relpath)
            deduped = []
            for item in matches:
                if item not in deduped:
                    deduped.append(item)
            entry = f"recall · \"{query[:60]}\" → {len(deduped)} match(es)"
            if not deduped:
                return f"No memories, conversation lines or workspace files matched: {query}"
            return "Relevant knowledge:\n" + "\n".join(f"- {item}" for item in deduped[:6])
        if tool == "calculate":
            expression = args.get("expression")
            if not isinstance(expression, str):
                raise ValueError("expression must be text")
            value = _safe_eval(expression)
            rendered = _format_number(value)
            entry = f"calculate · {expression.strip()[:70]} = {rendered}"
            return f"Result: {rendered}"
        if tool == "write_file":
            relpath = args.get("path")
            content = args.get("content")
            if not isinstance(content, str):
                raise ValueError("content must be text")
            if len(content) > MAX_FILE_CHARS:
                raise ValueError(f"content exceeds {MAX_FILE_CHARS} characters")
            target = _safe_workspace_path(relpath)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content, encoding="utf-8")
            rel = _display_path(target)
            entry = f"write_file · {rel} ({len(content)} chars)"
            return f"Wrote {len(content)} characters to {rel}"
        if tool == "read_file":
            target = _safe_workspace_path(args.get("path"))
            if not target.is_file():
                raise ValueError(f"file not found: {_display_path(target) if target.exists() else str(args.get('path'))}")
            content = target.read_text(encoding="utf-8", errors="replace")
            rel = _display_path(target)
            entry = f"read_file · {rel} ({len(content)} chars)"
            trimmed = content[:MAX_READ_CHARS]
            suffix = "\n… (truncated)" if len(content) > MAX_READ_CHARS else ""
            return f"Contents of {rel}:\n{trimmed}{suffix}"
        if tool == "list_files":
            files = _workspace_files()
            entry = f"list_files · {len(files)} file(s)"
            if not files:
                return "Workspace is empty."
            return "Workspace files:\n" + "\n".join(f"- {rel} ({size} bytes)" for rel, size in files)
        entry = f"{tool[:30] or 'tool'} · unknown tool"
        return f"Unknown tool: {tool or '(empty)'}. Available tools: {', '.join(TOOL_NAMES)}."
    except (ValueError, OSError) as error:
        entry = f"{tool[:30] or 'tool'} · failed: {str(error)[:80]}"
        return f"Tool error ({tool}): {error}"
    finally:
        activity = state.setdefault("activity", [])
        activity.append(entry[:140])
        if len(activity) > MAX_ACTIVITY_ENTRIES:
            del activity[:-MAX_ACTIVITY_ENTRIES]
        _render_knowledge_ui(host, state)


# --------------------------------------------------------------------------
# Tool-call parsing and prompt context
# --------------------------------------------------------------------------

def _parse_tool_call(raw: str):
    if not isinstance(raw, str):
        return None
    text = raw.strip()
    if text.startswith("```"):
        text = re.sub(r"^```(?:json)?\s*", "", text)
        text = re.sub(r"\s*```$", "", text).strip()
    if not text.startswith("{"):
        return None
    try:
        obj = json.loads(text)
    except Exception:
        return None
    if not isinstance(obj, dict):
        return None
    name = obj.get("tool") or obj.get("name")
    if not isinstance(name, str) or not name.strip():
        return None
    args = obj.get("args", obj.get("arguments", {}))
    if args is None:
        args = {}
    if not isinstance(args, dict):
        return None
    return name.strip(), args


def _looks_like_tool(buffer: str) -> bool:
    stripped = buffer.lstrip()
    if not stripped:
        return False
    return stripped.startswith("{") or stripped.startswith("```") or stripped.startswith("[")


def _system_prompt(state: dict) -> str:
    memory = state.get("memory", [])
    if memory:
        memory_block = "\n".join(f"- {item}" for item in memory[-40:])
    else:
        memory_block = "(nothing learned yet)"
    files = _workspace_files()
    if files:
        file_block = "\n".join(f"- {rel} ({size} bytes)" for rel, size in files[:20])
    else:
        file_block = "(workspace is empty)"
    return (
        SYSTEM_PROMPT
        + "\n\nCurrent date: " + time.strftime("%Y-%m-%d")
        + "\n\nLong-term memory (what you have learned so far):\n" + memory_block
        + "\n\nWorkspace files:\n" + file_block
    )


def _build_model_messages(state: dict) -> list[dict]:
    messages = [{"role": "system", "content": _system_prompt(state)}]
    history = state.get("messages", [])
    if isinstance(history, list):
        for message in history[-MAX_CONTEXT_MESSAGES:]:
            if not isinstance(message, dict):
                continue
            role = message.get("role")
            content = message.get("content")
            if role in ("user", "assistant") and isinstance(content, str) and content.strip():
                messages.append({"role": role, "content": content[-4000:]})
    for item in _RT.get("working", []):
        messages.append(item)
    return messages


def _short_model(model: str) -> str:
    if not model:
        return "DeepSeek"
    tail = model.split("/")[-1]
    return tail if len(tail) <= 28 else tail[:25] + "…"


def _meta_for(model: str, latency_ms: int, ttfb_ms: int = 0) -> str:
    short = _short_model(model)
    latency = int(latency_ms or 0)
    if latency:
        return f"{short} · {latency} ms"
    return short


# --------------------------------------------------------------------------
# UI projection
# --------------------------------------------------------------------------

def _desired_status(state: dict):
    if state.get("error"):
        return str(state["error"]), "DeepSeek unavailable"
    messages = state.get("messages", [])
    if isinstance(messages, list) and messages and isinstance(messages[-1], dict) and messages[-1].get("role") == "user":
        return "That reply was interrupted — send a message to keep going.", "Interrupted"
    if not messages:
        return "Say hello — or tell me what you'd like to explore.", str(state.get("metaText") or "Ready")
    return "Ready — what shall we explore next?", str(state.get("metaText") or "Ready")


def _transcript_text(state: dict, streaming: str = "") -> str:
    blocks: list[str] = []
    if streaming:
        blocks.append("Companion:\n" + streaming)
    messages = state.get("messages", [])
    if not isinstance(messages, list):
        messages = []
    for message in reversed(messages[-DISPLAY_MESSAGES:]):
        if not isinstance(message, dict):
            continue
        role = "You" if message.get("role") == "user" else "Companion"
        content = str(message.get("content", "")).strip()
        if content:
            blocks.append(f"{role}:\n{content}")
    return "\n\n".join(blocks)


def _memory_text(state: dict) -> str:
    memory = state.get("memory", [])
    if not isinstance(memory, list) or not memory:
        return ""
    return "\n".join(f"• {item}" for item in reversed(memory[-40:]))


def _activity_text(state: dict) -> str:
    activity = state.get("activity", [])
    if not isinstance(activity, list) or not activity:
        return ""
    return "\n".join(f"• {item}" for item in reversed(activity[-40:]))


def _render_transcript(host, state: dict, streaming: str = "") -> None:
    host.request("setText", node="transcript", text=_transcript_text(state, streaming), notify=False)


def _refresh_workspace_ui(host, state: dict) -> None:
    files = _workspace_files()
    names = [rel for rel, _size in files]
    if len(names) > 2:
        listing = ", ".join(names[:2]) + "…"
    else:
        listing = ", ".join(names)
    noun = "file" if len(files) == 1 else "files"
    text = f"Workspace: {len(files)} {noun}" + (f" · {listing}" if listing else "")
    state["workspaceLabelText"] = text
    host.request("setText", node="workspace-label", text=text)


def _render_knowledge_ui(host, state: dict) -> None:
    host.request("setText", node="memory-view", text=_memory_text(state), notify=False)
    memory = state.get("memory", [])
    count = len(memory) if isinstance(memory, list) else 0
    host.request("setText", node="memory-count", text=f"{count} memor{'y' if count == 1 else 'ies'}")
    host.request("setText", node="activity-view", text=_activity_text(state), notify=False)
    activity = state.get("activity", [])
    actions = len(activity) if isinstance(activity, list) else 0
    host.request("setText", node="activity-count", text=f"{actions} action{'s' if actions != 1 else ''}")
    _refresh_workspace_ui(host, state)


def _focus_composer(host, state: dict) -> None:
    draft = state.get("draft", "")
    if not isinstance(draft, str):
        draft = ""
    host.request("setSelection", node="composer", start=len(draft), end=len(draft))


def _render_status(host, state: dict, status: str, meta: str | None = None) -> None:
    state["statusText"] = status
    host.request("setText", node="status", text=status)
    if meta is not None:
        state["metaText"] = meta
    host.request("setText", node="meta", text=str(state.get("metaText", "") or "Ready"))


def _set_status(host, state: dict, status: str, meta: str | None = None) -> None:
    state["statusText"] = status
    host.request("setText", node="status", text=status)
    if meta is not None:
        state["metaText"] = meta
    host.request("setText", node="meta", text=str(state.get("metaText", "") or "Ready"))


def _render_turn_count(host, state: dict) -> None:
    host.request("setText", node="turn-count", text=f"Turn {int(state.get('turns', 0) or 0)}")


def _restore_ui(host, state: dict) -> None:
    state["draft"] = state.get("draft", "") if isinstance(state.get("draft", ""), str) else ""
    if host.request("getText", node="composer")["text"] != state["draft"]:
        host.request("setText", node="composer", text=state["draft"], notify=False)
    host.request("setSelection", node="composer", start=len(state["draft"]), end=len(state["draft"]))
    for node in ("composer", "transcript", "memory-view", "activity-view"):
        host.request("setWordWrap", node=node, wrap=True)
    preview = _RT.get("streamShown", "") if _RT.get("active") else ""
    _render_transcript(host, state, preview)
    _render_turn_count(host, state)
    _render_knowledge_ui(host, state)
    if _RT.get("active"):
        status = state.get("statusText") or "Thinking…"
        meta = state.get("metaText") or "Thinking…"
        state["statusText"] = status
        state["metaText"] = meta
        host.request("setText", node="status", text=status)
        host.request("setText", node="meta", text=meta)
    else:
        status, meta = _desired_status(state)
        _set_status(host, state, status, meta)


# --------------------------------------------------------------------------
# Model turn state machine (ticked by the hidden pulse canvas)
# --------------------------------------------------------------------------

def _cancel_active() -> str:
    """Cancel any in-flight model call and return the partial buffer."""
    with _STREAM_LOCK:
        partial = _STREAM["buffer"] if _STREAM["callId"] == _RT.get("callId", 0) else ""
        _RT["callId"] = int(_RT.get("callId", 0)) + 1
        _STREAM.update(callId=_RT["callId"], buffer="", done=False, error="", model="", ttfbMs=0, latencyMs=0)
    _RT.update(active=False, phase="idle", working=[], steps=0, streamShown="")
    return partial or ""


def _begin_call(host, state: dict) -> None:
    messages = _build_model_messages(state)
    call_id = int(_RT.get("callId", 0)) + 1
    _RT["callId"] = call_id
    with _STREAM_LOCK:
        _STREAM.update(callId=call_id, buffer="", done=False, error="", model="", ttfbMs=0, latencyMs=0)
    _RT.update(active=True, phase="thinking", streamShown="", startedAt=time.monotonic())
    steps = int(_RT.get("steps", 0))
    if steps:
        _set_status(host, state, f"Working with tools — step {steps + 1} of {MAX_TOOL_STEPS}…", "Thinking…")
    else:
        _set_status(host, state, "Thinking…", "Contacting DeepSeek…")
    threading.Thread(target=_call_worker, args=(call_id, messages), daemon=True).start()


def _fail_turn(host, state: dict, error: str) -> None:
    _RT.update(active=False, phase="idle", working=[], steps=0, streamShown="")
    state["error"] = str(error)
    _render_transcript(host, state, "")
    _set_status(host, state, state["error"], "DeepSeek unavailable")


def _pump(host, state: dict) -> None:
    if not _RT.get("active"):
        return
    call_id = int(_RT.get("callId", 0))
    with _STREAM_LOCK:
        if _STREAM["callId"] != call_id:
            return
        buf = _STREAM["buffer"]
        done = _STREAM["done"]
        error = _STREAM["error"]
        model = _STREAM["model"]
        latency_ms = int(_STREAM["latencyMs"] or 0)
        ttfb_ms = int(_STREAM["ttfbMs"] or 0)
    if not done:
        if buf and not _looks_like_tool(buf):
            if buf != _RT.get("streamShown", ""):
                _RT["streamShown"] = buf
                if _RT.get("phase") != "streaming":
                    _RT["phase"] = "streaming"
                    meta = f"{_short_model(model)} · streaming" if model else "Streaming…"
                    _set_status(host, state, "Streaming…", meta)
                _render_transcript(host, state, buf)
        elif buf and _RT.get("phase") in ("thinking", "streaming"):
            _RT["phase"] = "planning"
            if _RT.get("streamShown"):
                _RT["streamShown"] = ""
                _render_transcript(host, state, "")
            meta = f"{_short_model(model)} · choosing a tool" if model else "Choosing a tool…"
            _set_status(host, state, "Choosing a tool…", meta)
        return

    _RT.update(active=False, phase="idle", streamShown="")
    raw = buf.strip()
    if error:
        _fail_turn(host, state, error)
        return
    tool = _parse_tool_call(raw)
    if tool is not None:
        name, args = tool
        result = _execute_tool(host, state, name, args)
        _RT["working"].append({"role": "assistant", "content": raw})
        _RT["working"].append({
            "role": "user",
            "content": (
                f"TOOL RESULT ({name}):\n{result}\n\n"
                "Continue. If another tool is needed, reply with ONLY the JSON tool call; "
                "otherwise give the user your final reply as plain prose."
            ),
        })
        _RT["steps"] = int(_RT.get("steps", 0)) + 1
        if _RT["steps"] >= MAX_TOOL_STEPS:
            state.setdefault("messages", []).append({
                "role": "assistant",
                "content": "I paused after several tool steps — tell me to continue and I'll pick up where I left off.",
            })
            state["turns"] = int(state.get("turns", 0) or 0) + 1
            _RT["working"] = []
            _RT["steps"] = 0
            _render_transcript(host, state, "")
            _render_turn_count(host, state)
            _set_status(host, state, "Paused after several tool steps — tell me to continue.", "Tool limit reached")
            return
        _begin_call(host, state)
        return
    if not raw:
        _fail_turn(host, state, "DeepSeek returned an empty response — try again.")
        return
    state.setdefault("messages", []).append({"role": "assistant", "content": raw})
    state["turns"] = int(state.get("turns", 0) or 0) + 1
    state["error"] = ""
    used_model = model or state.get("lastModel", "")
    state["lastModel"] = used_model
    state["lastLatencyMs"] = latency_ms
    _RT["working"] = []
    _RT["steps"] = 0
    _render_transcript(host, state, "")
    _render_turn_count(host, state)
    _set_status(host, state, "Ready — what shall we explore next?", _meta_for(used_model, latency_ms, ttfb_ms))


# --------------------------------------------------------------------------
# User actions
# --------------------------------------------------------------------------

def _send_message(host, state: dict) -> None:
    if _RT.get("active"):
        _set_status(host, state, "Still working — press Stop or wait for me to finish.", "Busy")
        _focus_composer(host, state)
        return
    text = host.request("getText", node="composer")["text"].strip()
    if not text:
        _set_status(host, state, "Type a message first — I'm listening.", state.get("metaText", "Ready"))
        _focus_composer(host, state)
        return
    host.request("setText", node="composer", text="", notify=False)
    host.request("setSelection", node="composer", start=0, end=0)
    state["draft"] = ""
    state.setdefault("messages", []).append({"role": "user", "content": text})
    state["error"] = ""
    _RT["working"] = []
    _RT["steps"] = 0
    _RT["streamShown"] = ""
    _render_transcript(host, state, "")
    _begin_call(host, state)
    _focus_composer(host, state)


def _stop_turn(host, state: dict) -> None:
    if not _RT.get("active"):
        _set_status(host, state, "Nothing is running — type a message whenever you're ready.", state.get("metaText", "Ready"))
        _focus_composer(host, state)
        return
    partial = _cancel_active().strip()
    if partial and not _looks_like_tool(partial):
        state.setdefault("messages", []).append({"role": "assistant", "content": partial + "\n\n[stopped]"})
        state["turns"] = int(state.get("turns", 0) or 0) + 1
        _render_turn_count(host, state)
    _render_transcript(host, state, "")
    _set_status(host, state, "Stopped — your conversation is saved.", "Stopped")
    _focus_composer(host, state)


def _new_chat(host, state: dict) -> None:
    _cancel_active()
    state["messages"] = []
    state["turns"] = 0
    state["error"] = ""
    state["draft"] = ""
    host.request("setText", node="composer", text="", notify=False)
    host.request("setSelection", node="composer", start=0, end=0)
    _render_transcript(host, state, "")
    _render_turn_count(host, state)
    _set_status(host, state, "Fresh conversation — I still remember what I've learned.", "Ready")
    _focus_composer(host, state)


def _handle_change(host, state: dict, event) -> None:
    if event.get("node") != "composer":
        return
    text = host.request("getText", node="composer")["text"]
    state["draft"] = text


def _handle_action(host, state: dict, action: str) -> None:
    if action == "send":
        _send_message(host, state)
    elif action == "stop":
        _stop_turn(host, state)
    elif action == "new-chat":
        _new_chat(host, state)
    else:
        return


# --------------------------------------------------------------------------
# Controller callbacks
# --------------------------------------------------------------------------

def _sanitize_state(state: dict) -> None:
    messages = state.get("messages")
    clean_messages = []
    if isinstance(messages, list):
        for message in messages:
            if not isinstance(message, dict):
                continue
            role = message.get("role")
            content = message.get("content")
            if role in ("user", "assistant") and isinstance(content, str) and content.strip():
                clean_messages.append({"role": role, "content": content})
    state["messages"] = clean_messages
    for key in ("memory", "activity"):
        values = state.get(key)
        clean = []
        if isinstance(values, list):
            for item in values:
                if isinstance(item, str) and item.strip():
                    clean.append(item.strip())
        state[key] = clean
    if not state["memory"]:
        restored = _load_knowledge_file()
        if restored:
            state["memory"] = restored
    state["turns"] = int(state.get("turns", 0) or 0) if isinstance(state.get("turns", 0), (int, float)) else 0
    if not isinstance(state.get("draft", ""), str):
        state["draft"] = ""
    state["error"] = state.get("error", "") if isinstance(state.get("error", ""), str) else ""
    state["metaText"] = state.get("metaText", "Ready") if isinstance(state.get("metaText", ""), str) else "Ready"


def _reset_runtime() -> None:
    with _STREAM_LOCK:
        _STREAM.update(callId=0, buffer="", done=False, error="", model="", ttfbMs=0, latencyMs=0)
    _RT.update(active=False, phase="idle", callId=0, working=[], steps=0, streamShown="", startedAt=0.0)


def restore(host, state):
    _sanitize_state(state)
    _reset_runtime()
    _restore_ui(host, state)


def on_scene_reloaded(host, state):
    _sanitize_state(state)
    _restore_ui(host, state)


def handle(host, state, event):
    kind = event.get("event")
    if kind == "tick":
        _pump(host, state)
    elif kind == "action":
        _handle_action(host, state, str(event.get("action", "")))
    elif kind == "editor" and event.get("node") == "composer" and event.get("kind") == "change":
        _handle_change(host, state, event)
