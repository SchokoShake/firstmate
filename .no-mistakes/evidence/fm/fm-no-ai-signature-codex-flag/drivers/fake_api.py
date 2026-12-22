# Local stand-in for the Anthropic Messages API and the OpenAI Responses API.
# Logs every request body to LOG_DIR and answers each turn with a short text.
import json, os, sys, itertools
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
LOG = sys.argv[2]
os.makedirs(LOG, exist_ok=True)
n = itertools.count(1)
def sse(ev, data):
    return f"event: {ev}\ndata: {json.dumps(data)}\n\n".encode()
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def _send(self, code, body, ctype="application/json"):
        self.send_response(code); self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        i = next(n)
        open(f"{LOG}/{i:03d}-GET.txt", "w").write(self.path)
        if "models" in self.path:
            return self._send(200, json.dumps({"data": [], "models": []}).encode())
        self._send(200, b"{}")
    def do_POST(self):
        i = next(n)
        ln = int(self.headers.get("content-length") or 0)
        raw = self.rfile.read(ln)
        open(f"{LOG}/{i:03d}-POST-{self.path.strip('/').replace('/', '_').split('?')[0]}.json", "wb").write(raw)
        try: req = json.loads(raw or b"{}")
        except Exception: req = {}
        if self.path.startswith("/v1/messages/count_tokens"):
            return self._send(200, b'{"input_tokens": 10}')
        if self.path.startswith("/v1/messages"):
            model = req.get("model", "claude")
            if not req.get("stream"):
                return self._send(200, json.dumps({"id": f"msg_{i}", "type": "message", "role": "assistant", "model": model,
                    "content": [{"type": "text", "text": "ok"}], "stop_reason": "end_turn", "stop_sequence": None,
                    "usage": {"input_tokens": 1, "output_tokens": 1}}).encode())
            body = b"".join([
                sse("message_start", {"type": "message_start", "message": {"id": f"msg_{i}", "type": "message", "role": "assistant", "model": model, "content": [], "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}}),
                sse("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
                sse("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ok"}}),
                sse("content_block_stop", {"type": "content_block_stop", "index": 0}),
                sse("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 1}}),
                sse("message_stop", {"type": "message_stop"}),
            ])
            return self._send(200, body, "text/event-stream")
        if self.path.endswith("/responses"):
            rid = f"resp_{i}"
            body = b"".join([
                sse("response.created", {"type": "response.created", "response": {"id": rid}}),
                sse("response.output_item.done", {"type": "response.output_item.done", "item": {"type": "message", "role": "assistant", "id": f"msg_{i}", "content": [{"type": "output_text", "text": "done"}]}}),
                sse("response.completed", {"type": "response.completed", "response": {"id": rid, "usage": {"input_tokens": 1, "input_tokens_details": None, "output_tokens": 1, "output_tokens_details": None, "total_tokens": 2}}}),
            ])
            return self._send(200, body, "text/event-stream")
        self._send(200, b"{}")
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
