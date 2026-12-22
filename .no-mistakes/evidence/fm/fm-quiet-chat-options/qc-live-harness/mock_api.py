import json, sys, time, http.server, threading, uuid

LOG = open(sys.argv[2], 'a')

def log(*a):
    LOG.write(' '.join(str(x) for x in a) + '\n'); LOG.flush()

FOLLOW = {
    'toolu_ls': [('text', 'Captain, there are two files here: README and notes.')],
    'toolu_perm': [('text', 'Captain, shipshape.')],
    'toolu_bg': [('text', 'Captain, shipshape.')],
    'toolu_slow': [('text', 'Captain, shipshape.')],
}

def script_for(body):
    msgs = body.get('messages', [])
    users = [m for m in msgs if m.get('role') == 'user']
    last = users[-1] if users else {'content': ''}
    content = last.get('content')
    if isinstance(content, str):
        content = [{'type': 'text', 'text': content}]
    asst = [m for m in msgs if m.get('role') == 'assistant']
    pending = set()
    if asst and msgs.index(asst[-1]) < msgs.index(last):
        ac = asst[-1].get('content')
        if isinstance(ac, list):
            pending = {x.get('id') for x in ac if x.get('type') == 'tool_use'}
    for x in content:
        if x.get('type') == 'tool_result' and x.get('tool_use_id') in pending:
            return FOLLOW.get(x.get('tool_use_id').rsplit('_', 1)[0], [('text', 'Captain, shipshape.')])
    texts = [x.get('text', '') for x in content if x.get('type') == 'text' and not x.get('text', '').lstrip().startswith('<system-reminder>')]
    text = texts[-1] if texts else ''
    if 'QC-LS' in text:
        return [('text', 'Checking the files.'), ('tool', 'toolu_ls', 'Bash', {'command': 'ls', 'description': 'List files'})]
    if 'QC-NEWS' in text:
        return [('text', 'Captain, shipshape. Also, the PR is ready.')]
    if 'QC-PERM' in text:
        return [('tool', 'toolu_perm', 'Bash', {'command': 'touch qc-perm-file.txt', 'description': 'Create a marker file'})]
    if 'QC-BG' in text:
        return [('tool', 'toolu_bg', 'Bash', {'command': 'sleep 2; echo bg-done', 'description': 'Wait in background', 'run_in_background': True})]
    if 'QC-SLOW' in text:
        time.sleep(31)
        return [('tool', 'toolu_slow', 'Bash', {'command': 'ls', 'description': 'List files again'})]
    if 'QC-HELLO' in text:
        return [('text', 'Captain, here is my reply to you.')]
    return [('text', 'Captain, shipshape.')]

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass
    def _json(self, obj, code=200):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(data)))
        self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        log('GET', self.path)
        self._json({'data': [], 'has_more': False})
    def do_HEAD(self):
        self.send_response(200); self.send_header('content-length', '0'); self.end_headers()
    def do_POST(self):
        n = int(self.headers.get('content-length', 0))
        raw = self.rfile.read(n)
        try: body = json.loads(raw)
        except Exception: body = {}
        path = self.path.split('?')[0]
        if path.endswith('/count_tokens'):
            return self._json({'input_tokens': 100})
        if not path.endswith('/v1/messages'):
            log('POST other', self.path)
            return self._json({})
        tools = [t.get('name') for t in body.get('tools', []) or []]
        main = 'Bash' in tools
        if main:
            steps = script_for(body)
        else:
            steps = [('text', 'QC session')]
        log('POST', 'main' if main else 'side', json.dumps(steps)[:200])
        model = body.get('model', 'claude-test')
        blocks = []
        for s in steps:
            if s[0] == 'text': blocks.append({'type': 'text', 'text': s[1]})
            else: blocks.append({'type': 'tool_use', 'id': s[1] + '_' + uuid.uuid4().hex[:8], 'name': s[2], 'input': s[3]})
        stop = 'tool_use' if any(b['type'] == 'tool_use' for b in blocks) else 'end_turn'
        if not body.get('stream'):
            return self._json({'id': 'msg_' + uuid.uuid4().hex, 'type': 'message', 'role': 'assistant', 'model': model,
                               'content': blocks, 'stop_reason': stop, 'stop_sequence': None,
                               'usage': {'input_tokens': 10, 'output_tokens': 5}})
        self.send_response(200)
        self.send_header('content-type', 'text/event-stream')
        self.send_header('cache-control', 'no-cache')
        self.send_header('connection', 'close')
        self.end_headers()
        def ev(name, data):
            self.wfile.write(f'event: {name}\ndata: {json.dumps(data)}\n\n'.encode()); self.wfile.flush()
        ev('message_start', {'type': 'message_start', 'message': {'id': 'msg_' + uuid.uuid4().hex, 'type': 'message', 'role': 'assistant',
            'model': model, 'content': [], 'stop_reason': None, 'stop_sequence': None,
            'usage': {'input_tokens': 10, 'output_tokens': 1}}})
        for i, b in enumerate(blocks):
            if b['type'] == 'text':
                ev('content_block_start', {'type': 'content_block_start', 'index': i, 'content_block': {'type': 'text', 'text': ''}})
                ev('content_block_delta', {'type': 'content_block_delta', 'index': i, 'delta': {'type': 'text_delta', 'text': b['text']}})
            else:
                ev('content_block_start', {'type': 'content_block_start', 'index': i, 'content_block': {'type': 'tool_use', 'id': b['id'], 'name': b['name'], 'input': {}}})
                ev('content_block_delta', {'type': 'content_block_delta', 'index': i, 'delta': {'type': 'input_json_delta', 'partial_json': json.dumps(b['input'])}})
            ev('content_block_stop', {'type': 'content_block_stop', 'index': i})
        ev('message_delta', {'type': 'message_delta', 'delta': {'stop_reason': stop, 'stop_sequence': None}, 'usage': {'output_tokens': 5}})
        ev('message_stop', {'type': 'message_stop'})
        self.close_connection = True

class S(http.server.ThreadingHTTPServer):
    daemon_threads = True

S(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
