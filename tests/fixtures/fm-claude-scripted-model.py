#!/usr/bin/env python3
"""Scripted stand-in for the Claude API: ask for one tool call, then end the turn.

usage: fm-claude-scripted-model.py <port-file> <step-file> <log-file>

Binds an ephemeral loopback port and writes it to <port-file>. The first request that offers
tools is answered with the tool call in <step-file>, a JSON {"name": ..., "input": {...}}; every
later one ends the turn. Each tool result Claude Code sends back is appended to <log-file> as one
JSON line. No model is ever contacted, so a run costs no tokens.
"""
import http.server
import json
import sys

port_file, step_file, log_file = sys.argv[1:4]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, content_type, data):
        self.send_response(status)
        self.send_header("content-type", content_type)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_HEAD(self):
        self.reply(200, "text/plain", b"")

    def do_GET(self):
        self.reply(404, "text/plain", b"")

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if "count_tokens" in self.path:
            self.reply(200, "application/json", b'{"input_tokens":1}')
            return
        messages = body.get("messages") or [{"content": ""}]
        last = messages[-1]["content"]
        results = [b for b in last if b.get("type") == "tool_result"] if isinstance(last, list) else []
        with open(log_file, "a") as out:
            for result in results:
                out.write(json.dumps(result) + "\n")
        if body.get("tools") and not results:
            with open(step_file) as handle:
                step = json.load(handle)
            block = {"type": "tool_use", "id": "toolu_scripted_1", "name": step["name"], "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps(step["input"])}
            full, stop = dict(block, input=step["input"]), "tool_use"
        else:
            block = {"type": "text", "text": ""}
            delta = {"type": "text_delta", "text": "Done."}
            full, stop = {"type": "text", "text": "Done."}, "end_turn"
        head = {"id": "msg_scripted", "type": "message", "role": "assistant", "model": body.get("model"),
                "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
        if not body.get("stream"):
            self.reply(200, "application/json", json.dumps(dict(head, content=[full], stop_reason=stop)).encode())
            return
        events = [
            ("message_start", {"message": dict(head, content=[], stop_reason=None)}),
            ("content_block_start", {"index": 0, "content_block": block}),
            ("content_block_delta", {"index": 0, "delta": delta}),
            ("content_block_stop", {"index": 0}),
            ("message_delta", {"delta": {"stop_reason": stop, "stop_sequence": None}, "usage": {"output_tokens": 1}}),
            ("message_stop", {}),
        ]
        self.reply(200, "text/event-stream", b"".join(
            f"event: {name}\ndata: {json.dumps(dict(data, type=name))}\n\n".encode() for name, data in events))


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as out:
    out.write(str(server.server_address[1]))
server.serve_forever()
