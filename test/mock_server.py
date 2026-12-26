#!/usr/bin/env python3
"""Fake Anthropic and OpenAI servers for the end-to-end tests.

Usage: mock_server.py <port> <log-file>
Every request body is appended to the log file, one JSON line each.
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
LOG = sys.argv[2]


def answer_for(system, user):
    """Pick a fixed answer from the kind of prompt."""
    if "complete a zsh command line" in system:
        typed = user.split("Typed: ", 1)[-1]
        return typed + " --from-mock"
    if "subject line of a git commit" in system:
        return "Subject from the mock"
    if "FAIL" in user:
        return None
    if "SLOW" in user:
        # Time to press a key before the answer is there.
        time.sleep(1.5)
    if "one shell command" in system:
        return "```bash\nls -la\n```"
    return "mock answer: " + user[:40]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        with open(LOG, "a") as f:
            f.write(json.dumps({"path": self.path, "headers": dict(self.headers), "body": body}) + "\n")

        if self.path == "/v1/messages":
            system = body.get("system", "")
            user = body["messages"][-1]["content"]
            if self.headers.get("x-api-key") != "test-key":
                return self.send_json(401, {"type": "error", "error": {"type": "authentication_error", "message": "invalid x-api-key"}})
            text = answer_for(system, user)
            if text is None:
                return self.send_json(529, {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}})
            events = [("message_start", {"type": "message_start", "message": {"id": "msg_1"}})]
            events.append(("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}))
            for piece in split(text):
                events.append(("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": piece}}))
            events.append(("content_block_stop", {"type": "content_block_stop", "index": 0}))
            events.append(("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 5}}))
            events.append(("message_stop", {"type": "message_stop"}))
            if "CUTOFF" in user:
                # The stream ends in the middle of the answer.
                events = events[:-3]
            return self.send_sse([f"event: {name}\ndata: {json.dumps(data)}\n\n" for name, data in events])

        if self.path == "/v1/chat/completions":
            msgs = body["messages"]
            system = msgs[0]["content"] if msgs[0]["role"] == "system" else ""
            user = msgs[-1]["content"]
            text = answer_for(system, user)
            if text is None:
                return self.send_json(500, {"error": {"message": "model crashed", "type": "server_error"}})
            chunks = [f"data: {json.dumps({'choices': [{'delta': {'content': p}}]})}\n\n" for p in split(text)]
            chunks.append("data: [DONE]\n\n")
            return self.send_sse(chunks)

        self.send_json(404, {"error": {"message": "not found"}})

    def send_json(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def send_sse(self, chunks):
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("transfer-encoding", "chunked")
        self.end_headers()
        try:
            for chunk in chunks:
                raw = chunk.encode()
                self.wfile.write(f"{len(raw):x}\r\n".encode() + raw + b"\r\n")
                self.wfile.flush()
                time.sleep(0.01)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass


def split(text):
    return [text[i:i + 7] for i in range(0, len(text), 7)]


class QuietServer(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        # The client hangs up early on purpose in some tests.
        pass


QuietServer(("127.0.0.1", PORT), Handler).serve_forever()
