#!/usr/bin/env python3
"""Draw the installed Claude Code's own plan-limit screen, token-free.

Usage: fm-claude-plan-limit-render.py [--after-tool] <claim> <reset-in-secs> <screen-file> [keys]

Launches `claude` in a private pty with an empty environment, a throwaway home
and config directory, and a synthetic token, pointed at a local server that
answers every model request with a plan-limit refusal for <claim> (five_hour,
seven_day, seven_day_opus). No model is called and no login is read. With
--after-tool the first answer is one Write call into the throwaway project, so
the refusal is drawn under that tool's own output. [keys] are typed once the
limit is on screen. Writes the final screen to <screen-file> and exits 0 when a
limit was drawn, 3 when none was within the time bound.
"""
import codecs, fcntl, http.server, json, os, pty, re, select, shutil, signal
import struct, subprocess, sys, tempfile, termios, threading, time, unicodedata

COLS, ROWS = 160, 40
DRAW_SECS, SETTLE_SECS = 40, 2


def tool_call_stream():
    """The event stream of a model turn that only writes notes.txt."""
    call = json.dumps({"file_path": "notes.txt", "content": "ready\n"})
    events = [
        {"type": "message_start", "message": {
            "id": "msg_stub", "type": "message", "role": "assistant", "model": "stub", "content": [],
            "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}},
        {"type": "content_block_start", "index": 0, "content_block": {
            "type": "tool_use", "id": "toolu_stub", "name": "Write", "input": {}}},
        {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": call}},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": {"stop_reason": "tool_use", "stop_sequence": None},
         "usage": {"output_tokens": 1}},
        {"type": "message_stop"},
    ]
    return "".join(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n" for event in events).encode()


def limit_server(claim, reset_in, after_tool):
    reset = (int(time.time()) + reset_in) // 900 * 900
    refusal = {
        "anthropic-ratelimit-unified-status": "rejected",
        "anthropic-ratelimit-unified-representative-claim": claim,
        "anthropic-ratelimit-unified-reset": str(reset),
        "anthropic-ratelimit-unified-overage-status": "rejected",
        "anthropic-ratelimit-unified-overage-disabled-reason": "org_level_disabled",
        "retry-after": str(reset_in),
        "x-should-retry": "false",
    }

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def answer(self):
            sent = self.rfile.read(int(self.headers.get("content-length") or 0))
            model = self.path.startswith("/v1/messages")
            if model and after_tool and b'"name":"Write"' in sent and b'"tool_result"' not in sent:
                self.reply(200, {"content-type": "text/event-stream"}, tool_call_stream())
                return
            body = {"type": "error", "error": {"type": "rate_limit_error", "message": "stub"}} if model else {}
            headers = dict(refusal if model else {}, **{"content-type": "application/json"})
            self.reply(429 if model else 404, headers, json.dumps(body).encode())

        def reply(self, status, headers, data):
            self.send_response(status)
            for name, value in headers.items():
                self.send_header(name, value)
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(data)

        do_GET = do_POST = do_HEAD = answer

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


class Screen:
    """The few terminal controls Claude Code draws with."""

    ESCAPE = re.compile(
        r"\x1b(?:\[([0-?]*)[ -/]*([@-~])|\][^\x07\x1b]*(?:\x07|\x1b\\)|[P_].*?\x1b\\|[()][A-Z0-9]|[=>78cDEHM])",
        re.S,
    )

    def __init__(self):
        self.grid = [[" "] * COLS for _ in range(ROWS)]
        self.x = self.y = 0
        self.pending = ""

    def newline(self):
        if self.y == ROWS - 1:
            self.grid.pop(0)
            self.grid.append([" "] * COLS)
        else:
            self.y += 1

    def feed(self, text):
        data, i = self.pending + text, 0
        while i < len(data):
            char = data[i]
            if char == "\x1b":
                match = self.ESCAPE.match(data, i)
                if match:
                    if match.group(2):
                        self.control(match.group(1), match.group(2))
                    i = match.end()
                    continue
                if len(data) - i < 4096:
                    break
            elif char == "\r":
                self.x = 0
            elif char == "\n":
                self.newline()
            elif char == "\b":
                self.x = max(0, self.x - 1)
            elif char >= " " and not unicodedata.combining(char) and char not in "\ufe0f\u200d":
                self.put(char)
            i += 1
        self.pending = data[i:]

    def put(self, char):
        if self.x >= COLS:
            self.x = 0
            self.newline()
        self.grid[self.y][self.x] = char
        self.x += 1
        if unicodedata.east_asian_width(char) in "WF" and self.x < COLS:
            self.grid[self.y][self.x] = ""
            self.x += 1

    def control(self, params, final):
        if not re.fullmatch(r"[0-9;]*", params):
            return
        args = [int(value or 0) for value in params.split(";")]
        count = max(1, args[0])
        if final == "A":
            self.y = max(0, self.y - count)
        elif final == "B":
            self.y = min(ROWS - 1, self.y + count)
        elif final == "C":
            self.x = min(COLS - 1, self.x + count)
        elif final == "D":
            self.x = max(0, self.x - count)
        elif final == "G":
            self.x = min(COLS, count) - 1
        elif final == "d":
            self.y = min(ROWS, count) - 1
        elif final in "Hf":
            self.y = min(ROWS, count) - 1
            self.x = min(COLS, max(1, args[1]) if len(args) > 1 else 1) - 1
        elif final == "K":
            first = self.x if args[0] == 0 else 0
            last = min(COLS, self.x + 1) if args[0] == 1 else COLS
            self.grid[self.y][first:last] = [" "] * (last - first)
        elif final == "J" and args[0] == 0:
            self.grid[self.y][self.x:] = [" "] * (COLS - self.x)
            for row in range(self.y + 1, ROWS):
                self.grid[row] = [" "] * COLS
        elif final == "J" and args[0] >= 2:
            self.grid = [[" "] * COLS for _ in range(ROWS)]

    def text(self):
        return "\n".join("".join(row).rstrip() for row in self.grid)


def write_json(path, value):
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(value, handle)


def launch(root, port):
    config, project = root + "/config", root + "/project"
    os.makedirs(config)
    os.makedirs(project)
    path = os.environ["PATH"]
    version = subprocess.run(
        ["claude", "--version"], capture_output=True, text=True, check=True,
        env={"PATH": path, "HOME": config, "CLAUDE_CONFIG_DIR": config, "DISABLE_AUTOUPDATER": "1"},
    ).stdout.split()[0]
    write_json(config + "/.claude.json", {
        "hasCompletedOnboarding": True,
        "lastOnboardingVersion": version,
        "theme": "dark",
        "projects": {project: {
            "hasTrustDialogAccepted": True,
            "hasCompletedProjectOnboarding": True,
            "hasClaudeMdExternalIncludesApproved": False,
            "hasClaudeMdExternalIncludesWarningShown": True,
        }},
    })
    write_json(config + "/settings.json", {"skipDangerousModePermissionPrompt": True})
    env = {
        "PATH": path, "HOME": config, "TERM": "xterm-256color", "LANG": "en_US.UTF-8",
        "CLAUDE_CONFIG_DIR": config,
        "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{port}",
        "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-synthetic-stub-only",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "DISABLE_AUTOUPDATER": "1",
    }
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(project)
        os.execvpe("claude", ["claude", "--dangerously-skip-permissions", "say hello"], env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
    return pid, fd


def main():
    args = sys.argv[1:]
    after_tool = args[0] == "--after-tool"
    args = args[after_tool:]
    claim, reset_in, out = args[0], int(args[1]), args[2]
    keys = args[3].encode() if len(args) > 3 else b""
    server = limit_server(claim, reset_in, after_tool)
    root = os.path.realpath(tempfile.mkdtemp(prefix="fm-claude-plan-limit."))
    screen, decoder = Screen(), codecs.getincrementaldecoder("utf-8")("replace")
    pid, seen = 0, None
    try:
        pid, fd = launch(root, server.server_port)
        deadline = time.time() + DRAW_SECS
        while time.time() < deadline:
            if select.select([fd], [], [], 0.2)[0]:
                try:
                    screen.feed(decoder.decode(os.read(fd, 65536)))
                except OSError:
                    break
            if seen is None and re.search(r"hit your|limit reached", screen.text()):
                seen = time.time()
            if seen and time.time() - seen > SETTLE_SECS:
                if not keys:
                    break
                os.write(fd, keys)
                keys, seen = b"", time.time()
    finally:
        if pid:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        server.shutdown()
        shutil.rmtree(root, ignore_errors=True)
    with open(out, "w", encoding="utf-8") as handle:
        handle.write(screen.text() + "\n")
    return 0 if seen else 3


if __name__ == "__main__":
    sys.exit(main())
