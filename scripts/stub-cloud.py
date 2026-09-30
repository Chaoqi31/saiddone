#!/usr/bin/env python3
"""A stub OpenAI-compatible chat + Tavily search server for scripts/e2e.sh --stub.

Answers are canned; the point is to exercise the whole pipeline with real
on-device speech and no cloud key. Logs each request path so the run shows
what was called.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write(f"stub {self.path}\n")

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path.endswith("/chat/completions"):
            user = (json.loads(body).get("messages") or [{}])[-1].get("content", "")
            reply = ("ANSWER:\nSwift 6.2 于今天发布，包含并发改进。\n\nSources:\n"
                     "[Swift 6.2 Released](https://swift.org/blog/swift-6-2)"
                     if "<search_results>" in user else "EDIT:\n已处理的内容。")
            payload = {"choices": [{"message": {"content": reply}}]}
        elif self.path.endswith("/search"):
            payload = {"results": [{"title": "Swift 6.2 Released",
                                    "url": "https://swift.org/blog/swift-6-2",
                                    "content": "Swift 6.2 is available today."}]}
        else:
            payload = {}
        data = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


HTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 8765), Handler).serve_forever()
