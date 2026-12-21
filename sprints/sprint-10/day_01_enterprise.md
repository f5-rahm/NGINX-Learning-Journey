# Sprint 10 &bull; Day 1 (Optional) Enterprise Extension: NGINX Plus Monitoring and NGINX One Console
**Day:** Optional, after Day 1  
**Estimated Time:** 35 Minutes (10 concepts, 3 setup, 22 hands-on)  
**Theme:** Everything you assembled on Day 1 (a module compiled for one nginx version, a community dashboard, an access log to count status codes) is built into NGINX Plus: per-zone and per-server counters, cache statuses, a response time histogram per upstream server (new in R37), a JSON API and a dashboard. Then, one level up, **NGINX One Console** watches the whole fleet through NGINX Agent: inventory, configuration analysis, CVEs, certificates and central configuration. That's the role BIG-IQ plays for BIG-IP.

> **Needs:** the Day 1 lab up (`./lab.sh up d1`), your NGINX Plus license at `~/plus/license.jwt` ([`docs/nginx-plus-lab.md`](../../docs/nginx-plus-lab.md)). Part B also needs an NGINX One Console tenant (trial or subscription) and a data plane key.

---

## 1. Concepts to Understand (10 Minutes)

### 1.1 What Plus Counts, and Where
| Open source + Day 1's build | NGINX Plus |
| :--- | :--- |
| `stub_status`: seven totals | `/api/10/connections`, `/api/10/http/requests`: the same totals |
| VTS per server name, or the access log | **`status_zone name;`** on a `server` or `location`: requests, responses by class **and by exact code**, bytes, discarded requests, per zone |
| VTS per upstream server | **`zone` in the upstream** → every peer: state (`up`, `down`, `unavail`, `unhealthy`, `draining`), requests, responses by code, fails, downtime, header and response time, health checks |
| (nothing) | **`response_time_hist`** per peer, **new in R37**: a histogram of response times in fixed buckets (5 ms to 10 s, plus `inf`). Percentiles, not just an average. About 1 KB of shared memory per server. |
| VTS cache counters | Every `proxy_cache_path` zone: `hit`, `stale`, `updating`, `revalidated`, `miss`, `expired`, `bypass`, with responses and bytes, size, `cold` |
| (nothing) | Limits (`limit_req`/`limit_conn` zones), SSL handshakes and failures, keyval zones, resolvers, `zone_sync`, the license (`/api/10/license`) |

* The API is **read-only** unless `api write=on;` (then it can change upstreams and keyvals: Sprint 2). The dashboard (`/dashboard.html`) is a static page that reads the same API.
* **No module to build and no version coupling**: the counters ship with the binary, and F5 supports them.
* **Prometheus**: `nginx-prometheus-exporter --nginx.plus` turns the API into `nginxplus_*` metrics (the same exporter as Day 1, in another mode). It doesn't export the R37 histogram yet. For that, read the API directly, or use the njs Prometheus module (`nginx-plus-module-prometheus`).
* **R37 also added** JSON error logs (`error_log file level json;`: one JSON object per line with `level`, `msg`, `client`, `upstream`, `errno`), the `$time_iso8601_ms` variable, and observability for agentic (MCP) traffic through njs and the OTel module.

### 1.2 NGINX One Console: the Fleet View
**NGINX Agent** (v3) runs next to NGINX on each instance and connects **outbound** over gRPC/TLS to `agent.connect.nginx.com:443`. Nothing connects in to the instance. It authenticates with a **data plane key**, created in the console, which identifies your tenant: one key can register many instances, keys expire (one year by default), and revoking a key disconnects every instance that used it.

What the console does with that connection:
* **Inventory:** every instance with its NGINX version, OS, status and metrics (from the Plus API, or `stub_status` + access log for open source).
* **Configuration analysis:** reads each instance's configuration and flags security and best-practice problems.
* **CVEs:** matches each instance's NGINX version against published vulnerabilities, by severity.
* **Certificates:** finds the certificates each configuration uses, with their expiry. "Managed" certificates are stored in the console and deployed to instances.
* **Config Sync Groups:** one configuration for a group of instances. Change it once, and the console pushes it to every member and reports which ones are in sync.
* **Staged configurations** and edits from the console, published to instances through the Agent.

| BIG-IP world | NGINX world |
| :--- | :--- |
| BIG-IQ device inventory and health | NGINX One Console inventory |
| BIG-IQ device templates, config deployment | Config Sync Groups, staged configurations |
| iHealth / security advisories against a version | CVE view per instance |
| Device trust (certificate exchange, device groups) | Data plane key (tenant-wide bearer secret) |

