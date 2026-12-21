# Sprint 10: Run It in Production: Observe, Survive, Defend
**Cadence:** 3 sessions of about 2 hours, any days that week  
**Milestone:** Kestrel Outfitters' edge, seen from the three angles a production team owns: what it's doing (logs, traces, metrics), what happens when a node or a backend fails (a keepalived pair, connection reuse, timeouts and error pages), and what it lets through (ModSecurity with the OWASP Core Rule Set)  
**Shape:** 3 standalone days, each with an optional NGINX Plus extension (about 30–35 minutes). There's no sprint lab and no test script: each day's activities are the lab. **This is the journey's final sprint.**

> **Standalone days.** `./lab.sh up d1|d2|d3` starts one day's containers and removes another day's. Nothing carries over from one day to the next, so the days can be run in any order. Everything runs in Docker containers on the lab host: no kind cluster this time. Each day's concepts end with **How NIC and NGF do this**, linking back to Sprints 8 and 9.

---

## 1. Sprint at a Glance

| Day | Theme | Concepts (~35 min) | Lab (~65 min) | Guide |
| :--- | :--- | :--- | :--- | :--- |
| **1** | Observe | Three signals; what open source counts; the timing variables (body reading, per-attempt lists, `-`, reused connections); JSON logs, buffering, syslog; OpenTelemetry tracing and sampling; exporter vs VTS vs node_exporter; dynamic modules and `--with-compat` | `stub_status` and the exporter; a JSON log that explains a slow upload; a hidden retry in one log line; buffered logs; one trace from edge to app, propagation and parent-based sampling; Grafana and node_exporter; building VTS for per-server and cache counters | [`day_01.md`](day_01.md) |
| **2** | Survive | No device trust, config sync or mirroring; VRRP and keepalived; `track_script`; VRRP in the cloud; what failover cuts; upstream keepalive by default and the idle-close race; connect timeouts; error pages and `add_header` inheritance | A keepalived pair and its 3-second gap; NGINX dying under a live keepalived; preempt vs `nopreempt` on a live download; the upstream pool and TIME_WAIT; 502s from a backend's idle timeout; a black-holed server; an error page with the right status and headers | [`day_02.md`](day_02.md) |
| **3** | Defend | ModSecurity v3, the connector and the CRS; anomaly scoring; DetectionOnly; narrow exclusions and where they go; body limits and the partial-processing bypass; the WAF's cost; OWASP Top 10 coverage | Detection, then blocking with a shared request ID; two real false positives fixed narrowly; paranoia level 2 and detection-only PL2; large bodies, and the bypass; measuring the WAF's cost | [`day_03.md`](day_03.md) |

| Plus extension | Needs | Guide |
| :--- | :--- | :--- |
| **Day 1:** the Plus API and dashboard, `response_time_hist`, cache and zone counters, Prometheus; NGINX One Console (Part B) | `~/plus/license.jwt`; Part B also `~/plus/dataplane.key` and an F5 tenant | [`day_01_enterprise.md`](day_01_enterprise.md) |
| **Day 2:** active health checks with `match`, `sticky learn` shared with `zone_sync`, API drain per node | `~/plus/license.jwt` | [`day_02_enterprise.md`](day_02_enterprise.md) |
| **Day 3:** F5 WAF for NGINX v5: compiled policy, support-ID block page, DataGuard, transparent mode | `~/plus/license.jwt` with F5 WAF for NGINX | [`day_03_enterprise.md`](day_03_enterprise.md) |

---

## 2. Lab Environment

Everything is driven from `/srv/nginx-journey/sprints/sprint-10/lab` by `lab.sh`. All containers share the Docker network `s10-net` (10.60.0.0/16). Your working files go in **`lab/work/dN/`** (copied from `lab/dN/` on the first `up`; git ignores `work/`), and `./lab.sh fresh dN` puts the starting files back.

| Host port | Goes to | Day |
| :--- | :--- | :--- |
| 8081–8109 | Earlier sprints (reserved) | |
| **8110** | The edge: `s10-edge` (Day 1) or `s10-waf` (Day 3) | 1, 3 |
| 127.0.0.1:**8111** | Grafana (anonymous admin) | 1 |
| 127.0.0.1:**8112** | Jaeger UI | 1 |
| 127.0.0.1:**8113** | Prometheus | 1 |
| **8115** | Plus extension edge: `s10-plus` (Day 1) or `s10-pwaf` (Day 3) | 1, 3 |
| 127.0.0.1:8085 | The Plus API and dashboard (Days 1 and 3; on Day 2 the API stays inside each node) | 1, 3 |
| **8116** | NGINX One Part B: `s10-one` | 1 |
| 127.0.0.1:**8119** | The shop's control API (`shop` helper) | all |
| 10.60.0.100 (no host port) | Day 2's virtual IP, reachable from the host over Docker's bridge | 2 |

