#!/usr/bin/env python3
"""
Activity log of ai-vault: which agent did what, and when.

Everything is recorded on the Mac, never by the guest:
- `vault`, `ai-tmp` and `vault-pull` record the start, the end and the changed files of a session.
- `ai-proxy` records the tool calls (commands, file edits, web requests) in the answers of the AI
  provider, calls to other services, and refused requests.

One session is one JSON Lines file in <vault volume>/activity, so the log is encrypted and is
locked together with the vault. Prompts, answers, file contents and command output are not stored.

A problem here must never stop or change a session: callers ignore every failure.
Zero external dependencies (Python 3 standard library only).
"""

import argparse
import functools
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import threading
import time
import zlib

SESSION_ID = re.compile(r"[0-9]{8}-[0-9]{6}-[0-9a-f]{6}")
MAX_TEXT = 1000
MAX_PARSE_BYTES = 8 * 1024 * 1024
MAX_PENDING_CALLS = 10000
# A budget per kind: a guest that floods one kind cannot push out the others.
MAX_EVENTS = {"tool": 20000, "result": 20000, "model": 20000, "api": 5000, "blocked": 500}

MAX_FILES_SCANNED = 100000
MAX_SCAN_SECONDS = 3.0
MAX_FILES_LISTED = 2000
SKIPPED_DIRS = frozenset(
    {".git", "node_modules", ".venv", "venv", "__pycache__", ".next", ".cache", ".gradle", "DerivedData", "target"}
)

# ---------------------------------------------------------------- text

