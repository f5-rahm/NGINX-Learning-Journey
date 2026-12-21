import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from svgkit import SVG, tw, parse_runs

OUT = sys.argv[1] if len(sys.argv) > 1 else '.'
W = 1200
M = 24
INK, MUTED = '#1F1F1F', '#555555'


def header(s, title, sub, y=46):
    s.text(M, y, title, 28, INK, bold=True)
    return s.para(M, y + 32, sub, 15.5, MUTED, W - 2 * M) + 4


def band(s, y, label, label_bg, body, fill, stroke, fg, h_pad=14):
    pw = tw(label, 12, True) + 20
    tx = M + 16 + pw + 14
    bh = s.para_h(body, 14.5, W - M - 16 - tx) + 2 * h_pad - 4
    bh = max(bh, 50)
    s.rect(M, y, W - 2 * M, bh, fill, stroke)
    s.pill(M + 16, y + h_pad - 1, label, label_bg)
    s.para(tx, y + h_pad + 14, body, 14.5, fg, W - M - 16 - tx)
    return y + bh


def num(s, x, y, n, r=14, bg='#111827'):
    s.add(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{r}" fill="{bg}"/>')
    s.text(x, y + 5, str(n), 14, '#FFFFFF', anchor='middle', bold=True)


# (color, fill, dark, rung name, where it lives, NGF / NGINX column, who-decides column, measured)
RUNGS = [
    ('#047857', '#ECFDF5', '#065F46', 'Standard Gateway API', '`gateway.networking.k8s.io`',
     '**HTTPRoute filters.** `RequestHeaderModifier` `remove: [Authorization]` after sign-in: NGF writes '
     '`proxy_set_header Authorization ""`, so the password stops at NGINX. A real **remove**; NIC could only set it to empty.',
     '**The route owner**, in the route\'s own YAML. Any Gateway API implementation reads it the same way.',
     None),
    ('#6B7280', '#F3F4F6', '#374151', 'Standard, but not supported', '`timeouts`, `retry` on HTTPRoute',
     '**Honest status.** NGF 2.9 accepts the route, writes nothing for these fields, and says so: '
     '`Accepted=True` `UnsupportedField: … Forbidden: Timeouts`.',
     '**Nobody.** Read the route\'s conditions, not just whether it applied.',
     'A 9 s request still answered `200`'),
    ('#1D4ED8', '#EFF6FF', '#1E3A8A', 'NGF filter, named by the rule', '`gateway.nginx.org` via `ExtensionRef`',
     '**AuthenticationFilter:** Basic and API key (open source), JWT and OIDC (Plus). Basic becomes `auth_basic` with the '
     'htpasswd Secret written into the data plane. NGINX checks it in the access phase, before anything goes upstream.',
     '**The route owner opts in**, as with NIC\'s `policies:` list. Visible in the route.',
     None),
    ('#7C3AED', '#F5F3FF', '#4C1D95', 'NGF policy, points at the route', '`gateway.nginx.org` via `targetRef`',
     '**ClientSettingsPolicy** (body size, keepalive; inherited: Gateway default, route wins, built on NGINX\'s own '
     '`server`/`location` inheritance), **RateLimitPolicy** (`limit_req_zone`, `burst`, `nodelay`, `429`), '
     '**ProxySettingsPolicy** (`proxy_read_timeout` …), **AccessPolicy** (`allow`/`deny`). Each one a typed, validated '
     'object that becomes an `includes/` file.',
     '**Whoever writes the policy.** The route\'s YAML doesn\'t mention it; its **status** does: '
     '`RateLimitPolicyAffected=True`. The policy reports `Accepted` and `Programmed` per ancestor.',
     '25 at once: 11 × `200`, 14 × `429`'),
    ('#0F766E', '#F0FDFA', '#134E4A', 'NGF policy, points at the Service', 'UpstreamSettingsPolicy',
     '**Upstream settings:** load-balancing method, keepalive to the pods, passive health. '
     '`maxFails: 1`, `failTimeout: 30s` → `server … max_fails=1 fail_timeout=30s` on every pod.',
     '**The Service\'s owner**, for every route on the Gateway that uses that Service: NGF builds one upstream per Service and port.',
     'Broken pod tried once in 60 requests'),
    ('#B45309', '#FFFBEB', '#92400E', 'Snippet', 'SnippetsFilter, SnippetsPolicy',
     '**Raw NGINX where no field exists.** `proxy_next_upstream error timeout http_500;` '
     '`proxy_next_upstream_timeout 5s;` in the rule\'s locations. NGF has no typed field for either.',
     '**The platform team switches snippets on** (Helm, control plane only); then route owners write NGINX text that '
     'nothing validates. One bad snippet stops the config loading for **every** team.',
     '15 s `504` → 5 s `504`'),
    ('#B91C1C', '#FEF2F2', '#991B1B', 'Not in any CRD', 'the Deployment\'s pod spec',
     '**Nothing to configure.** NGF updates the upstream when pods change. Whether a pod gets traffic before it\'s '
     'ready, or loses it before it exits, is decided by Kubernetes.',
     '**The app team:** readiness probe and `preStop` sleep. A long `failTimeout` from rung 5 makes a bad '
     'rollout worse.',
     '3,446 × `502`, 355 × `200` in one rollout'),
]


def image():
    s = SVG(W)
    y = header(s, 'Everything\'s a CRD. So who holds the pen?',
               'Sprint 9 Day 3 on NGINX Gateway Fabric 2.9 (Gateway API 1.7). Gateway API is CRDs too, not built into '
               'Kubernetes. What differs is **who defined the object, and who gets to write it**. Each Day 3 requirement '
               'landed on one rung. Going down: less standard, less checked, and a different owner. Numbers measured in the lab.')
    y += 6
    xl, wl = M + 34, 250             # rung label column
    xm = xl + wl + 14                 # NGF column
    wm = 470
    xr = xm + wm + 14                 # who column
    wr = W - M - xr
    s.text(xm + 2, y + 14, 'WHAT NGF DOES, AND THE NGINX IT WRITES', 12.5, MUTED, bold=True)
    s.text(xr + 2, y + 14, 'WHO HOLDS THE PEN', 12.5, MUTED, bold=True)
    y += 26
    top0 = y
    pad = 14
    for i, (c, fill, dark, name, where, ngf, who, meas) in enumerate(RUNGS):
        hm = s.para_h(ngf, 14, wm - 2 * pad)
        hr = s.para_h(who, 14, wr - 2 * pad) + (34 if meas else 0)
        hl = s.para_h(f'**{name}**', 17, wl - 2 * pad - 30, 21) + s.para_h(where, 13.5, wl - 2 * pad) + 8
        h = max(hm, hr, hl, 56) + 2 * pad
        s.rect(xl, y, W - M - xl, h, fill, c, 1.8)
        s.rect(xl, y, wl, h, c, None, rx=8)
        num(s, xl + pad + 12, y + pad + 12, i + 1, r=13, bg='#FFFFFF')
        s.text(xl + pad + 12, y + pad + 17, str(i + 1), 14, c, anchor='middle', bold=True)
        yy = s.para(xl + pad + 32, y + pad + 18, f'**{name}**', 17, '#FFFFFF', wl - 2 * pad - 32, 21)
        s.para(xl + pad, max(yy + 2, y + pad + 46), where, 13.5, '#FFFFFF', wl - 2 * pad)
        s.para(xm + pad - 6, y + pad + 16, ngf, 14, '#1F2937', wm - 2 * pad)
        s.line(xr - 7, y + 10, xr - 7, y + h - 10, c, 1, dash='3 4')
        yy = s.para(xr + 4, y + pad + 16, who, 14, dark, wr - 2 * pad)
        if meas:
            runs = parse_runs('Measured: ' + meas)
            mw = sum(tw(t, 13 * (0.92 if f == 'mono' else 1), b, f) for t, b, f in runs) + 22
            s.rect(xr + 4, yy - 4, mw, 26, '#FFFFFF', c, 1.2, rx=13)
            s.text_runs(xr + 15, yy + 13, runs, 13, dark)
        y += h + 10
    # the ladder rail on the left
    rail_x = M + 12
    s.line(rail_x, top0 + 4, rail_x, y - 18, '#4B5563', 2.5, arrow=True)
    s.add(f'<text x="{rail_x - 4:.1f}" y="{(top0 + y) / 2:.1f}" fill="#4B5563" font-family="Lato" font-size="13" '
          f'font-weight="bold" text-anchor="middle" transform="rotate(-90 {rail_x - 4:.1f} {(top0 + y) / 2:.1f})">'
          'less standard · less checked · a different owner</text>')
    y += 8
    y = band(s, y, 'READ BOTH', '#1D4ED8',
             'On NGF a route\'s **spec** shows what its owner chose (rungs 1–3). Its **status** shows what others attached '
             '(rungs 4–5: `…PolicyAffected=True`). NGF reports on both sides, so a route owner can find a policy they never wrote.',
             '#EFF6FF', '#1D4ED8', '#1E3A8A')
    y += 12
    y = band(s, y, 'NIC', '#4B5563',
             'Same NGINX underneath, different pen. A VirtualServer **names** its Policies (`policies:`), so the route '
             'owner opts in to rate limits and sign-in. Retries have **typed fields**, `next-upstream` and '
             '`next-upstream-timeout`: no snippet needed for rung 6. Upstream settings live in each VirtualServer, not per Service.',
             '#F3F4F6', '#6B7280', '#1F2937')
    y += 12
    y = band(s, y, 'BIG-IP', '#B91C1C',
             'The virtual server lists everything that applies to it: profiles, policies, iRules, attached by '
             'whoever edits that virtual server. On NGF there is no single list: what applies to a route is its spec plus every policy that targets it.',
             '#FEF2F2', '#B91C1C', '#7F1D1D')
    s.h = int(y + 24)
    s.save(os.path.join(OUT, 'who-holds-the-pen.svg'))


image()
print('ok')
