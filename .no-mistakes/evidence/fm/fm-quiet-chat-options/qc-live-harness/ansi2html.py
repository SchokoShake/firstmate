import re, html, sys
BASE = ['#000000','#cd3131','#0dbc79','#e5e510','#2472c8','#bc3fbc','#11a8cd','#e5e5e5','#666666','#f14c4c','#23d18b','#f5f543','#3b8eea','#d670d6','#29b8db','#ffffff']
def c256(n):
    if n < 16: return BASE[n]
    if n < 232:
        n -= 16; r, g, b = n // 36, (n // 6) % 6, n % 6
        f = lambda v: 0 if v == 0 else 55 + v * 40
        return '#%02x%02x%02x' % (f(r), f(g), f(b))
    v = 8 + (n - 232) * 10; return '#%02x%02x%02x' % (v, v, v)
def convert(text):
    st = {}; out = []; pos = 0
    def span(s):
        if not s: return
        css = []
        fg, bg = st.get('fg'), st.get('bg')
        if st.get('inv'): fg, bg = (bg or '#1e1e1e'), (fg or '#d4d4d4')
        if fg: css.append(f'color:{fg}')
        if bg: css.append(f'background:{bg}')
        if st.get('b'): css.append('font-weight:bold')
        if st.get('dim'): css.append('opacity:.6')
        if st.get('i'): css.append('font-style:italic')
        if st.get('u'): css.append('text-decoration:underline')
        out.append(f'<span style="{";".join(css)}">{html.escape(s)}</span>' if css else html.escape(s))
    for m in re.finditer(r'\x1b\[([0-9;:]*)m|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[A-Za-ln-z]', text):
        span(text[pos:m.start()]); pos = m.end()
        if m.group(0).endswith('m') and m.group(0).startswith('\x1b['):
            codes = [int(x) if x else 0 for x in re.split('[;:]', m.group(1) or '0')]
            i = 0
            while i < len(codes):
                c = codes[i]
                if c == 0: st = {}
                elif c == 1: st['b'] = True
                elif c == 2: st['dim'] = True
                elif c == 3: st['i'] = True
                elif c == 4: st['u'] = True
                elif c == 7: st['inv'] = True
                elif c == 22: st.pop('b', None); st.pop('dim', None)
                elif c == 23: st.pop('i', None)
                elif c == 24: st.pop('u', None)
                elif c == 27: st.pop('inv', None)
                elif 30 <= c <= 37: st['fg'] = BASE[c - 30]
                elif 90 <= c <= 97: st['fg'] = BASE[c - 82]
                elif 40 <= c <= 47: st['bg'] = BASE[c - 40]
                elif 100 <= c <= 107: st['bg'] = BASE[c - 92]
                elif c == 39: st.pop('fg', None)
                elif c == 49: st.pop('bg', None)
                elif c in (38, 48):
                    k = 'fg' if c == 38 else 'bg'
                    if i + 1 < len(codes) and codes[i+1] == 5: st[k] = c256(codes[i+2]); i += 2
                    elif i + 1 < len(codes) and codes[i+1] == 2: st[k] = '#%02x%02x%02x' % tuple(codes[i+2:i+5]); i += 4
                i += 1
    span(text[pos:])
    return ''.join(out)
def trim(text):
    lines = text.rstrip('\n').split('\n')
    keep = []; blank = 0
    for l in lines:
        if not re.sub(r'\x1b\[[0-9;:]*m', '', l).strip():
            blank += 1
            if blank > 1: continue
        else: blank = 0
        keep.append(l)
    return '\n'.join(keep)
E = sys.argv[1]
panels = [
 ('Main firstmate window (quiet-chat on)', 'main-normal', 'Captain\'s words and firstmate\'s text only: no Bash rows, no timer lines, no "Captain, shipshape." replies, no background-task notice.'),
 ('Worker window (git worktree): full view', 'worker-normal', 'Same scripted turns: tool rows, timer lines, background notice and no-news replies all drawn.'),
 ('Second mate home (.fm-secondmate-home): full view', 'secondmate-normal', 'Same scripted turns: full view kept.'),
 ('Main window, Ctrl+O', 'main-ctrl-o', 'Detail is back: Bash(...) rows, tool output, timer lines, "Background command ... completed". The exact no-news reply stays hidden (documented).'),
 ('Main window, permission question', 'main-permission', 'The Bash permission dialog for touch is drawn in full.'),
 ('Off switch: /plugin disable quiet-chat@skills-dir', 'off-switch-disabled', 'After closing the menu Claude Code reloads plugins; rows are drawn again, including earlier ones.'),
 ('On again: /plugin enable quiet-chat@skills-dir', 'off-switch-reenabled', 'Quiet again; the redraw hides the noise of earlier turns too.'),
 ('Open session before the mod existed', 'reload-before', 'Full view: the mod is not in the repo yet.'),
 ('Same session after adding the mod and /reload-plugins', 'reload-after', '"Reloaded: 1 plugin"; the new turn and the redrawn earlier turn are quiet.'),
]
body = []
for title, f, note in panels:
    t = open(f'{E}/{f}.ansi').read()
    body.append(f'<section><h2>{html.escape(title)}</h2><p>{html.escape(note)}</p><pre>{convert(trim(t))}</pre><p class="src">source: {f}.txt / {f}.ansi (tmux capture of the real Claude Code 2.1.355 TUI)</p></section>')
page = f'''<!doctype html><html><head><meta charset="utf-8"><title>quiet-chat live check</title><style>
body{{background:#111;color:#ddd;font-family:system-ui,sans-serif;margin:16px}}
h1{{font-size:20px}} h2{{font-size:15px;margin:0 0 4px}} p{{margin:2px 0 6px;font-size:12px;color:#aaa}} .src{{font-size:11px;color:#777}}
section{{border:1px solid #333;border-radius:6px;padding:10px;margin-bottom:14px;background:#181818}}
pre{{background:#1e1e1e;color:#d4d4d4;font:12px/1.25 "DejaVu Sans Mono",monospace;padding:8px;overflow:hidden;white-space:pre;margin:0}}
</style></head><body><h1>quiet-chat: real Claude Code TUI in tmux, scripted local model API, disposable repos</h1>{"".join(body)}</body></html>'''
open(f'{E}/quiet-chat-live-check.html', 'w').write(page)
print('ok')
