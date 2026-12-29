"""DeepSeek autocomplete controller for Aurora Host.

The shared host owns the window, Vulkan rendering, layout and the native text
editor. This controller owns the draft, debounced DeepSeek chat-completion
requests and suggestion acceptance. Provider configuration is read at request
time from Aurora OpenCode Pro's settings.json; API keys never enter app state,
the UI or logs.
"""
from __future__ import annotations

import json
import os
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

MODES = ("word", "sentence", "paragraph")
DEBOUNCE_SECONDS = 0.28
MAX_CONTEXT_CHARS = 2400
MAX_SUGGESTION_CHARS = 900
REQUEST_TIMEOUT = 15.0
SESSION_ID = "aurora-autocomplete-editor"

SYSTEM_PROMPT = (
    "You are an inline autocomplete engine inside a text editor. Continue the "
    "text the user is writing in the same language, tone and style. Return ONLY "
    "the exact text to insert at the cursor, with no quotes, no explanation, and "
    "no repetition of existing text. Include one leading space when the "
    "continuation starts a new word after the draft, and omit it when it "
    "continues the current word. Write at most one short paragraph."
)

_LOCK = threading.Lock()
_RUNTIME = {"job": None, "result": None, "latestId": 0, "staleCursors": []}


class SuggestionError(Exception):
    """A human-readable failure while asking DeepSeek for a suggestion."""


# --------------------------------------------------------------------------
# Provider configuration (Aurora OpenCode Pro settings)
# --------------------------------------------------------------------------

def _settings_path() -> Path:
    override = os.environ.get("AURORA_AUTOCOMPLETE_SETTINGS", "").strip()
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
        raise SuggestionError(
            "Aurora OpenCode Pro settings weren't found — configure DeepSeek there."
        )
    except Exception:
        raise SuggestionError(
            "Aurora OpenCode Pro settings couldn't be read — check the settings file."
        )
    if not isinstance(settings, dict):
        raise SuggestionError("Aurora OpenCode Pro settings weren't understood.")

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
        return 4.0
    return REQUEST_TIMEOUT