### 1.3 Keys That Must Stay Secret
Three secrets meet today, and each needs its own answer to "who can read it?":
* **The data plane key** is a bearer credential: whoever has it can register instances into your tenant. Keep it in a file (mode 600, outside the repo), mount it read-only, and pass its **path** (`NGINX_AGENT_COMMAND_AUTH_TOKENPATH`), not its value. A value in an environment variable shows up in `docker inspect`, in `/proc/<pid>/environ` and in every crash report that dumps the environment.
* **TLS private keys in a pushed configuration:** if the console manages certificates, the private keys live in the console and travel to every instance in the group. Console access control is then access to those keys. Keep the set of console administrators small and audited. On the instance, the key lands on disk where the NGINX master process reads it: owner-only permissions, not baked into images or backups.
* **The Plus API:** read-only still exposes keyval contents (Sprint 3's certificates in keyvals) and internal addresses. Keep it on loopback (as `one.conf` does for the Agent) or behind authentication, never on the public listener.

---

## 2. Lab Setup (3 Minutes)

```bash
# host, lab/
./lab.sh plus up
```
**Expected:** `[ok] s10-plus running` and `[ok] Plus API http://127.0.0.1:8085/api/`. `plus up` copies `plus/d1.conf` to `work/plus/d1.conf` (the first time only) and starts:

| Container | What |
| :--- | :--- |
| `s10-plus` (10.60.0.60) | NGINX Plus (`$PLUS_IMAGE`): the Kestrel edge on **:8115**, with `status_zone`s, the upstream `zone`, the catalog cache and OTel; the API and dashboard on **127.0.0.1:8085** |
| `s10-plus-exporter` (10.60.0.61) | `nginx-prometheus-exporter --nginx.plus`, already a Prometheus target (job `plus`) |

| | Open source (Day 1) | Plus (today) |
| :--- | :--- | :--- |
| Container | `s10-edge`, `nginx:1.31.11-otel` | `s10-plus`, NGINX Plus R37 |
| Config | `work/d1/nginx.conf` | `work/plus/d1.conf` |
| Edge | http://localhost:8110 | http://localhost:8115 (`pr` helper) |
| Counters | `stub_status` on :8080, VTS | API + dashboard on 127.0.0.1:8085 (`papi` helper) |

Read `work/plus/d1.conf` now: compared with your Day 1 file, it has `status_zone` in the `:8115` server and in each location, a `mgmt { license_token ...; }` block (the lab runs NGINX with the prefix `/lab/`, so the license path is named explicitly), and an `api;` location on :8085.

---

## 3. Hands-on (22 Minutes)

### Part A: NGINX Plus

#### A.1 The Dashboard and the API (6 min)
```bash
# host, lab/
for i in $(seq 30); do pr /browse > /dev/null; done
shop set copy=shop-2 fail=1; for i in $(seq 30); do pr /browse > /dev/null; done; shop set copy=shop-2 fail=0
papi /http/upstreams/shop | python3 -c 'import json, sys
for p in json.load(sys.stdin)["peers"]:
    print(p["server"], p["state"], p["responses"]["codes"])'
papi /http/location_zones/browse
```
**Expected:** one line per shop copy, all `up`. `10.60.0.20:9002` has about 10 `"500"` among its codes, and the others only `"200"`. The `browse` location zone counts the same 60 requests by code. Open the dashboard: **http://127.0.0.1:8085/dashboard.html** → HTTP Upstreams → `shop`.

<details>
<summary>shop-2 answered 500 to every request, yet its state stays "up". Why, and what would change that?</summary>

A 500 is an answer: by default, passive health (`max_fails`) only counts connection errors and timeouts (`proxy_next_upstream error timeout`), and a 500 is neither. The counters show the problem, but nothing stops sending traffic to shop-2. `proxy_next_upstream http_500` would retry and count failures. A Plus **active health check** with a `match` block (Day 2's extension) would mark the server `unhealthy` from its own probes, before customers get the 500s.
</details>

#### A.2 A Latency Histogram, Per Server (5 min)
```bash
# host, lab/
for i in $(seq 30); do pr '/browse?delay=40' > /dev/null; pr '/browse?delay=400' > /dev/null; done
papi /http/upstreams/shop | python3 -c 'import json, sys
for p in json.load(sys.stdin)["peers"]:
    h = p["response_time_hist"]
    print(p["server"], "count", h["count"], "avg", p["response_time"], "ms", {k: v for k, v in h["buckets"].items() if v})'
```
**Expected:** for each server, a `count`, an average `response_time` in ms somewhere in between (100–200), and the requests split between buckets: about 10 in `"50"` (over 25, up to 50 ms), about 10 in `"500"` (over 250, up to 500 ms), and A.1's fast requests in `"5"`.

<details>
<summary>The average is somewhere around 150 ms. How many customers actually waited about 150 ms, and what does the histogram let you say that the average can't?</summary>

None. They waited about 40 ms, about 400 ms, or a few ms (A.1's requests). An average hides a distribution with several humps like this: a slow dependency for some requests, a cold cache, one bad server. With buckets, you can compute "95% of requests finished within 500 ms" (the p95 falls in the 500 bucket) and alert on that. Open source would need every log line, VTS only keeps averages per server, and R36 Plus had averages only.
</details>

#### A.3 Cache Statuses With Nothing to Build (4 min)
```bash
# host, lab/
for i in 1 2 3; do curl -s -o /dev/null -D - 'http://localhost:8115/catalog/tent?delay=1500' | grep X-Cache; done; sleep 6
for i in 1 2; do curl -s -o /dev/null -D - 'http://localhost:8115/catalog/tent?delay=1500' | grep X-Cache; done
papi /http/caches/catalog | python3 -c 'import json, sys
d = json.load(sys.stdin); print({k: v["responses"] for k, v in d.items() if isinstance(v, dict) and "responses" in v})'
```
**Expected:** MISS, HIT, HIT, STALE, UPDATING, and `{'hit': 2, 'stale': 1, 'updating': 1, 'revalidated': 0, 'miss': 1, 'expired': 0, 'bypass': 0}`: the same counts VTS gave on Day 1.

#### A.4 The Same Numbers in Prometheus (3 min)
```bash
# host, lab/
sleep 6
prom 'nginxplus_upstream_server_responses{code="5xx"}'
prom 'nginxplus_license_expiration_timestamp_seconds'
curl -s http://10.60.0.61:9113/metrics | grep -c hist
```
**Expected:** 5xx by server (10 on `:9002`), the license's expiry as a Unix timestamp (an alert waiting to be written), and `0`: the exporter has no histogram.

### Part B: NGINX One Console (optional, needs a tenant)

> These steps follow the NGINX One Console and NGINX Agent v3 documentation. They were **not rehearsed** in this lab's build (no tenant was available), so expect the console's screens to differ in detail.

#### B.1 A Data Plane Key, Stored Properly (2 min)
In the console: **Manage → Data Plane Keys → Add Data Plane Key**, name it `kestrel-lab`, and copy the key. It's shown only once. Save it on the lab host:
```bash
# host, any directory
( umask 077; cat > ~/plus/dataplane.key )   # paste the key, press Enter, then Ctrl-D
ls -l ~/plus/dataplane.key
```
**Expected:** `-rw-------`: owner-only, like the license.

#### B.2 Connect an Instance (2 min)
```bash
# host, lab/
./lab.sh plus one
docker logs s10-one 2>&1 | grep -i -E 'agent|connect|error' | tail -5
```
`plus one` starts `s10-one` from the `nginx-plus/agentv3` image (NGINX Plus R37.3 and NGINX Agent v3 under supervisord), with `work/plus/one.conf` as its `nginx.conf`. The Plus API is on 127.0.0.1:9000 so the Agent can read metrics. It mounts the key read-only at `/run/secrets/dataplane.key` and points `NGINX_AGENT_COMMAND_AUTH_TOKENPATH` at it. Check that the key's value appears nowhere in the container's metadata:
```bash
# host, lab/
docker inspect s10-one | grep -c "$(head -c 12 ~/plus/dataplane.key)"
```
**Expected:** `0`.

#### B.3 Look Around the Console (no fixed time)
In the console, find instance `kestrel-edge-one` under **Instances**, and look at:
* **Details**: NGINX version, OS, the Agent version.
* **Configuration**: the console's copy of `one.conf`, and its recommendations.
* **CVEs**: what applies to this NGINX version.
* **Config Sync Groups**: create one, add the instance (the first instance becomes the group's configuration), change the configuration in the console and publish, then check the container got it: `docker exec s10-one nginx -T | head -20`.

Clean up: remove the instance in the console, `docker rm -f s10-one`, and revoke the `kestrel-lab` key if you won't use it again.

---

## 4. Debrief

### What Plus Changed
* No module to compile, version-match, rebuild or support: per-zone, per-peer, per-code and per-cache-status counters ship with the binary.
* Exact status codes per location and per upstream server, with peer state, in one API and a dashboard.
* R37's per-server response time histogram: percentiles from the edge itself.
* One step up, NGINX One Console: the fleet's versions, CVEs, certificates and configuration in one place, reached by an outbound Agent connection.

### In BIG-IP Terms
* `status_zone` + upstream `zone` ≈ virtual server and pool member statistics, built in.
* `response_time_hist` ≈ what you'd go to AVR for.
* NGINX One Console ≈ BIG-IQ: inventory, central configuration, version and vulnerability view. The trust model differs: BIG-IQ discovers devices with credentials, while NGINX instances call out with a tenant-wide key.

### Quiz
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=10&day=1&pool=enterprise**

Clean up: `./lab.sh plus down`.
