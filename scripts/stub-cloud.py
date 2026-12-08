#!/usr/bin/env python3
"""A stub OpenAI-compatible speech + chat + Tavily search server for scripts/e2e.sh.

Answers are canned; the point is to exercise the whole pipeline (and zero-model CI
smoke checks) with no cloud key. Logs each request path so the run shows what was called.
"""
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import sys


def parse_multipart(content_type: str, body: bytes) -> dict:
    if "multipart/form-data" not in content_type:
        return {}
    header = f"Content-Type: {content_type}\r\nMIME-Version: 1.0\r\n\r\n".encode("utf-8")
    msg = BytesParser().parsebytes(header + body)
    fields = {}
    if not msg.is_multipart():
        return fields
    for part in msg.get_payload():
        name = part.get_param("name", header="content-disposition")
        if not name:
            continue
        if part.get_filename():
            fields[name] = len(part.get_payload(decode=True) or b"")
        else:
            fields[name] = (part.get_payload(decode=True) or b"").decode("utf-8", "replace").strip()
    return fields


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write(f"stub {self.command} {self.path}\n")
        sys.stderr.flush()

    def _send_json(self, payload: dict, status: int = 200):
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.endswith("/models"):
            self._send_json({"object": "list", "data": [{"id": "stub", "object": "model"}]})
        else:
            self._send_json({"error": {"message": f"unknown path {self.path}"}}, status=404)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path.endswith("/audio/transcriptions"):
            fields = parse_multipart(self.headers.get("Content-Type", ""), body)
            if not fields.get("file"):
                self._send_json({"error": {"message": "missing audio file"}}, status=400)
                return
            model = str(fields.get("model", "")).lower()
            language = str(fields.get("language", "")).lower()
            if "ask-edit" in model:
                text = "把这段话改得更正式一点"
            elif "ask" in model:
                text = "搜一下 Swift 最新版本"
            elif "translate" in model:
                text = "明天早上提醒我给客户发邮件"
            elif "english" in model or language == "en":
                text = "Um, so I think we should, like, move the meeting to Friday. Actually no, let's do Monday morning instead."
            else:
                text = "嗯，我今天要做的事情，首先修复登录页面的 bug，然后写单元测试，最后把新版本部署到生产环境。"
            self._send_json({"text": text})
            return

        if self.path.endswith("/chat/completions"):
            req = json.loads(body)
            user = (req.get("messages") or [{}])[-1].get("content", "")
            if "<search_results>" in user:
                reply = (
                    "ANSWER:\nSwift 6.2 于今天发布，包含并发改进。\n\nSources:\n"
                    "[Swift 6.2 Released](https://swift.org/blog/swift-6-2)"
                )
            elif "<selection>" in user:
                reply = "EDIT:\n请确认明天的会议议程，谢谢。"
            elif "<request>" in user:
                reply = "ANSWER:\n这是一个测试回答。"
            elif "translation" in user.lower():
                reply = "Remind me to email the client tomorrow morning."
            elif "Monday morning" in user:
                reply = "I think we should move the meeting to Monday morning."
            else:
                reply = "我今天要做的事情：\n1. 修复登录页面的 bug。\n2. 写单元测试。\n3. 把新版本部署到生产环境。"
            self._send_json({"choices": [{"message": {"content": reply}}]})
            return

        if self.path.endswith("/search"):
            self._send_json({
                "results": [{
                    "title": "Swift 6.2 Released",
                    "url": "https://swift.org/blog/swift-6-2",
                    "content": "Swift 6.2 is available today.",
                }]
            })
            return

        self._send_json({"error": {"message": f"unknown path {self.path}"}}, status=404)


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    server.serve_forever()