| Container | Address | What |
| :--- | :--- | :--- |
| `s10-apps` | 10.60.0.20 | Kestrel's shop (`lab/app.py`): shop-1/2/3 on 9001–9003. Each copy can be told to fail, report degraded health, drop idle connections, or log `traceparent`. `/download?s=N` streams for N seconds, `/catalog/NAME` is cacheable for 5 s, `/account` returns a card number and SSN, `/cart` sets a session cookie. |
| `s10-edge`, `s10-exporter`, `s10-node`, `s10-jaeger`, `s10-prom`, `s10-grafana` | 10.60.0.10, .33, (edge's), .30, .31, .32 | Day 1: nginx 1.31.11 with the OTel module, nginx-prometheus-exporter 1.5.5, node_exporter 1.13.1 in the edge's network namespace, Jaeger 2.23, Prometheus 3.17, Grafana 13.3 (dashboards in folder Kestrel) |
| `s10-lb1`, `s10-lb2` | 10.60.0.11, .12 | Day 2: nginx 1.31.11 + keepalived 2.3.3 (image `s10-ha:local`, built on first `up d2`) |
| `s10-waf` | 10.60.0.15 | Day 3: `owasp/modsecurity-crs` 4.31.0 (nginx 1.30.9, libmodsecurity 3.0), with your configuration only |
| `s10-plus`, `s10-plus-exporter`, `s10-one` | 10.60.0.60, .61 | Day 1 extension: NGINX Plus R37.1, the exporter in Plus mode, NGINX Agent v3 for NGINX One |
| `s10-plb1`, `s10-plb2` | 10.60.0.11, .12 | Day 2 extension: NGINX Plus + keepalived, in place of lb1/lb2 |
| `s10-pwaf`, `s10-waf-enforcer`, `s10-waf-cfgmgr` | 10.60.0.60, .65, none | Day 3 extension: F5 WAF for NGINX 5.16.4 |

```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-10/lab
./lab.sh up d1               # or d2, d3: removes another day's containers first
source helpers.sh            # in every new terminal: s10help lists the helpers
./lab.sh check               # "Sprint 10 Day N is ready to go."
./lab.sh reload              # nginx -t + reload (Day 2: both nodes; Day 3: waits ~8 s for the rule set)
./lab.sh plus up             # the day's Plus extension (plus reload | plus down)
./lab.sh down                # removes every Sprint 10 container and the network; work/ stays
```

`lab.sh reload` and `plus reload` read the error log after each reload and say so when the master refused the new configuration (see Day 2's extension): `nginx -t` passing isn't enough.

**`helpers.sh`** (host): `r PATH [curl args]` / `rh` (the day's edge: the virtual IP on Day 2), `pr` (the Plus edge on 8115), `shop stats|reset|set k=v`, `load N PATH CONC` (oha), `alog`/`elog [N]`, `jlog`, `trace ID`, `prom QUERY`, `audit [N]`, `vip`, `vipwatch [SECS]`, `node lb1|lb2 CMD`, `attack sqli|xss|traversal|scanner|rce`, `papi PATH` (`PLUS_NODE=lb2` on Day 2).

**Memory:** Day 1 about 400 MB (Grafana is about 260 MB of it), Day 2 under 100 MB, Day 3 about 100 MB. The Day 3 extension adds about 300 MB (the enforcer is 256 MB). **Images:** about 3 GB for the three days (Grafana is 1.2 GB of it), about 2 GB more for the Plus extensions (1.6 GB of it for Day 3's four WAF images).

> **Version notes (verified with nginx 1.31.11 (OTel image), nginx-prometheus-exporter 1.5.5, VTS v0.2.7, Jaeger 2.23.0, Prometheus 3.17.0, Grafana 13.3.3, node_exporter 1.13.1, keepalived 2.3.3, owasp/modsecurity-crs 4.31.0 (nginx 1.30.9, libmodsecurity 3.0.18), NGINX Plus R37.1 (nginx 1.31.3), F5 WAF for NGINX 5.16.4 with the NIC 5.8.2 WAF v5 image (Plus R37.3, nginx 1.31.8)):**
> * Upstream keepalive is on by default (nginx 1.29.7 and later). `add_header_inherit merge` works in 1.31.11.
> * Jaeger v2's query API is `/api/v3`. The OTel exporter logs connection errors while Jaeger starts: harmless.
> * ModSecurity reload takes about 8 seconds (859 rules at PL1). NGINX refuses `..%2f` traversal (400) and bodies over 1 MB (413) before ModSecurity.
> * F5 WAF's block page is HTTP 200. The enforcer, not NGINX, writes the security log file.
> * Changing a shared memory zone's `sync` flag fails at reload, not at `nginx -t`.
> * NGINX One Console (Day 1 Part B) was **not rehearsed** for this sprint: it needs a data plane key from your F5 tenant.

---

## 3. Daily Detail

### Day 1: Observe
**Concepts:** logs, traces and metrics and the question each answers; `stub_status`; `$request_time` vs `$upstream_*` (body reading, per-attempt lists, `-`, connect time 0 on reused connections); `escape=json`, `buffer`/`flush`, `access_log off`, syslog; `ngx_otel_module`, `otel_trace_context`, sampling with `split_clients` and `$otel_parent_sampled`; the exporter, VTS, node_exporter in the edge's namespace; dynamic module compatibility; BIG-IP lens (AVR, request logging, iRules `HSL`); NIC and NGF metrics and tracing.

**Lab:** seven numbers and a third of requests failing; a JSON log and a slow upload; a retired server's retries; logs that arrive late; a trace across edge and app, a mobile app's trace, sampling that overrules the caller and the fix; Grafana dashboards and kernel TCP counters; building VTS, per-backend 5xx, cache STALE/UPDATING.

### Day 2: Survive
**Concepts:** what a BIG-IP pair does that NGINX doesn't; VRRP, master down interval, preemption, unicast, split brain; `track_script`; VRRP in the cloud; what a failover cuts; upstream keepalive and the idle-close race; `proxy_connect_timeout`; `proxy_intercept_errors`, `error_page =code`, `add_header_inherit`; BIG-IP lens (traffic groups, HA groups, mirroring, OneConnect); NIC/NGF (replicas, keepalive and timeout settings, error pages).

**Lab:** the pair and the virtual IP; losing a node (~3 s); NGINX dying under keepalived, then `track_script`; downloads cut by failover and by preemption, `nopreempt`; 5 vs 500 upstream connections and TIME_WAIT; 502s and `no live upstreams` from a 2-second idle timeout, fixed by `keepalive_timeout 1s`; a black-holed server (499 after 15 s), then 2 s; a friendly 503 that keeps `X-Edge`.

### Day 3: Defend
**Concepts:** ModSecurity v3, the connector, the CRS, F5's module end of life; anomaly scoring and paranoia levels; DetectionOnly and the audit log; exclusions (`ctl:`, before vs after the CRS); body limits and `ProcessPartial`; NGINX's own 400/413 first; the WAF's cost; BIG-IP Advanced WAF lens; OWASP Top 10; NIC's `Policy` waf and NGF's `WAFPolicy`.

**Lab:** five attacks in detection mode (one stopped by NGINX); blocking and a shared request ID; a Windows path in a support question and a text/plain beacon; paranoia 2 on product reviews, then PL2 detection only; 60 KB / 140 KB / 2 MB bodies and the partial-processing bypass; static files with and without the WAF.

---

## 4. Daily Quizzes

All pools live in [`data/quizzes.json`](../../data/quizzes.json). Each day has 20 questions (8 scenario, 6 config, 3 diagnose, 3 recall), and each Plus extension has its own pool of 10. The quiz draws 10, and 8/10 passes.

```bash
# host
cd /srv/nginx-journey && python3 -m http.server 8090
# http://<lab-host>:8090/quiz.html?sprint=10&day=1   (day=2, day=3; add &pool=enterprise for an extension)
```

---

## 5. After the Sprint

The journey ends here. The NGINX Ingress Controller and NGINX Gateway Fabric with BIG-IP integrations (F5 Container Ingress Services, IngressLink, GatewayLink) are planned as a separate write-up and lab, outside this sprint series.
