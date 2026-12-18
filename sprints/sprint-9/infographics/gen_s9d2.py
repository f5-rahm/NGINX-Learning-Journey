import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from svgkit import SVG, tw

OUT = sys.argv[1] if len(sys.argv) > 1 else '.'
W = 1200
M = 24
INK, MUTED = '#1F1F1F', '#555555'

TEAMS = {
    'transit': ('TRANSIT TEAM', '#1D4ED8', '#EFF6FF', '#1E3A8A'),
    'platform': ('PLATFORM TEAM', '#7C3AED', '#F5F3FF', '#4C1D95'),
    'security': ('SECURITY TEAM', '#0F766E', '#F0FDFA', '#134E4A'),
}


def header(s, title, sub, y=46):
    s.text(M, y, title, 28, INK, bold=True)
    return s.para(M, y + 32, sub, 15.5, MUTED, W - 2 * M) + 4


def band(s, y, label, label_bg, body, fill, stroke, fg, h_pad=14):
    """A full-width band with a pill on the left and wrapped text."""
    pw = tw(label, 12, True) + 20
    tx = M + 16 + pw + 14
    bh = s.para_h(body, 14.5, W - M - 16 - tx) + 2 * h_pad - 4
    bh = max(bh, 50)
    s.rect(M, y, W - 2 * M, bh, fill, stroke)
    s.pill(M + 16, y + h_pad - 1, label, label_bg)
    s.para(tx, y + h_pad + 14, body, 14.5, fg, W - M - 16 - tx)
    return y + bh


