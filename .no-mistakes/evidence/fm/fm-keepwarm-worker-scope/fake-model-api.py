#!/usr/bin/env python3
"""Localhost stand-in for the model API only: fixed replies, plus the two tool
calls the emitted supervision text asks for on a watcher wake (run the wake
handler, then the acknowledgement it prints). Claude Code, its hooks, firstmate,
treehouse and tmux are all real; this just answers each request with fixed text
and reports a one-hour cache write, which is what the keep-warm hook checks for."""
import json, sys, time, threading, re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
LOG = sys.argv[1]; lock = threading.Lock(); n = 0

def text_of(c):
    if isinstance(c, str): return c
    return "\n".join(b.get("text") or (text_of(b.get("content")) if b.get("type") == "tool_result" else "") or ""
                     for b in c if isinstance(b, dict))

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def _json(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b))); self.end_headers()
        if self.command != "HEAD": self.wfile.write(b)
    def do_HEAD(self): self._json(200, {})
    def do_GET(self): self._json(200, {"data": [], "has_more": False})
    def do_POST(self):
        global n
        body = self.rfile.read(int(self.headers.get("content-length") or 0))
        try: req = json.loads(body)
        except Exception: req = {}
        if "count_tokens" in self.path: return self._json(200, {"input_tokens": 100})
        if "/messages" not in self.path: return self._json(200, {})
        msgs = req.get("messages") or []
        sysm = req.get("system") or ""; sysm = sysm if isinstance(sysm, str) else text_of(sysm)
        blob = sysm + "\n" + "\n".join(text_of(m.get("content")) for m in msgs)
        cwd = re.search(r"(?:Primary working directory|Working directory|cwd): *(\S+)", blob)
        users = [text_of(m.get("content")) for m in msgs if m.get("role") == "user"]
        last = users[-1] if users else ""
        kind = ("keep-warm notice" if "firstmate keep-warm - not a wake" in last else
                "watcher wake" if "firstmate watcher wake" in last else "prompt")
        reply = "Captain, shipshape." if kind == "keep-warm notice" else "READY"
        cmd = None
        lastc = (msgs[-1].get("content") if msgs else None) or ""
        is_result = isinstance(lastc, list) and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in lastc)
        if req.get("tools"):
            if is_result:
                kind = "tool result"
                ack = re.search(r"WAKE_ACK_REQUIRED: after handling completes run (bin/fm-wake-drain\.sh [\w. -]+)", last)
                if ack: cmd = ack.group(1).strip()
            elif kind == "watcher wake": cmd = "bin/fm-wake-handle.sh"
        reason = re.findall(r"^(?:signal|stale|check|heartbeat).*$", last, re.M) if kind == "watcher wake" else []
        with lock:
            n += 1; mid = "msg_lab%06d" % n
            with open(LOG, "a") as f:
                f.write(json.dumps({"t": time.strftime("%H:%M:%S"), "cwd": cwd.group(1) if cwd else None,
                    "tools": len(req.get("tools") or []), "kind": kind, "reason": reason, "ran": cmd, "last": last[-400:]}) + "\n")
        usage = {"input_tokens": 5, "cache_creation_input_tokens": 50, "cache_read_input_tokens": 1000,
                 "cache_creation": {"ephemeral_1h_input_tokens": 50, "ephemeral_5m_input_tokens": 0}, "output_tokens": 4}
        msg = {"id": mid, "type": "message", "role": "assistant", "model": req.get("model", "lab"),
               "content": [], "stop_reason": None, "stop_sequence": None, "usage": usage}
        if not req.get("stream"):
            msg["content"] = [{"type": "text", "text": reply}]; msg["stop_reason"] = "end_turn"; cmd = None
            return self._json(200, msg)
        if cmd:
            block = {"type": "tool_use", "id": "toolu_" + mid, "name": "Bash", "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps({"command": cmd, "description": "Follow the wake protocol"})}
        else:
            block, delta = {"type": "text", "text": ""}, {"type": "text_delta", "text": reply}
        ev = [("message_start", {"message": msg}),
              ("content_block_start", {"index": 0, "content_block": block}),
              ("content_block_delta", {"index": 0, "delta": delta}),
              ("content_block_stop", {"index": 0}),
              ("message_delta", {"delta": {"stop_reason": "tool_use" if cmd else "end_turn", "stop_sequence": None}, "usage": usage}),
              ("message_stop", {})]
        out = "".join("event: %s\ndata: %s\n\n" % (k, json.dumps({"type": k, **v})) for k, v in ev).encode()
        self.send_response(200); self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(out))); self.end_headers(); self.wfile.write(out)

s = ThreadingHTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
