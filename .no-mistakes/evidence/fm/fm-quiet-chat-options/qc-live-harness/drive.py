import subprocess, time, sys, os, re
SOCK = 'qc-live-sock'
R = '/tmp/qc-live/env'
EVID = '~/.no-mistakes/evidence/01MAF1MFB8TE4GNQ2DKTC9FWFJ'
KEY = open('/tmp/qc-live/key').read().strip()
PORT = os.environ.get('QC_PORT', '18765')

def tmux(*a, check=True):
    return subprocess.run(['tmux', '-L', SOCK, '-f', '/dev/null', *a], capture_output=True, text=True, check=check)

def start(name, cwd, extra=''):
    env = (f'env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT HOME={R}/cfg CLAUDE_CONFIG_DIR={R}/cfg ANTHROPIC_BASE_URL=http://127.0.0.1:{PORT} '
           f'ANTHROPIC_API_KEY={KEY} CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1 '
           f'TERM=xterm-256color COLORTERM=truecolor')
    tmux('new-session', '-d', '-s', name, '-x', '150', '-y', '45', '-c', cwd, f'{env} ~/.local/bin/claude {extra}; sleep 600')

def screen(name, esc=False):
    a = ['capture-pane', '-p', '-t', name] + (['-e'] if esc else []) + ['-S', '-2000']
    return tmux(*a).stdout

def wait_for(name, pat, timeout=40):
    t0 = time.time()
    while time.time() - t0 < timeout:
        s = screen(name)
        if re.search(pat, s): return s
        time.sleep(0.5)
    raise SystemExit(f'TIMEOUT waiting for {pat!r} in {name}:\n{screen(name)}')

def send(name, *keys):
    tmux('send-keys', '-t', name, *keys)

def typeln(name, text):
    tmux('send-keys', '-t', name, '-l', text); time.sleep(0.4); tmux('send-keys', '-t', name, 'Enter')

def save(name, label):
    open(f'{EVID}/{label}.txt', 'w').write(screen(name))
    open(f'{EVID}/{label}.ansi', 'w').write(screen(name, esc=True))

def kill(name):
    tmux('kill-session', '-t', name, check=False)