def _post_completion(candidate: dict, context: str) -> tuple[str, int]:
    base = candidate["baseUrl"]
    host = (urllib.parse.urlparse(base).hostname or "").lower()
    headers = {
        "Authorization": "Bearer " + candidate["apiKey"],
        "Content-Type": "application/json",
        "Accept": "application/json",
        "User-Agent": "aurora-opencode/0.66.9",
    }
    if "opencode.ai" in host:
        headers["x-opencode-session"] = SESSION_ID
    elif "commandcode.ai" in host:
        headers["CommandCode-Session-Id"] = SESSION_ID
    body = {
        "model": candidate["model"],
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": context},
        ],
        "max_tokens": 240,
        "temperature": 0.2,
        "stream": False,
    }
    request = urllib.request.Request(
        base + "/chat/completions",
        data=json.dumps(body).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    started = time.monotonic()
    try:
        with urllib.request.urlopen(request, timeout=_timeout_for(candidate)) as response:
            raw = response.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as error:
        code = error.code
        if code in (401, 403):
            raise SuggestionError("DeepSeek rejected the key — check Aurora OpenCode Pro.")
        if code == 429:
            raise SuggestionError("DeepSeek is rate-limited — try again in a moment.")
        if code == 400:
            raise SuggestionError("DeepSeek couldn't use the active model — check Aurora OpenCode Pro.")
        raise SuggestionError(f"DeepSeek returned an error (HTTP {code}).")
    except (urllib.error.URLError, TimeoutError, OSError):
        raise SuggestionError("Can't reach DeepSeek — check your connection and try again.")
    latency_ms = int((time.monotonic() - started) * 1000)
    try:
        payload = json.loads(raw)
        message = payload["choices"][0]["message"]
        content = message.get("content") or ""
    except Exception:
        raise SuggestionError("DeepSeek sent an unexpected response.")
    if isinstance(content, list):
        content = "".join(
            str(part.get("text", "")) for part in content if isinstance(part, dict)
        )
    if not isinstance(content, str):
        content = ""
    return content, latency_ms


def _prepare_suggestion(raw: str, prefix: str) -> str:
    """Normalize model output into exact insertion text for the caret."""
    raw_text = (raw or "").replace("\r\n", "\n").replace("\r", "\n")
    had_leading_space = bool(raw_text[:1].isspace())
    text = raw_text.strip()
    if not text:
        return ""
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "\"'":
        inner = text[1:-1]
        if text[0] not in inner:
            text = inner.strip()
    if not text:
        return ""
    tail = prefix[-120:]
    for size in range(min(len(tail), len(text)), 12, -1):
        if tail.endswith(text[:size]):
            text = text[size:].lstrip()
            break
    if not text:
        return ""
    if prefix and not prefix[-1].isspace():
        first = text[0]
        if had_leading_space or (first.isalpha() and first.isupper()):
            if first not in " \t\n.,;:!?)]}…":
                text = " " + text
    if len(text) > MAX_SUGGESTION_CHARS:
        text = text[:MAX_SUGGESTION_CHARS].rstrip()
    return text


def _fetch_suggestion(text: str, cursor: int) -> dict:
    prefix = text[: max(0, min(cursor, len(text)))]
    if not prefix.strip():
        raise SuggestionError("Start typing — DeepSeek suggests what comes next.")
    candidates = _provider_candidates()
    if not candidates:
        raise SuggestionError("Aurora OpenCode Pro has no DeepSeek provider configured.")
    context = prefix[-MAX_CONTEXT_CHARS:]
    last_error = "DeepSeek couldn't suggest anything right now."
    for candidate in candidates:
        try:
            raw, latency_ms = _post_completion(candidate, context)
        except SuggestionError as error:
            last_error = str(error)
            continue
        suggestion = _prepare_suggestion(raw, prefix)
        if suggestion:
            return {
                "suggestion": suggestion,
                "model": candidate["model"],
                "latencyMs": latency_ms,
            }
        last_error = "DeepSeek returned an empty suggestion — keep typing."
    raise SuggestionError(last_error)


def _worker(job: dict) -> None:
    try:
        result = _fetch_suggestion(job["text"], job["cursor"])
        payload = {
            "id": job["id"],
            "text": job["text"],
            "cursor": job["cursor"],
            "ok": True,
            **result,
        }
    except SuggestionError as error:
        payload = {
            "id": job["id"],
            "text": job["text"],
            "cursor": job["cursor"],
            "ok": False,
            "error": str(error),
        }
    except Exception:
        payload = {
            "id": job["id"],
            "text": job["text"],
            "cursor": job["cursor"],
            "ok": False,
            "error": "Something went wrong while asking DeepSeek for a suggestion.",
        }
    with _LOCK:
        # A stale request must never overwrite the newest job's result slot.
        if payload["id"] == _RUNTIME.get("latestId"):
            _RUNTIME["result"] = payload


# --------------------------------------------------------------------------
# Suggestion chunking
# --------------------------------------------------------------------------

def _take_chunk(suggestion: str, mode: str) -> tuple[str, str]:
    if not suggestion:
        return "", ""
    if mode == "word":
        match = re.match(r"\s*\S+", suggestion)
        if not match:
            return suggestion, ""
        end = match.end()
        return suggestion[:end], suggestion[end:]
    if mode == "sentence":
        match = re.search(r"[.!?…]+[\"')\]]*(?:\s+|$)", suggestion, re.S)
        if match and match.end() > 0:
            end = match.end()
            return suggestion[:end], suggestion[end:]
        return _take_chunk(suggestion, "paragraph")
    match = re.search(r"\n\s*\n", suggestion)
    if match:
        end = match.end()
        return suggestion[:end], suggestion[end:]
    return suggestion, ""


# --------------------------------------------------------------------------
# UI projection
# --------------------------------------------------------------------------

def _short_model(model: str) -> str:
    if not model:
        return "DeepSeek"
    tail = model.split("/")[-1]
    return tail if len(tail) <= 28 else tail[:25] + "…"


def _schedule(state: dict, delay: float = DEBOUNCE_SECONDS) -> None:
    with _LOCK:
        _RUNTIME["latestId"] += 1
        _RUNTIME["job"] = {
            "id": _RUNTIME["latestId"],
            "text": state.get("text", ""),
            "cursor": int(state.get("cursor", 0)),
            "due": time.monotonic() + max(0.0, delay),
            "started": False,
        }


def _cancel_job() -> None:
    with _LOCK:
        _RUNTIME["latestId"] += 1
        _RUNTIME["job"] = None


def _remember_cursor(cursor: int, anchor: int, length: int, ttl: float = 3.0) -> None:
    """Ignore a known, already-superseded cursor event from a programmatic edit."""
    with _LOCK:
        _RUNTIME["staleCursors"].append({
            "cursor": int(cursor),
            "anchor": int(anchor),
            "length": int(length),
            "until": time.monotonic() + ttl,
        })


def _set_status(host, state: dict, status: str, meta: str | None = None) -> None:
    state["statusText"] = status
    host.request("setText", node="status", text=status)
    if meta is not None:
        state["metaText"] = meta
        host.request("setText", node="suggestion-meta", text=meta)


def _set_ghost(host, state: dict, text: str) -> None:
    state["ghostText"] = text
    host.request("setText", node="ghost", text=text, notify=False)


def _clear_suggestion(host, state: dict) -> None:
    state["suggestion"] = ""
    state["suggestionText"] = ""
    state["suggestionCursor"] = -1
    state["error"] = ""
    _set_ghost(host, state, "")


def _set_accept_enabled(host, enabled: bool) -> None:
    host.request("setEnabled", node="accept-button", enabled=enabled)


def _valid_suggestion(state: dict) -> bool:
    return (
        bool(state.get("suggestion"))
        and state.get("suggestionText") == state.get("text", "")
        and state.get("suggestionCursor") == int(state.get("cursor", -1))
    )


def _meta_for(state: dict) -> str:
    model = _short_model(state.get("model", ""))
    latency = int(state.get("latencyMs", 0) or 0)
    return f"{model} · {latency} ms" if latency else model


def _tab_insert_start(old_text, old_cursor, old_anchor, new_text, cursor, anchor):
    """Return where the host inserted Tab's four spaces, or None."""
    start = min(old_cursor, old_anchor)
    end = max(old_cursor, old_anchor)
    if start < 0 or end > len(old_text):
        return None
    if new_text == old_text[:start] + "    " + old_text[end:]:
        return start
    return None


def _focus_editor(host, state: dict) -> None:
    start = int(state.get("anchor", state.get("cursor", 0)))
    cursor = int(state.get("cursor", 0))
    text = state.get("text", "")
    start = max(0, min(start, len(text)))
    cursor = max(0, min(cursor, len(text)))
    host.request("setSelection", node="editor", start=start, end=cursor)


def _pump(host, state: dict) -> None:
    now = time.monotonic()
    with _LOCK:
        result = _RUNTIME["result"]
        _RUNTIME["result"] = None
        job = _RUNTIME["job"]
        latest = _RUNTIME["latestId"]
    if result is not None and result.get("id") == latest:
        with _LOCK:
            current = _RUNTIME.get("job")
            if current is not None and current.get("id") == latest:
                _RUNTIME["job"] = None
        if (
            result.get("text") == state.get("text", "")
            and result.get("cursor") == int(state.get("cursor", 0))
        ):
            if result.get("ok"):
                suggestion = result.get("suggestion", "")
                state["suggestion"] = suggestion
                state["suggestionText"] = state.get("text", "")
                state["suggestionCursor"] = int(state.get("cursor", 0))
                state["model"] = result.get("model", "")
                state["latencyMs"] = int(result.get("latencyMs", 0) or 0)
                state["error"] = ""
                _set_ghost(host, state, suggestion.strip())
                _set_accept_enabled(host, True)
                mode = state.get("mode", "word")
                _set_status(host, state, f"Ready — Tab accepts the next {mode}.", _meta_for(state))
            else:
                _clear_suggestion(host, state)
                _set_accept_enabled(host, False)
                state["error"] = result.get("error", "DeepSeek couldn't suggest anything right now.")
                _set_status(host, state, state["error"], "DeepSeek unavailable")
    with _LOCK:
        job = _RUNTIME["job"]
        if job is not None and not job.get("started") and now >= job["due"]:
            job["started"] = True
            _RUNTIME["latestId"] = job["id"]
            latest = job["id"]
            threading.Thread(target=_worker, args=(dict(job),), daemon=True).start()


# --------------------------------------------------------------------------
# Controller callbacks
# --------------------------------------------------------------------------

def restore(host, state):
    text = state.get("text", "")
    if not isinstance(text, str):
        text = ""
    cursor = state.get("cursor", len(text))
    if not isinstance(cursor, int) or cursor < 0 or cursor > len(text):
        cursor = len(text)
    anchor = state.get("anchor", cursor)
    if not isinstance(anchor, int) or anchor < 0 or anchor > len(text):
        anchor = cursor
    mode = state.get("mode", "word")
    if mode not in MODES:
        mode = "word"
    state["text"], state["cursor"], state["anchor"], state["mode"] = text, cursor, anchor, mode
    try:
        state["accepted"] = int(state.get("accepted", 0) or 0)
    except (TypeError, ValueError):
        state["accepted"] = 0

    if host.request("getText", node="editor")["text"] != text:
        host.request("setText", node="editor", text=text, notify=False)
    editor_state = host.request("getEditorState", node="editor")
    if int(editor_state["cursor"]) != cursor or int(editor_state["anchor"]) != anchor:
        host.request("setSelection", node="editor", start=anchor, end=cursor)
    host.request("setWordWrap", node="editor", wrap=True)
    host.request("setWordWrap", node="ghost", wrap=True)
    for name in MODES:
        host.request("setChrome", node=f"mode-{name}", active=(name == mode))
    host.request("setText", node="accepted-count", text=f"{state['accepted']} accepted")

    suggestion = state.get("suggestion", "")
    if (
        not isinstance(suggestion, str)
        or not suggestion
        or state.get("suggestionText") != text
        or state.get("suggestionCursor") != cursor
    ):
        suggestion = ""
        state["suggestion"] = ""
        state["suggestionText"] = ""
        state["suggestionCursor"] = -1
    host.request("setText", node="ghost", text=suggestion.strip(), notify=False)
    state["ghostText"] = suggestion.strip()
    _set_accept_enabled(host, bool(suggestion))

    with _LOCK:
        _RUNTIME["job"] = None
        _RUNTIME["result"] = None
        _RUNTIME["staleCursors"] = []

    if suggestion:
        _set_status(host, state, f"Ready — Tab accepts the next {mode}.", _meta_for(state))
    elif state.get("error"):
        _set_status(host, state, str(state["error"]), "DeepSeek unavailable")
    elif text.strip():
        _set_status(host, state, "DeepSeek is thinking…", "Thinking…")
        _schedule(state, delay=0.12)
    else:
        _set_status(
            host, state,
            "Start typing — DeepSeek suggests what comes next.",
            "Waiting for your draft",
        )
    _focus_editor(host, state)


def _accept(host, state, mode=None):
    selected = mode if mode in MODES else state.get("mode", "word")
    suggestion = state.get("suggestion", "")
    current_text = host.request("getText", node="editor")["text"]
    editor_state = host.request("getEditorState", node="editor")
    cursor = int(editor_state["cursor"])
    if (
        not suggestion
        or current_text != state.get("suggestionText", "")
        or cursor != state.get("suggestionCursor", -1)
    ):
        if suggestion:
            _clear_suggestion(host, state)
            _set_accept_enabled(host, False)
        _set_status(
            host, state,
            "No suggestion to accept yet — keep typing."
            if current_text.strip()
            else "Start typing — DeepSeek suggests what comes next.",
        )
        return False
    chunk, rest = _take_chunk(suggestion, selected)
    if not chunk:
        _clear_suggestion(host, state)
        _set_accept_enabled(host, False)
        _set_status(host, state, "No suggestion to accept yet — keep typing.")
        return False
    new_text = current_text[:cursor] + chunk + current_text[cursor:]
    new_cursor = cursor + len(chunk)
    host.request("setText", node="editor", text=new_text, notify=False)
    host.request("setSelection", node="editor", start=new_cursor, end=new_cursor)
    state["text"], state["cursor"], state["anchor"] = new_text, new_cursor, new_cursor
    state["accepted"] = int(state.get("accepted", 0)) + 1
    state["error"] = ""
    host.request("setText", node="accepted-count", text=f"{state['accepted']} accepted")
    if rest.strip():
        state["suggestion"] = rest
        state["suggestionText"] = new_text
        state["suggestionCursor"] = new_cursor
        _set_ghost(host, state, rest.strip())
        _set_accept_enabled(host, True)
        _set_status(host, state, f"Accepted — Tab again for the next {selected}.")
    else:
        _clear_suggestion(host, state)
        _set_accept_enabled(host, False)
        if new_text.strip():
            _set_status(host, state, "Accepted — DeepSeek is thinking ahead…", "Thinking…")
            _schedule(state, delay=0.08)
        else:
            _set_status(
                host, state,
                "Start typing — DeepSeek suggests what comes next.",
                "Waiting for your draft",
            )
    return True


def _handle_tab(host, state, old_text, old_cursor, old_anchor) -> None:
    suggestion = state.get("suggestion", "")
    valid = (
        bool(suggestion)
        and old_anchor == old_cursor
        and state.get("suggestionText") == old_text
        and state.get("suggestionCursor") == old_cursor
    )
    if valid:
        chunk, rest = _take_chunk(suggestion, state.get("mode", "word"))
        if chunk:
            new_text = old_text[:old_cursor] + chunk + old_text[old_cursor:]
            new_cursor = old_cursor + len(chunk)
            host.request("setText", node="editor", text=new_text, notify=False)
            host.request("setSelection", node="editor", start=new_cursor, end=new_cursor)
            state["text"], state["cursor"], state["anchor"] = new_text, new_cursor, new_cursor
            state["accepted"] = int(state.get("accepted", 0)) + 1
            state["error"] = ""
            host.request("setText", node="accepted-count", text=f"{state['accepted']} accepted")
            if rest.strip():
                state["suggestion"] = rest
                state["suggestionText"] = new_text
                state["suggestionCursor"] = new_cursor
                _set_ghost(host, state, rest.strip())
                _set_accept_enabled(host, True)
                _set_status(
                    host, state,
                    f"Accepted — Tab again for the next {state.get('mode', 'word')}.",
                )
            else:
                _clear_suggestion(host, state)
                _set_accept_enabled(host, False)
                if new_text.strip():
                    _set_status(host, state, "Accepted — DeepSeek is thinking ahead…", "Thinking…")
                    _schedule(state, delay=0.08)
                else:
                    _set_status(
                        host, state,
                        "Start typing — DeepSeek suggests what comes next.",
                        "Waiting for your draft",
                    )
            return

    # No usable suggestion: remove the four spaces the host editor inserted for Tab.
    if suggestion:
        _clear_suggestion(host, state)
        _set_accept_enabled(host, False)
    host.request("setText", node="editor", text=old_text, notify=False)
    host.request("setSelection", node="editor", start=old_anchor, end=old_cursor)
    if old_text.strip():
        with _LOCK:
            job = _RUNTIME.get("job")
        if job is not None and job.get("started"):
            _set_status(host, state, "Still thinking — keep typing for a moment.")
        else:
            _set_status(host, state, "No suggestion yet — DeepSeek is thinking…", "Thinking…")
            _schedule(state, delay=0.0)
    else:
        _set_status(
            host, state,
            "Start typing — DeepSeek suggests what comes next.",
            "Waiting for your draft",
        )


def _handle_change(host, state, event) -> None:
    old_text = state.get("text", "")
    old_cursor = int(state.get("cursor", len(old_text)))
    old_anchor = int(state.get("anchor", old_cursor))
    new_text = host.request("getText", node="editor")["text"]
    cursor = int(event.get("cursor", len(new_text)))
    anchor = int(event.get("anchor", cursor))
    tab_start = _tab_insert_start(old_text, old_cursor, old_anchor, new_text, cursor, anchor)
    if tab_start is not None:
        # The host also queues a cursor event for Tab's temporary four spaces.
        # Remember it so the controller does not treat it as a user caret move
        # after acceptance (or reversion) has already placed the caret.
        stale = {
            "cursor": tab_start + 4,
            "anchor": tab_start + 4,
            "length": len(new_text),
            "until": time.monotonic() + 3.0,
        }
        with _LOCK:
            _RUNTIME["staleCursors"].append(stale)
        _handle_tab(host, state, old_text, old_cursor, old_anchor)
        return
    state["text"], state["cursor"], state["anchor"] = new_text, cursor, anchor
    _cancel_job()
    _clear_suggestion(host, state)
    _set_accept_enabled(host, False)
    if new_text.strip():
        _set_status(host, state, "DeepSeek is thinking…", "Thinking…")
        _schedule(state, delay=DEBOUNCE_SECONDS)
    else:
        _set_status(
            host, state,
            "Start typing — DeepSeek suggests what comes next.",
            "Waiting for your draft",
        )


def _handle_cursor(host, state, event) -> None:
    cursor = int(event.get("cursor", 0))
    anchor = int(event.get("anchor", cursor))
    event_length = event.get("length")
    now = time.monotonic()
    matched = False
    with _LOCK:
        kept = []
        for entry in _RUNTIME.get("staleCursors", []):
            if entry["until"] < now:
                continue
            if (
                not matched
                and entry["cursor"] == cursor
                and entry["anchor"] == anchor
                and entry["length"] == event_length
            ):
                matched = True
                continue
            kept.append(entry)
        _RUNTIME["staleCursors"] = kept
    if matched:
        return
    if cursor == int(state.get("cursor", 0)) and anchor == int(state.get("anchor", 0)):
        return
    state["cursor"], state["anchor"] = cursor, anchor
    _cancel_job()
    _clear_suggestion(host, state)
    _set_accept_enabled(host, False)
    if state.get("text", "").strip():
        _set_status(host, state, "DeepSeek is thinking…", "Thinking…")
        _schedule(state, delay=0.22)
    else:
        _set_status(
            host, state,
            "Start typing — DeepSeek suggests what comes next.",
            "Waiting for your draft",
        )


def _handle_action(host, state, action: str) -> None:
    if action in ("mode-word", "mode-sentence", "mode-paragraph"):
        mode = action.split("-", 1)[1]
        state["mode"] = mode
        for name in MODES:
            host.request("setChrome", node=f"mode-{name}", active=(name == mode))
        if _valid_suggestion(state):
            _set_status(host, state, f"Ready — Tab accepts the next {mode}.")
        elif not state.get("text", "").strip():
            _set_status(host, state, "Start typing — DeepSeek suggests what comes next.")
        _focus_editor(host, state)
    elif action == "accept":
        _accept(host, state)
        _focus_editor(host, state)
    elif action in ("accept-word", "accept-sentence", "accept-paragraph"):
        _accept(host, state, action.split("-", 1)[1])
        _focus_editor(host, state)
    elif action == "refresh":
        _cancel_job()
        _clear_suggestion(host, state)
        _set_accept_enabled(host, False)
        if state.get("text", "").strip():
            _set_status(host, state, "DeepSeek is thinking…", "Thinking…")
            _schedule(state, delay=0.0)
        else:
            _set_status(
                host, state,
                "Start typing — DeepSeek suggests what comes next.",
                "Waiting for your draft",
            )
        _focus_editor(host, state)
    elif action == "dismiss":
        _cancel_job()
        _clear_suggestion(host, state)
        _set_accept_enabled(host, False)
        _set_status(host, state, "Suggestion dismissed — keep typing.", "No suggestion")
        _focus_editor(host, state)
    elif action == "clear":
        _cancel_job()
        _clear_suggestion(host, state)
        host.request("setText", node="editor", text="", notify=False)
        host.request("setSelection", node="editor", start=0, end=0)
        # The host may deliver this cursor event after a very fast new draft.
        _remember_cursor(0, 0, 0)
        state["text"], state["cursor"], state["anchor"] = "", 0, 0
        state["accepted"] = 0
        host.request("setText", node="accepted-count", text="0 accepted")
        _set_accept_enabled(host, False)
        _set_status(
            host, state,
            "Start typing — DeepSeek suggests what comes next.",
            "Waiting for your draft",
        )
        _focus_editor(host, state)


def handle(host, state, event):
    kind = event.get("event")
    if kind == "tick":
        _pump(host, state)
    elif kind == "action":
        _handle_action(host, state, str(event.get("action", "")))
    elif kind == "editor" and event.get("node") == "editor":
        editor_kind = event.get("kind")
        if editor_kind == "change":
            _handle_change(host, state, event)
        elif editor_kind == "cursor":
            _handle_cursor(host, state, event)