# ---------------------------------------------------------------- Image A
def image_a():
    s = SVG(W)
    y = header(s, 'Walking the chain: one HTTPS route, three teams',
               'Sprint 9 Day 2 on NGINX Gateway Fabric 2.9 (Gateway API 1.7). Gateway API splits what one VirtualServer '
               'held across teams, and the objects find each other by **names each team has to share**. When a link is '
               'missing, the symptom shows up on one team\'s object and the fix lives in another team\'s namespace. '
               'Below: the real failure from the lab, where HTTPS answered every client with a TLS alert.')
    y += 8
    # legend
    x = M
    for k in ('transit', 'platform', 'security'):
        lab, c, _, _ = TEAMS[k]
        x += s.pill(x, y, lab, c) + 10
    s.text(x + 6, y + 16, 'owns the object', 14, MUTED)
    y += 58

    cx = [M, 330, 760]           # columns: object | status | link
    cw = [290, 410, W - M - 760]
    s.text(cx[0] + 4, y, 'OBJECT AND OWNER', 12.5, MUTED, bold=True)
    s.text(cx[1] + 4, y, 'WHAT ITS STATUS SAYS', 12.5, MUTED, bold=True)
    s.text(cx[2] + 4, y, 'WHAT POINTS TO THE NEXT HOP', 12.5, MUTED, bold=True)
    y += 12

    hops = [
        ('transit', 'HTTPRoute', '`transit/transit`',
         ('SYMPTOM', '#B91C1C', '#FEF2F2', '#991B1B',
          '`Accepted=False` `InvalidListener`. **The symptom shows up here**, on the app team\'s route, yet nothing in the route is wrong.'),
         '`parentRefs`: Gateway `copperline`, namespace `edge`, `sectionName: https`. Three names the platform team has to publish.'),
        ('platform', 'Gateway, listener https', '`edge/copperline`',
         ('CLUE', '#B91C1C', '#FEF2F2', '#991B1B',
          'Gateway `Accepted=True`, reason `ListenersNotValid`. Listener https: `Programmed=False`, `RefNotPermitted`. '
          'NGINX rejects every TLS handshake on 443.'),
         '`certificateRefs`: Secret `copperline-tls` in namespace `certs`, a namespace the platform team doesn\'t own.'),
        ('security', 'ReferenceGrant', 'in `certs`',
         ('CAUSE', '#B45309', '#FFFBEB', '#92400E',
          '**Missing.** Only the Secret\'s owner can write it, in the Secret\'s namespace. The platform team can\'t grant itself access.'),
         '`from`: Gateways in `edge`. `to`: Secret `copperline-tls` only, not every Secret in `certs`.'),
        ('security', 'Secret', '`certs/copperline-tls`',
         ('OK', '#047857', '#ECFDF5', '#065F46',
          'Fine all along. The key never leaves the security team\'s namespace: no copies.'),
         'End of the chain. The control plane reads it and pushes it to the NGINX data plane over the agent\'s connection.'),
    ]
    pad = 14
    for i, (team, kind, name, (tag, tagc, tfill, tfg, stxt), link) in enumerate(hops):
        lab, c, fill, fg = TEAMS[team]
        h_status = s.para_h(stxt, 14, cw[1] - 2 * pad) + 30
        h_link = s.para_h(link, 14, cw[2] - 2 * pad)
        h = max(h_status, h_link, 64) + 2 * pad - 4
        top = y + (34 if i else 10)
        if i:
            s.line(cx[0] + cw[0] / 2, top - 32, cx[0] + cw[0] / 2, top - 3, '#4B5563', 2.5, arrow=True)
            s.text(cx[0] + cw[0] / 2 + 12, top - 12, 'follow the ref', 12.5, MUTED)
        # object card
        s.rect(cx[0], top, cw[0], h, fill, c, 2)
        s.pill(cx[0] + pad, top + pad - 2, lab, c)
        s.text(cx[0] + pad, top + pad + 42, kind, 18, fg, bold=True)
        s.para(cx[0] + pad, top + pad + 66, name, 15, fg, cw[0] - 2 * pad)
        # status card
        s.rect(cx[1], top, cw[1], h, tfill, tagc)
        s.pill(cx[1] + pad, top + pad - 2, tag, tagc)
        s.para(cx[1] + pad, top + pad + 40, stxt, 14, tfg, cw[1] - 2 * pad)
        # link card
        s.rect(cx[2], top, cw[2], h, '#F9FAFB', '#9CA3AF')
        s.para(cx[2] + pad, top + pad + 14, link, 14, '#1F2937', cw[2] - 2 * pad)
        y = top + h
    y += 18
    y = band(s, y, 'THE FIX', '#047857',
             'The security team applies one ReferenceGrant in `certs`. The listener turns `Programmed=True`, the route '
             '`Accepted=True`, and HTTPS answers `HTTP/2 200`. **One object in a third namespace fixed a symptom two hops away.**',
             '#ECFDF5', '#047857', '#065F46')
    y += 22

    # how to walk it + keep it short, two columns
    colw = (W - 2 * M - 20) / 2
    lx, rx = M, M + colw + 20
    walk = [
        '**1.** Start at the route: read its status **per parent**, one entry per Gateway it asked for.',
        '**2.** Follow `parentRefs` to the Gateway, and read **that listener\'s** conditions, not only the Gateway\'s.',
        '**3.** Follow every reference (`certificateRefs`, `backendRefs`) into its namespace.',
        '**4.** In that namespace, look for the ReferenceGrant that should allow it.',
        'Same walk for backends: a Service in another namespace without a grant gives `ResolvedRefs=False` and a 500. '
        'And a condition holds **one** reason: fix the first problem to see the next.',
    ]
    keep = [
        ('Certificates next to the Gateway', 'cert-manager can issue into the Gateway\'s own namespace: no grant at all.'),
        ('A listener per team', 'With a ListenerSet the team owns its hostname and certificate end to end.'),
        ('Labels, not names', '`allowedRoutes` on a team label: onboarding a team is labelling a namespace.'),
        ('Guard rails', 'Admission policy for hostnames and paths, and alerts on `Accepted`, `ResolvedRefs`, `Programmed`.'),
    ]
    hl = 40 + sum(s.para_h(t, 14, colw - 28) + 6 for t in walk) + 8
    hr = 40 + sum(s.para_h(f'**{a}.** {b}', 14, colw - 28) + 6 for a, b in keep) + 8
    hb = max(hl, hr)
    s.rect(lx, y, colw, hb, '#F9FAFB', '#4B5563')
    s.text(lx + 14, y + 28, 'How to walk it', 17, INK, bold=True)
    yy = y + 54
    for t in walk:
        yy = s.para(lx + 14, yy, t, 14, '#1F2937', colw - 28) + 6
    s.rect(rx, y, colw, hb, '#F9FAFB', '#4B5563')
    s.text(rx + 14, y + 28, 'How teams keep the chain short', 17, INK, bold=True)
    yy = y + 54
    for a, b in keep:
        yy = s.para(rx + 14, yy, f'**{a}.** {b}', 14, '#1F2937', colw - 28) + 6
    y += hb + 22

    y = band(s, y, 'NIC', '#4B5563',
             'No chain, but copies. A VirtualServer\'s `tls.secret` must be in its own namespace (`certs/copperline-tls` '
             'is `Invalid`), so every team that terminates TLS holds its own copy of the key to protect and rotate. '
             'Fewer hops to walk, more secrets to manage.',
             '#F3F4F6', '#6B7280', '#1F2937')
    y += 12
    y = band(s, y, 'BIG-IP', '#B91C1C',
             'The virtual server\'s owner attaches the client SSL profile and the policies. In Gateway API the direction '
             'flips: the route attaches itself through `parentRefs`, and the listener owner and the certificate owner '
             'each have to opt in.',
             '#FEF2F2', '#B91C1C', '#7F1D1D')
    s.h = int(y + 24)
    s.save(os.path.join(OUT, 'walking-the-chain.svg'))


