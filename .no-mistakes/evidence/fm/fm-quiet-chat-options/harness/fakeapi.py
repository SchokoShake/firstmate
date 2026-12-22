# Local stand-in for the Anthropic Messages API: scripted replies keyed on a marker in the user's prompt.
import json, sys, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = open(sys.argv[2], 'a', buffering=1)

def text_of(content):
    if isinstance(content, str):
        return content
    out = []
    for b in content:
        if b.get('type') == 'text':
            out.append(b.get('text', ''))
        elif b.get('type') == 'tool_result':
            out.append('[tool_result %s]' % b.get('tool_use_id'))
    return '\n'.join(out)

def plan(body):
    tools = [t.get('name') for t in body.get('tools') or []]
    msgs = body.get('messages') or []
    last = msgs[-1] if msgs else {'content': ''}
    content = last.get('content')
    if 'Bash' not in tools:
        return [('text', 'ok')]
    if isinstance(content, list):
        for b in content:
            if b.get('type') == 'tool_result':
                tid = b.get('tool_use_id', '')
                if tid.startswith('toolu_ls'):
                    return [('text', 'Captain, shipshape.')]
                if tid.startswith('toolu_touch'):
                    return [('text', 'Captain, I made the file qc-made.txt.')]
                if tid.startswith('toolu_bg'):
                    return [('text', 'Captain, the watch is running.')]
                return [('text', 'Captain, done.')]
    t = text_of(content)
    if 'task-notification' in t or 'QCWAKE' in t:
        return [('text', 'Captain, shipshape.')]
    if 'QC1' in t:
        return [('tool', 'toolu_ls_%s' % uuid.uuid4().hex[:8], 'Bash', {'command': 'ls -la', 'description': 'List files QCVISIBLE'})]
    if 'QC2' in t:
        return [('text', 'Captain, the PR is ready.')]
    if 'QC3' in t:
        return [('text', 'Captain, shipshape. Also, PR 42 merged.')]
    if 'QC4' in t:
        return [('tool', 'toolu_touch_%s' % uuid.uuid4().hex[:8], 'Bash', {'command': 'touch qc-made.txt', 'description': 'Create qc-made.txt'})]
    if 'QC5' in t:
        return [('tool', 'toolu_bg_%s' % uuid.uuid4().hex[:8], 'Bash', {'command': 'sleep 3; echo watch-finished', 'description': 'Background watch QCBG', 'run_in_background': True})]
    return [('text', 'Captain, shipshape.')]

class H(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a):
        pass
    def _send(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        LOG.write('GET %s\n' % self.path)
        self._send(404, {'type': 'error', 'error': {'type': 'not_found_error', 'message': 'no'}})
    def do_HEAD(self):
        self.send_response(200); self.send_header('content-length', '0'); self.end_headers()
    def do_POST(self):
        n = int(self.headers.get('content-length') or 0)
        raw = self.rfile.read(n)
        try:
            body = json.loads(raw or b'{}')
        except Exception:
            body = {}
        if 'count_tokens' in self.path:
            LOG.write('POST %s count_tokens\n' % self.path)
            return self._send(200, {'input_tokens': 100})
        if not self.path.startswith('/v1/messages'):
            LOG.write('POST %s (unhandled)\n' % self.path)
            return self._send(404, {'type': 'error', 'error': {'type': 'not_found_error', 'message': 'no'}})
        blocks = plan(body)
        msgs = body.get('messages') or []
        LOG.write('POST %s model=%s stream=%s tools=%d last=%r -> %r\n' % (
            self.path, body.get('model'), body.get('stream'), len(body.get('tools') or []),
            text_of(msgs[-1].get('content'))[-160:] if msgs else '', blocks))
        model = body.get('model', 'claude-test')
        stop = 'tool_use' if any(b[0] == 'tool' for b in blocks) else 'end_turn'
        if not body.get('stream'):
            content = []
            for b in blocks:
                if b[0] == 'text':
                    content.append({'type': 'text', 'text': b[1]})
                else:
                    content.append({'type': 'tool_use', 'id': b[1], 'name': b[2], 'input': b[3]})
            return self._send(200, {'id': 'msg_' + uuid.uuid4().hex, 'type': 'message', 'role': 'assistant', 'model': model,
                                    'content': content, 'stop_reason': stop, 'stop_sequence': None,
                                    'usage': {'input_tokens': 100, 'output_tokens': 10}})
        self.send_response(200)
        self.send_header('content-type', 'text/event-stream')
        self.send_header('cache-control', 'no-cache')
        self.send_header('connection', 'close')
        self.end_headers()
        def ev(name, obj):
            self.wfile.write(('event: %s\ndata: %s\n\n' % (name, json.dumps(obj))).encode())
            self.wfile.flush()
        ev('message_start', {'type': 'message_start', 'message': {'id': 'msg_' + uuid.uuid4().hex, 'type': 'message', 'role': 'assistant',
             'model': model, 'content': [], 'stop_reason': None, 'stop_sequence': None,
             'usage': {'input_tokens': 100, 'output_tokens': 1, 'cache_creation_input_tokens': 0, 'cache_read_input_tokens': 0}}})
        for i, b in enumerate(blocks):
            if b[0] == 'text':
                ev('content_block_start', {'type': 'content_block_start', 'index': i, 'content_block': {'type': 'text', 'text': ''}})
                ev('content_block_delta', {'type': 'content_block_delta', 'index': i, 'delta': {'type': 'text_delta', 'text': b[1]}})
            else:
                ev('content_block_start', {'type': 'content_block_start', 'index': i, 'content_block': {'type': 'tool_use', 'id': b[1], 'name': b[2], 'input': {}}})
                ev('content_block_delta', {'type': 'content_block_delta', 'index': i, 'delta': {'type': 'input_json_delta', 'partial_json': json.dumps(b[3])}})
            ev('content_block_stop', {'type': 'content_block_stop', 'index': i})
        ev('message_delta', {'type': 'message_delta', 'delta': {'stop_reason': stop, 'stop_sequence': None}, 'usage': {'output_tokens': 10}})
        ev('message_stop', {'type': 'message_stop'})
        self.close_connection = True

ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
