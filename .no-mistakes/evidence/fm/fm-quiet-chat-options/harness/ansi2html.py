import html, re, sys
BASE = ['#000000','#cd3131','#0dbc79','#e5e510','#2472c8','#bc3fbc','#11a8cd','#e5e5e5','#666666','#f14c4c','#23d18b','#f5f543','#3b8eea','#d670d6','#29b8db','#ffffff']
def c256(n):
    if n < 16: return BASE[n]
    if n < 232:
        n -= 16; r, g, b = n // 36, (n // 6) % 6, n % 6
        f = lambda v: 0 if v == 0 else 55 + v * 40
        return '#%02x%02x%02x' % (f(r), f(g), f(b))
    v = 8 + (n - 232) * 10; return '#%02x%02x%02x' % (v, v, v)
def conv(text):
    out = []; st = {}
    def span(s):
        if not s: return
        css = []
        if 'fg' in st: css.append('color:%s' % st['fg'])
        if 'bg' in st: css.append('background:%s' % st['bg'])
        if st.get('b'): css.append('font-weight:bold')
        if st.get('d'): css.append('opacity:.6')
        if st.get('i'): css.append('font-style:italic')
        out.append('<span style="%s">%s</span>' % (';'.join(css), html.escape(s)) if css else html.escape(s))
    pos = 0
    for m in re.finditer(r'\x1b\[([0-9;:]*)m', text):
        span(text[pos:m.start()]); pos = m.end()
        ps = [int(x) if x.isdigit() else 0 for x in re.split('[;:]', m.group(1) or '0')]
        i = 0
        while i < len(ps):
            p = ps[i]
            if p == 0: st.clear()
            elif p == 1: st['b'] = 1
            elif p == 2: st['d'] = 1
            elif p == 3: st['i'] = 1
            elif p == 22: st.pop('b', None); st.pop('d', None)
            elif p == 23: st.pop('i', None)
            elif 30 <= p <= 37: st['fg'] = BASE[p - 30]
            elif 90 <= p <= 97: st['fg'] = BASE[p - 82]
            elif 40 <= p <= 47: st['bg'] = BASE[p - 40]
            elif 100 <= p <= 107: st['bg'] = BASE[p - 92]
            elif p == 39: st.pop('fg', None)
            elif p == 49: st.pop('bg', None)
            elif p in (38, 48) and i + 1 < len(ps):
                k = 'fg' if p == 38 else 'bg'
                if ps[i + 1] == 5 and i + 2 < len(ps): st[k] = c256(ps[i + 2]); i += 2
                elif ps[i + 1] == 2 and i + 4 < len(ps): st[k] = '#%02x%02x%02x' % tuple(ps[i + 2:i + 5]); i += 4
            i += 1
    span(text[pos:])
    return ''.join(out)
panels = []
args = sys.argv[2:]
for j in range(0, len(args), 2):
    title, path = args[j], args[j + 1]
    raw = open(path, encoding='utf-8', errors='replace').read().rstrip('\n')
    lines = raw.split('\n')
    while lines and not re.sub(r'\x1b\[[0-9;:]*m', '', lines[0]).strip(): lines.pop(0)
    # drop long runs of blank lines
    keep = []; blank = 0
    for l in lines:
        if not re.sub(r'\x1b\[[0-9;:]*m', '', l).strip():
            blank += 1
            if blank > 1: continue
        else: blank = 0
        keep.append(l)
    panels.append('<section><h2>%s</h2><pre>%s</pre></section>' % (html.escape(title), conv('\n'.join(keep))))
open(sys.argv[1], 'w').write('''<!doctype html><meta charset="utf-8"><title>quiet-chat live check</title>
<style>body{background:#111;color:#ddd;font-family:sans-serif;margin:16px}section{display:inline-block;vertical-align:top;margin:8px;width:820px}
h2{font-size:15px;color:#9cf;margin:4px 0}pre{background:#1e1e1e;color:#e5e5e5;padding:10px;border:1px solid #444;font:12px/1.25 "DejaVu Sans Mono",monospace;white-space:pre;overflow:hidden}</style>
<h1 style="font-size:18px">quiet-chat on Claude Code 2.1.355 — real TUI in tmux, disposable homes, local stand-in model API</h1>
''' + '\n'.join(panels))