# ---------------------------------------------------------------- Image B
def num(s, x, y, n, r=13, bg='#111827'):
    s.add(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{r}" fill="{bg}"/>')
    s.text(x, y + 5, str(n), 14, '#FFFFFF', anchor='middle', bold=True)


def image_b():
    s = SVG(W)
    y = header(s, 'One request, two answers',
               'Sprint 9 Day 2: the same Copperline canary written for NGINX Gateway Fabric 2.9 (HTTPRoute) and '
               'F5 NGINX Ingress Controller 5.8 (VirtualServer). Testers send `X-Canary: always` to reach v2; everyone '
               'else is split 90/10. Then a tester typed it in capitals. Both controllers are right by their own rules.')
    y += 10
    # request pill
    req = 'GET /arrivals     X-Canary: ALWAYS'
    rw = tw(req, 17, True, 'mono') * 0.92 + 40
    s.rect(W / 2 - rw / 2, y, rw, 40, '#111827', rx=20)
    s.text_runs(W / 2, y + 26, [(req, True, 'mono')], 17, '#FFFFFF', anchor='middle')
    y += 40
    colw = (W - 2 * M - 24) / 2
    lx, rx = M, M + colw + 24
    s.line(W / 2, y, lx + colw / 2, y + 34, '#4B5563', 2.5, arrow=True)
    s.line(W / 2, y, rx + colw / 2, y + 34, '#4B5563', 2.5, arrow=True)
    y += 40
    # column headers
    for x, t in ((lx, 'NGINX Gateway Fabric: HTTPRoute'), (rx, 'NGINX Ingress Controller: VirtualServer')):
        s.rect(x, y, colw, 40, '#F3F4F6', '#6B7280')
        s.text(x + colw / 2, y + 26, t, 16.5, '#1F2937', anchor='middle', bold=True)
    y += 52

    ngf = [
        (None, 'generated `http.conf`', '`location /arrivals/` sets a match key and runs `js_content httpmatches.redirect`. '
         'The JavaScript is **fixed code in the NGF image**; NGF never writes code.'),
        (4, 'njs reads the request', 'Routing waits until the **whole request body** has arrived. Instant for a GET.'),
        (1, 'generated `matches.json`', 'The control plane **sorted** the rules by precedence, across every route on the host. '
         'njs takes the first hit:'),
        ('list', None, None),
        (None, 'internal redirect', '`/_ngf-internal-rule0-route2` → `split_clients $request_id`: 90% v1, 10% v2.'),
    ]
    nic = [
        (2, 'generated `.conf`: `map`', '`map $http_X_Canary` compares the value **case-insensitively**: '
         '`ALWAYS` = `always`. Worked out from headers alone, before any body is read.'),
        (1, 'generated `.conf`: `map` of results', 'A second `map` over the joined results picks the **first** `matches` '
         'entry that hit, **in the order you wrote them**: the header entry.'),
        (None, 'no split', '`proxy_pass` straight to arrivals-v2. `split_clients` is only for requests no entry matched.'),
    ]
    pad = 14

    def step_h(t, body, inner):
        return 30 + s.para_h(body, 14, inner) + 12

    def draw_steps(x, steps, y0):
        yy = y0
        inner = colw - 2 * pad - 30
        for i, (n, title, body) in enumerate(steps):
            if n == 'list':
                rows = [
                    ('X-Canary  Exact  always', 'no: `ALWAYS` ≠ `always`, Exact is case-sensitive', '#B91C1C', 2),
                    ('Cookie  RegEx  canary=always', 'no cookie sent', '#6B7280', None),
                    ('any: true (the 90/10 rule)', 'match', '#047857', None),
                ]
                for k, (rule, verdict, col, badge) in enumerate(rows):
                    rh = 46
                    s.rect(x + 30, yy, colw - 30, rh, '#FFFFFF', col, 1.5, rx=6)
                    s.text_runs(x + 44, yy + 19, [(f'{k + 1}. ' + rule, True, 'mono')], 13.5, '#1F2937')
                    s.text_runs(x + 44, yy + 38, [(t_, b_, f_) for t_, b_, f_ in __import__('svgkit').parse_runs(verdict)], 13.5, col)
                    if badge:
                        num(s, x + colw - 20, yy + rh / 2, badge, r=11)
                    yy += rh + 6
                s.line(x + colw / 2, yy, x + colw / 2, yy + 18, '#4B5563', 2, arrow=True)
                yy += 22
                continue
            h = step_h(title, body, inner)
            s.rect(x, yy, colw, h, '#F9FAFB', '#9CA3AF')
            s.text_runs(x + pad, yy + 22, __import__('svgkit').parse_runs(title), 13, '#6B7280')
            s.para(x + pad, yy + 44, body, 14, '#1F2937', inner)
            if n:
                num(s, x + colw - 22, yy + 22, n)
            yy += h
            if i < len(steps) - 1:
                s.line(x + colw / 2, yy, x + colw / 2, yy + 18, '#4B5563', 2, arrow=True)
                yy += 22
        return yy

    yl = draw_steps(lx, ngf, y)
    yr = draw_steps(rx, nic, y)
    y = max(yl, yr) + 22
    for x, yc in ((lx, yl), (rx, yr)):
        s.line(x + colw / 2, yc, x + colw / 2, y - 3, '#4B5563', 2, arrow=True)
    # results
    hres = max(30 + s.para_h(t_, 14, colw - 28) + 16 for t_ in ('Measured: 5 of 5 `ALWAYS` requests on v1. Lowercase `always` → v2, as intended.', 'Measured: 5 of 5 `ALWAYS` requests on v2. The cookie `canary=Always` → v2 as well.'))
    for x, lab, col, fill, fg, txt in (
            (lx, 'v1  STABLE', '#B91C1C', '#FEF2F2', '#991B1B', 'Measured: 5 of 5 `ALWAYS` requests on v1. Lowercase `always` → v2, as intended.'),
            (rx, 'v2  CANARY', '#047857', '#ECFDF5', '#065F46', 'Measured: 5 of 5 `ALWAYS` requests on v2. The cookie `canary=Always` → v2 as well.')):
        h = hres
        s.rect(x, y, colw, h, fill, col, 2)
        s.text(x + 14, y + 26, lab, 18, fg, bold=True)
        s.para(x + 14, y + 50, txt, 14, fg, colw - 28)
    y += hres + 14
    s.para(M, y + 8, 'No header, 100 requests: **v1 87 / v2 13 on both**. Both split with `split_clients $request_id`: per request, not sticky.',
           14, MUTED, W - 2 * M)
    y += 34

    cards = [
        (1, 'Who sets the order', 'NGF: **most specific wins**, across every team\'s routes on the host; the order you write '
         'doesn\'t matter. NIC: **first match**, in your order. Inside one rule, conditions in a match are ANDed and several '
         'matches are ORed, all to the same backends.'),
        (2, 'Case', 'NGF Exact header values are **case-sensitive** (a JavaScript string compare). NIC\'s `map` isn\'t. '
         'Want both casings on NGF? Use `RegularExpression` with `(?i)`: tested, njs accepts it. Header names are '
         'case-insensitive on both.'),
        (3, 'What gets generated', 'NGF fills in a fixed njs program: `http.conf` says **where** a request goes, '
         '`matches.json` **which conditions** it needs. Read both. NIC writes everything as `map` blocks in one file. '
         'njs only appears when a path has header, query or method matches.'),
        (4, 'The body wait', 'Fine for HTTP and unary gRPC. A gRPC stream that keeps sending (client or bidirectional '
         'streaming, **including server reflection**) keeps its body open while it waits for answers, so it hangs '
         'behind a header match until the client gives up. NIC decides from headers alone: no hang.'),
    ]
    cw2 = (W - 2 * M - 20) / 2
    for row in range(2):
        hs = []
        for col in range(2):
            n, t, b = cards[row * 2 + col]
            hs.append(40 + s.para_h(b, 14, cw2 - 28) + 12)
        h = max(hs)
        for col in range(2):
            n, t, b = cards[row * 2 + col]
            x = M + col * (cw2 + 20)
            s.rect(x, y, cw2, h, '#FFFFFF', '#111827', 1.5)
            num(s, x + 26, y + 26, n)
            s.text(x + 48, y + 32, t, 17, INK, bold=True)
            s.para(x + 14, y + 60, b, 14, '#1F2937', cw2 - 28)
        y += h + 14
    y += 4
    y = band(s, y, 'MIGRATING', '#B45309',
             'Same YAML intent, different traffic, and no condition or event says so. Before moving a canary from NIC to '
             'NGF, test the header values your clients really send, in every casing, and every streaming gRPC method '
             'behind a header match.',
             '#FFFBEB', '#B45309', '#92400E')
    s.h = int(y + 24)
    s.save(os.path.join(OUT, 'one-request-two-answers.svg'))


image_a()
image_b()
print('ok')