SECRET_PATTERNS = (
    (re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"), r"\1 [hidden]"),
    (re.compile(r"\bsk-[A-Za-z0-9_-]{16,}"), "[hidden]"),
    (re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,})"), "[hidden]"),
    (re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"), "[hidden]"),
    (re.compile(r"\bAIza[0-9A-Za-z_-]{30,}"), "[hidden]"),
    (re.compile(r"\bxox[a-z]-[A-Za-z0-9-]{10,}"), "[hidden]"),
    (re.compile(r"\bai_cap_[0-9a-f]{8,}"), "[hidden]"),
    (re.compile(r"(://[^\s/:@]{1,100}):[^\s/@]{1,200}@"), r"\1:[hidden]@"),
    (
        re.compile(
            r"(?i)([\w-]{0,40}(?:password|passwd|secret|token|api[_-]?key|access[_-]?key))"
            r"(\s?[=:]\s?|\s)(?!\[hidden\])(\"[^\"]{1,300}\"|'[^']{1,300}'|[^\s\"'&;|]{6,300})"
        ),
        r"\1\2[hidden]",
    ),
)


def clean(value, known_secrets=(), limit=MAX_TEXT):
    """Text for the log: known keys and typical secrets hidden, control characters visible, limited."""
    text = value if isinstance(value, str) else str(value)
    text = text[: limit * 4]
    for secret in known_secrets:
        if len(secret) >= 8:
            text = text.replace(secret, "[hidden]")
    for pattern, replacement in SECRET_PATTERNS:
        text = pattern.sub(replacement, text)
    # Hide the text direction codes too: they can make a command look like another one.
    text = "".join(
        c if c == "\n" or (c.isprintable() and not 0xD800 <= ord(c) <= 0xDFFF) else f"\\u{ord(c):04x}"
        for c in text.replace("\r\n", "\n").replace("\t", " ")
    ).strip()
    return text if len(text) <= limit else text[: limit - 1] + "…"


# ---------------------------------------------------------------- the log file


def quiet(function):
    """The log is an extra. It must never break the session that it describes."""

    @functools.wraps(function)
    def wrapper(*args, **kwargs):
        try:
            return function(*args, **kwargs)
        except Exception:
            return None

    return wrapper


def now_ms():
    return int(time.time() * 1000)


def append(log, kind, /, **fields):
    """Open and close the file for each event: an open file would keep the vault from being locked."""
    event = {"t": fields.pop("t", None) or now_ms(), "k": kind}
    event.update((k, v) for k, v in fields.items() if v is not None)
    line = json.dumps(event, separators=(",", ":")).encode("ascii") + b"\n"
    fd = os.open(log, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
    try:
        os.write(fd, line)
    finally:
        os.close(fd)


# ---------------------------------------------------------------- tool calls

KINDS = {
    "command": {"bash", "shell", "sh", "shell_command", "exec_command", "local_shell", "local_shell_call",
                "run_shell_command", "run_command", "execute_command", "terminal", "write_stdin", "exec"},
    "edit": {"edit", "write", "multiedit", "notebookedit", "patch", "apply_patch", "write_file", "replace",
             "edit_file", "create_file", "str_replace_editor", "str_replace_based_edit_tool"},
    "read": {"read", "grep", "glob", "list", "ls", "read_file", "read_many_files", "list_directory", "list_dir",
             "search_file_content", "grep_files", "view_image", "codesearch", "lsp"},
    "web": {"webfetch", "websearch", "web_fetch", "web_search", "web_search_call", "google_web_search"},
}
KIND_BY_NAME = {name: kind for kind, names in KINDS.items() for name in names}
PATH_KEYS = ("file_path", "filePath", "notebook_path", "absolute_path", "path", "filename", "dir_path", "dirPath")


def describe_tool(name, arguments):
    """Return (kind, text). Never the new file contents: only what was touched or run."""
    kind = KIND_BY_NAME.get(name.lower(), "other")
    if isinstance(arguments, str):
        raw = arguments
        try:
            arguments = json.loads(raw)
        except ValueError:
            arguments = raw
    if isinstance(arguments, str):
        patched = re.findall(r"^\*\*\* (Add|Update|Delete) File: (.+)$", arguments, re.M)
        if patched:
            return "edit", "\n".join(f"{verb} {path}" for verb, path in patched[:50])
        return kind, arguments if kind == "command" else ""
    if not isinstance(arguments, dict):
        return kind, ""

    command = arguments.get("command", arguments.get("cmd"))
    if isinstance(command, list):
        words = [str(part) for part in command]
        # ["bash", "-lc", "real command"]
        command = words[-1] if len(words) == 3 and words[1] in ("-lc", "-c") else " ".join(words)
    patch = arguments.get("patchText") or arguments.get("patch") or arguments.get("input") or command
    if isinstance(patch, str) and "*** " in patch:
        patched = re.findall(r"^\*\*\* (Add|Update|Delete) File: (.+)$", patch, re.M)
        if patched:
            return "edit", "\n".join(f"{verb} {path}" for verb, path in patched[:50])
    path = next((arguments[k] for k in PATH_KEYS if isinstance(arguments.get(k), str)), "")
    if kind == "edit" and command == "view":
        kind = "read"
    if kind == "edit" or path and (kind == "read" and command == "view" or kind == "other"):
        return kind, path
    if isinstance(command, str):
        return ("command" if kind == "other" else kind), command
    if kind == "command":
        return kind, str(arguments.get("chars", ""))
    for key in ("url", "query", "pattern"):
        if isinstance(arguments.get(key), str):
            return kind, arguments[key] + (f"  in {path}" if path else "")
    if path:
        return kind, path
    if isinstance(arguments.get("description"), str):
        return kind, arguments["description"]
    # Unknown tool: its values may be private, so list only the names of its arguments.
    return kind, ("arguments: " + ", ".join(list(map(str, arguments))[:12])) if arguments else ""


def agent_name(user_agent):
    """The guest writes this header itself, so it is a hint and not proof."""
    for pattern, name in (("claude-cli|claude-code", "Claude Code"), ("opencode", "OpenCode"), ("codex", "Codex"),
                          ("geminicli|gemini-cli", "Gemini CLI"), ("curl/", "curl")):
        if re.search(pattern, (user_agent or "")[:300], re.I):
            return name
    return None


# ---------------------------------------------------------------- used by ai-proxy


class Recorder:
    def __init__(self, path, known_secrets=()):
        self.path = path
        self.known_secrets = tuple(known_secrets)
        self._lock = threading.Lock()
        self._parse_lock = threading.Lock()
        self._counts = {}
        self._pending = {}
        self._next_call = 1

    @quiet
    def event(self, kind, **fields):
        with self._lock:
            count = self._counts[kind] = self._counts.get(kind, 0) + 1
            limit = MAX_EVENTS.get(kind)
            if limit is not None and count > limit:
                if count == limit + 1:
                    append(self.path, "limit", what=kind, max=limit)
                return
            append(self.path, kind, **fields)

    def text(self, value, limit=MAX_TEXT):
        return clean(value, self.known_secrets, limit)

    @quiet
    def ready(self, providers):
        self.event("proxy", providers=sorted(providers))

    @quiet
    def blocked(self, reason, method="", path=""):
        self.event("blocked", reason=reason, method=self.text(method, 20), path=self.text(path.split("?", 1)[0], 300))

    @quiet
    def service(self, name, method, path, status, started):
        self.event("api", service=name, method=method, path=self.text(path, 300), status=status,
                   ms=int((time.time() - started) * 1000))

    @quiet
    def close(self):
        """Say how many events are missing, so that a flood cannot look like silence."""
        with self._lock:
            for kind, limit in MAX_EVENTS.items():
                if self._counts.get(kind, 0) > limit:
                    append(self.path, "limit", what=kind, max=limit, missing=self._counts[kind] - limit)

    def exchange(self, provider, headers, body):
        try:
            return Exchange(self, provider, headers, body)
        except Exception:
            return None

    def call(self, call_id, name, arguments, agent):
        kind, text = describe_tool(str(name), arguments)
        with self._lock:
            number = self._next_call
            self._next_call += 1
            if call_id and len(self._pending) < MAX_PENDING_CALLS:
                self._pending[str(call_id)] = number
        self.event("tool", n=number, type=kind, name=self.text(name, 80), text=self.text(text), agent=agent)

    def result(self, call_id, ok):
        # The whole conversation is sent again with each request: count each result once.
        with self._lock:
            number = self._pending.pop(str(call_id), None)
        if number is not None:
            self.event("result", n=number, ok=ok)


class Exchange:
    """One request to an AI provider and its answer, read while it streams past."""

    def __init__(self, recorder, provider, headers, body):
        self.recorder = recorder
        self.provider = provider
        self.started = time.time()
        self.agent = agent_name(headers.get("User-Agent"))
        self.model = None
        self.status = None
        self.tokens = {}
        self.unread = False
        self._calls = {}  # calls that arrive in pieces
        self._buffer = bytearray()
        self._searched = 0
        self._skip_line = False
        self._decoder = None
        self._stream = False
        self._finished = False
        self._read_request(headers, body)

    @quiet
    def _read_request(self, headers, body):
        if headers.get("Content-Encoding") or len(body) > MAX_PARSE_BYTES:
            return
        with self.recorder._parse_lock:  # one at a time: parsed JSON needs much more memory than its text
            request = json.loads(body)
            if not isinstance(request, dict):
                return
            if isinstance(request.get("model"), str):
                self.model = request["model"]
            for message in request.get("messages") or []:
                if not isinstance(message, dict):
                    continue
                if message.get("role") == "tool" and message.get("tool_call_id"):
                    self.recorder.result(message["tool_call_id"], None)
                content = message.get("content")
                for part in content if isinstance(content, list) else []:
                    if isinstance(part, dict) and part.get("type") == "tool_result":
                        self.recorder.result(part.get("tool_use_id"), part.get("is_error") is not True)
            inputs = request.get("input")
            for item in inputs if isinstance(inputs, list) else []:
                if isinstance(item, dict) and str(item.get("type", "")).endswith("_call_output"):
                    self.recorder.result(item.get("call_id"), None)

    @quiet
    def response(self, status, headers):
        self.status = status
        encoding = (headers.get("Content-Encoding") or "identity").strip().lower()
        if encoding == "gzip":
            self._decoder = zlib.decompressobj(16 + zlib.MAX_WBITS)
        elif encoding != "identity":
            self.unread = True
        self._stream = "event-stream" in (headers.get("Content-Type") or "").lower()

    def feed(self, chunk):
        if self.unread or self.status != 200:
            return
        try:
            if self._decoder is None:
                self._text(chunk)
                return
            while chunk:
                text = self._decoder.decompress(chunk, 1024 * 1024)
                self._text(text)
                chunk = self._decoder.unconsumed_tail
        except Exception:
            self.unread = True

    def _text(self, data):
        if not self._stream:
            if len(self._buffer) + len(data) > MAX_PARSE_BYTES:
                self.unread = True
                self._buffer.clear()
                return
            self._buffer += data
            return
        self._buffer += data
        while True:
            end = self._buffer.find(b"\n", self._searched)
            if end < 0:
                self._searched = len(self._buffer)
                if self._searched > MAX_PARSE_BYTES:
                    self._buffer.clear()
                    self._searched = 0
                    self._skip_line = self.unread = True
                return
            line = bytes(self._buffer[:end]).strip()
            del self._buffer[: end + 1]
            self._searched = 0
            if self._skip_line:
                self._skip_line = False
            elif line.startswith(b"data:") and line[5:].strip() not in (b"", b"[DONE]"):
                self._document(line[5:])

    @quiet
    def _document(self, text):
        document = json.loads(text)
        for item in document if isinstance(document, list) else [document]:
            if isinstance(item, dict):
                self._read_answer(item)

    def _call(self, call_id, name, arguments):
        if name:
            self.recorder.call(call_id, name, arguments, self.agent)

    def _usage(self, usage):
        if not isinstance(usage, dict):
            return

        def number(*keys):
            value = usage
            for key in keys:
                value = value.get(key) if isinstance(value, dict) else None
            return value if isinstance(value, int) and 0 <= value < 10**12 else 0

        cached = number("cache_read_input_tokens")
        found = {
            # Anthropic counts cached input separately, the others include it.
            "in": number("input_tokens") + cached + number("cache_creation_input_tokens")
            or number("prompt_tokens") or number("promptTokenCount"),
            "out": number("output_tokens") or number("completion_tokens")
            or number("candidatesTokenCount") + number("thoughtsTokenCount"),
            "cached": cached or number("input_tokens_details", "cached_tokens")
            or number("prompt_tokens_details", "cached_tokens") or number("cachedContentTokenCount"),
        }
        for key, value in found.items():
            self.tokens[key] = max(self.tokens.get(key, 0), value)

    def _read_answer(self, item):
        kind = item.get("type")
        # Anthropic
        if kind == "message_start" and isinstance(item.get("message"), dict):
            self.model = item["message"].get("model") or self.model
            self._usage(item["message"].get("usage"))
        elif kind == "content_block_start":
            block = item.get("content_block") or {}
            if block.get("type") in ("tool_use", "server_tool_use"):
                self._calls[item.get("index")] = [block.get("id"), block.get("name"), [], block.get("input")]
        elif kind == "content_block_delta":
            delta = item.get("delta") or {}
            if delta.get("type") == "input_json_delta" and item.get("index") in self._calls:
                self._calls[item["index"]][2].append(str(delta.get("partial_json", "")))
        elif kind == "content_block_stop":
            self._complete(item.get("index"))
        elif kind == "message_delta":
            self._usage(item.get("usage"))
        elif kind == "message":
            self.model = item.get("model") or self.model
            self._usage(item.get("usage"))
            for block in item.get("content") or []:
                if block.get("type") in ("tool_use", "server_tool_use"):
                    self._call(block.get("id"), block.get("name"), block.get("input"))
        # OpenAI Responses
        elif kind == "response.output_item.done":
            self._output_item(item.get("item") or {})
        elif kind in ("response.completed", "response.incomplete"):
            response = item.get("response") or {}
            self.model = response.get("model") or self.model
            self._usage(response.get("usage"))
        elif item.get("object") == "response":
            self.model = item.get("model") or self.model
            self._usage(item.get("usage"))
            for output in item.get("output") or []:
                self._output_item(output)
        # OpenAI Chat Completions
        elif isinstance(item.get("choices"), list):
            self.model = item.get("model") or self.model
            self._usage(item.get("usage"))
            for choice in item["choices"]:
                for call in (choice.get("message") or {}).get("tool_calls") or []:
                    function = call.get("function") or {}
                    self._call(call.get("id"), function.get("name"), function.get("arguments"))
                for call in (choice.get("delta") or {}).get("tool_calls") or []:
                    function = call.get("function") or {}
                    entry = self._calls.setdefault(
                        ("chat", choice.get("index"), call.get("index")), [None, None, [], None])
                    entry[0] = entry[0] or call.get("id")
                    entry[1] = entry[1] or function.get("name")
                    entry[2].append(function.get("arguments") or "")
        # Gemini
        elif isinstance(item.get("candidates"), list) or "usageMetadata" in item:
            self.model = item.get("modelVersion") or self.model
            self._usage(item.get("usageMetadata"))
            for candidate in item.get("candidates") or []:
                for part in (candidate.get("content") or {}).get("parts") or []:
                    call = part.get("functionCall")
                    if isinstance(call, dict):
                        self._call(call.get("id"), call.get("name"), call.get("args"))

    def _output_item(self, item):
        kind = str(item.get("type", ""))
        if kind in ("function_call", "custom_tool_call"):
            arguments = item.get("arguments") if kind == "function_call" else item.get("input")
            self._call(item.get("call_id"), item.get("name"), arguments)
        elif kind in ("local_shell_call", "shell_call", "web_search_call"):
            self._call(item.get("call_id"), kind, item.get("action"))

    def _complete(self, key):
        entry = self._calls.pop(key, None)
        if entry:
            text = "".join(entry[2])
            self._call(entry[0], entry[1], text if text.strip() else entry[3])

    @quiet
    def finish(self):
        if self._finished:
            return
        self._finished = True
        if not self._stream and self._buffer:
            self._document(bytes(self._buffer))
        for key in list(self._calls):
            self._complete(key)
        self.recorder.event(
            "model", provider=self.provider, model=self.recorder.text(self.model, 80) if self.model else None,
            agent=self.agent, status=self.status, ms=int((time.time() - self.started) * 1000),
            unread=True if self.unread else None, **self.tokens)


# ---------------------------------------------------------------- used by the shell commands


def process_start(pid):
    """A process number can be used again, so remember when that process started."""
    result = subprocess.run(["/bin/ps", "-o", "lstart=", "-p", str(int(pid))], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, env={"LC_ALL": "C"}, timeout=5, check=False)
    return " ".join(result.stdout.decode("ascii", "replace").split())


def scan(folder):
    """Size and dates of every file. Returns None if the folder is too large to compare."""
    files = {}
    deadline = time.monotonic() + MAX_SCAN_SECONDS
    folders = [""]
    while folders:
        relative = folders.pop()
        try:
            entries = list(os.scandir(os.path.join(folder, relative)))
        except OSError:
            continue
        if time.monotonic() > deadline:
            return None
        for entry in entries:
            path = os.path.join(relative, entry.name)
            try:
                info = entry.stat(follow_symlinks=False)
            except OSError:
                continue
            if stat.S_ISDIR(info.st_mode):
                if entry.name not in SKIPPED_DIRS and not entry.name.startswith(".vault-pull-"):
                    folders.append(path)
                continue
            files[path] = [info.st_size, info.st_mtime_ns, info.st_ctime_ns]
            if len(files) > MAX_FILES_SCANNED:
                return None
    return files


def compare(before, after, started, ended):
    """Yield (time, change, path). The time of a change is its file date, kept inside the session."""
    for path, info in after.items():
        old = before.get(path)
        when = min(max(info[1] // 1_000_000, started), ended)
        if old is None:
            yield when, "added", path
        elif old[:2] != info[:2]:
            yield when, "changed", path
        elif old[2] != info[2]:
            # Same size and date, but written to: a program can set the date back to hide an edit.
            yield min(max(info[2] // 1_000_000, started), ended), "touched", path
    for path in before.keys() - after.keys():
        yield ended, "deleted", path


def read_itemized(lines):
    """Changes in rsync's own format, for example `>f.st...... src/app.js`. rsync escapes odd names."""
    for line in dict.fromkeys(line.rstrip("\n") for line in lines):
        if line.startswith("*deleting "):
            path = line[len("*deleting "):].strip()
            if not path.endswith("/"):
                yield None, "deleted", path
        elif len(line) > 12 and line[1] in "fL" and line[0] in "<>ch.":
            yield None, "added" if line[2:5] == "+++" else "changed", line[12:]


def record_files(path, changes):
    listed = 0
    total = 0
    for when, change, name in changes:
        total += 1
        if listed < MAX_FILES_LISTED:
            listed += 1
            append(path, "file", t=when, change=change, path=clean(name, limit=400))
    if total > listed:
        append(path, "limit", what="file", max=MAX_FILES_LISTED, missing=total - listed)


def command_start(args):
    folder = os.path.join(os.environ["AI_VAULT_VOL"], "activity")
    try:
        os.mkdir(folder, 0o700)
    except FileExistsError:
        pass
    session = time.strftime("%Y%m%d-%H%M%S-") + secrets.token_hex(3)
    path = os.path.join(folder, session + ".jsonl")
    os.close(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600))
    append(path, "start", id=session, where=args.where, vm=args.vm or None, os=args.os, mode=args.mode,
           dir=clean(args.dir, limit=400), cmd=clean(" ".join(args.command), limit=300), proxy=bool(args.proxy),
           pid=args.pid, pidstart=process_start(args.pid) if args.pid else None)
    if args.mode == "live":
        files = scan(args.dir)
        if files is None:
            append(path, "nofiles", why="too many files")
        else:
            fd = os.open(path + ".files", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "w", encoding="ascii") as handle:
                json.dump({"dir": args.dir, "started": now_ms(), "files": files}, handle)
    print(path)


def command_end(args):
    if args.itemized:
        record_files(args.path, read_itemized(sys.stdin))
    snapshot = args.path + ".files"
    try:
        with open(snapshot, encoding="ascii") as handle:
            before = json.load(handle)
        os.unlink(snapshot)
        after = scan(before["dir"])
        if after is None:
            append(args.path, "nofiles", why="too many files")
        else:
            record_files(args.path, sorted(
                compare(before["files"], after, before["started"], now_ms()), key=lambda change: (change[0], change[2])))
    except FileNotFoundError:
        pass
    append(args.path, "end", status=args.status)


def command_git(args):
    names = [clean(line, limit=300) for line in sys.stdin.read(200000).splitlines() if line.strip()]
    append(args.path, "git", files=names[:50], total=len(names))


def main():
    parser = argparse.ArgumentParser(description="Record the activity of ai-vault sessions.")
    commands = parser.add_subparsers(dest="action", required=True)
    start = commands.add_parser("start", help="Create the log of a session and print its path")
    start.add_argument("--where", required=True, choices=("vault", "tmp", "pull"))
    start.add_argument("--vm", default="")
    start.add_argument("--os", default="linux")
    start.add_argument("--mode", required=True, choices=("live", "copy", "none"))
    start.add_argument("--dir", required=True)
    start.add_argument("--proxy", type=int, default=0)
    start.add_argument("--pid", type=int, default=0)
    start.add_argument("command", nargs="*")
    start.set_defaults(run=command_start)
    end = commands.add_parser("end", help="Record the changed files and the end of a session")
    end.add_argument("path")
    end.add_argument("--status", type=int, default=0)
    end.add_argument("--itemized", action="store_true", help="Read the changed files from stdin in rsync format")
    end.set_defaults(run=command_end)
    git = commands.add_parser("git", help="Record changed Git control files from stdin")
    git.add_argument("path")
    git.set_defaults(run=command_git)
    args = parser.parse_args()
    try:
        args.run(args)
    except (OSError, ValueError, KeyError) as exc:
        sys.stderr.write(f"Activity log: {type(exc).__name__}\n")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
