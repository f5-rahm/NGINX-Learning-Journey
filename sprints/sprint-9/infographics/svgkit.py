"""Tiny SVG toolkit for the Sprint 9 Day 2 infographics: font metrics from TTF, wrapping, cards."""
import struct, html, os

FONTDIR = os.environ.get('FONTDIR', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'fonts'))


class Metrics:
    def __init__(self, path):
        d = open(path, 'rb').read()
        n = struct.unpack('>H', d[4:6])[0]
        t = {}
        for i in range(n):
            tag, _, off, ln = struct.unpack('>4sIII', d[12 + 16 * i:28 + 16 * i])
            t[tag.decode()] = (off, ln)
        self.upm = struct.unpack('>H', d[t['head'][0] + 18:t['head'][0] + 20])[0]
        nhm = struct.unpack('>H', d[t['hhea'][0] + 34:t['hhea'][0] + 36])[0]
        ho = t['hmtx'][0]
        adv = [struct.unpack('>H', d[ho + 4 * i:ho + 4 * i + 2])[0] for i in range(nhm)]
        co = t['cmap'][0]
        nt = struct.unpack('>H', d[co + 2:co + 4])[0]
        sub = None
        for i in range(nt):
            pid, eid, off = struct.unpack('>HHI', d[co + 4 + 8 * i:co + 12 + 8 * i])
            fmt = struct.unpack('>H', d[co + off:co + off + 2])[0]
            if fmt == 4 and pid in (0, 3):
                sub = co + off
                break
        segx2 = struct.unpack('>H', d[sub + 6:sub + 8])[0]
        seg = segx2 // 2
        ends = struct.unpack('>%dH' % seg, d[sub + 14:sub + 14 + segx2])
        starts = struct.unpack('>%dH' % seg, d[sub + 16 + segx2:sub + 16 + 2 * segx2])
        deltas = struct.unpack('>%dh' % seg, d[sub + 16 + 2 * segx2:sub + 16 + 3 * segx2])
        ro = sub + 16 + 3 * segx2
        roffs = struct.unpack('>%dH' % seg, d[ro:ro + segx2])
        self.w = {}
        for s in range(seg):
            for c in range(starts[s], min(ends[s], 0x2FFF) + 1):
                if c == 0xFFFF:
                    continue
                if roffs[s] == 0:
                    g = (c + deltas[s]) & 0xFFFF
                else:
                    a = ro + 2 * s + roffs[s] + 2 * (c - starts[s])
                    g = struct.unpack('>H', d[a:a + 2])[0]
                    if g:
                        g = (g + deltas[s]) & 0xFFFF
                self.w[c] = adv[min(g, nhm - 1)]
        self.default = self.w.get(ord('n'), self.upm // 2)

    def width(self, s, size):
        return sum(self.w.get(ord(ch), self.default) for ch in s) * size / self.upm


FONTS = {
    ('sans', False): Metrics(os.path.join(FONTDIR, 'Lato-Regular.ttf')),
    ('sans', True): Metrics(os.path.join(FONTDIR, 'Lato-Bold.ttf')),
    ('mono', False): Metrics(os.path.join(FONTDIR, 'DejaVuSansMono.ttf')),
    ('mono', True): Metrics(os.path.join(FONTDIR, 'DejaVuSansMono-Bold.ttf')),
}
FAMILY = {'sans': 'Lato', 'mono': 'DejaVu Sans Mono'}


def tw(s, size, bold=False, face='sans'):
    return FONTS[(face, bold)].width(s, size)


def runs_width(runs, size):
    return sum(tw(t, size, b, f) for t, b, f in runs)


def parse_runs(s):
    """Inline markup: **bold**, `mono`. Returns [(text, bold, face)]."""
    out, bold, mono, buf = [], False, False, ''
    i = 0
    while i < len(s):
        if s.startswith('**', i):
            if buf:
                out.append((buf, bold, 'mono' if mono else 'sans'))
            buf, bold = '', not bold
            i += 2
            continue
        if s[i] == '`':
            if buf:
                out.append((buf, bold, 'mono' if mono else 'sans'))
            buf, mono = '', not mono
            i += 1
            continue
        buf += s[i]
        i += 1
    if buf:
        out.append((buf, bold, 'mono' if mono else 'sans'))
    return out


def wrap(s, size, maxw, mono_scale=0.92):
    """Wrap marked-up text to lines of runs."""
    words = []
    for t, b, f in parse_runs(s):
        parts = t.split(' ')
        for k, p in enumerate(parts):
            if k > 0:
                words.append(None)  # space marker
            if p:
                words.append((p, b, f))
    lines, cur, curw, pend_space = [], [], 0.0, False
    for w in words:
        if w is None:
            pend_space = True
            continue
        fs = size * (mono_scale if w[2] == 'mono' else 1)
        ww = tw(w[0], fs, w[1], w[2])
        sp = tw(' ', size) if (pend_space and cur) else 0
        if cur and curw + sp + ww > maxw:
            lines.append(cur)
            cur, curw = [w], ww
        else:
            if sp:
                cur.append((' ', False, 'sans'))
            cur.append(w)
            curw += sp + ww
        pend_space = False
    if cur:
        lines.append(cur)
    return lines


class SVG:
    def __init__(self, w, h=0):
        self.w, self.h, self.items = w, h, []

    def add(self, s):
        self.items.append(s)

    def rect(self, x, y, w, h, fill, stroke=None, sw=1.5, rx=8, dash=None):
        st = f' stroke="{stroke}" stroke-width="{sw}"' if stroke else ''
        if dash:
            st += f' stroke-dasharray="{dash}"'
        self.add(f'<rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" rx="{rx}" fill="{fill}"{st}/>')

    def line(self, x1, y1, x2, y2, stroke, sw=2, dash=None, arrow=False):
        st = f' stroke-dasharray="{dash}"' if dash else ''
        mk = ' marker-end="url(#arr)"' if arrow else ''
        self.add(f'<line x1="{x1:.1f}" y1="{y1:.1f}" x2="{x2:.1f}" y2="{y2:.1f}" stroke="{stroke}" stroke-width="{sw}"{st}{mk}/>')

    def text_runs(self, x, y, runs, size, fill, anchor='start', mono_scale=0.92):
        if anchor != 'start':
            wsum = sum(tw(t, size * (mono_scale if f == 'mono' else 1), b, f) for t, b, f in runs)
            x = x - wsum / (2 if anchor == 'middle' else 1)
        parts = []
        for t, b, f in runs:
            fs = size * (mono_scale if f == 'mono' else 1)
            attrs = f' font-family="{FAMILY[f]}" font-size="{fs:.1f}"'
            if b:
                attrs += ' font-weight="bold"'
            parts.append(f'<tspan{attrs}>{html.escape(t)}</tspan>')
        self.add(f'<text x="{x:.1f}" y="{y:.1f}" fill="{fill}" xml:space="preserve">{"".join(parts)}</text>')

    def text(self, x, y, s, size, fill, anchor='start', bold=False):
        self.text_runs(x, y, parse_runs(f'**{s}**' if bold else s), size, fill, anchor)

    def para(self, x, y, s, size, fill, maxw, lh=None):
        """Wrapped paragraph; returns y after last line (baseline + descent gap)."""
        lh = lh or size * 1.36
        for ln in wrap(s, size, maxw):
            self.text_runs(x, y, ln, size, fill)
            y += lh
        return y

    def para_h(self, s, size, maxw, lh=None):
        lh = lh or size * 1.36
        return len(wrap(s, size, maxw)) * lh

    def pill(self, x, y, label, bg, fg='#FFFFFF', size=12, padx=10, h=22):
        w = tw(label, size, True) + 2 * padx
        self.rect(x, y, w, h, bg, rx=h / 2)
        self.text(x + w / 2, y + h / 2 + size * 0.36, label, size, fg, anchor='middle', bold=True)
        return w

    def save(self, path):
        head = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{self.w}" height="{self.h}" '
                f'viewBox="0 0 {self.w} {self.h}" font-family="Lato">\n'
                '<defs><marker id="arr" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
                'orient="auto-start-reverse"><path d="M0,0 L10,5 L0,10 z" fill="#4B5563"/></marker></defs>\n'
                f'<rect x="0" y="0" width="{self.w}" height="{self.h}" fill="#FFFFFF"/>\n')
        open(path, 'w').write(head + '\n'.join(self.items) + '\n</svg>\n')
