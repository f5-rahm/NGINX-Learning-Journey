# Sprint 10 Recap Notes (working file)
Raw findings and clarifications collected during the sprint, to be shaped into the recaps. Everything here was verified on nginx 1.31.11 (`nginx:1.31.11-otel`), Jaeger 2.23.0, Prometheus 3.17.0, Grafana 13.3.3-slim, nginx-prometheus-exporter 1.5.5, node_exporter 1.13.1, VTS v0.2.7, keepalived 2.3.3 (Debian trixie), `owasp/modsecurity-crs` 4.31.0 (nginx 1.30.9, libmodsecurity 3.0.18, connector 1.0.5, 859 rules at PL1), NGINX Plus R37.1.1 (nginx 1.31.3), F5 WAF for NGINX 5.16.4 (signatures 2026.11.26) on the NIC 5.8.2 WAF v5 image (Plus R37.3.2, nginx 1.31.8), unless marked otherwise.

---

## Findings From Building the Sprint

### Day 1: Observe
* Upstream keepalive is on by default (1.29.7+): 200 requests = 1 upstream connection; `keepalive 0` = 200 connections. A reused connection logs `upstream_connect_time` 0.000.
* A refused server: `upstream_status "502, 200"`, `upstream_connect_time "-, 0.000"`, two addresses in `upstream_addr`, the client sees 200. One failed attempt per `fail_timeout` window (10 s).
* `upstream_response_time` can exceed `request_time` by 1 ms (timer resolution).
* A slow upload (curl `--limit-rate 100k`, 400 KB): `request_time` ≈ 3.9 s, `upstream_response_time` 0.001.
* OTel: one SERVER span per request, named after the location (`"/"`), `http.*` attributes. No child spans for upstream attempts. `propagate` keeps the incoming trace ID with a new span ID. Export errors (`OTel export failure: failed to connect to all addresses`) until the collector is up; requests unaffected.
* `split_clients` sampling on `$otel_trace_id` overrules an incoming `-01` to `-00`; a `map` on `$otel_parent_id` → `$otel_parent_sampled` respects the parent.
* Jaeger v2 query API is `/api/v3` (`/api/services` → 404).
* VTS build (`--with-compat`, nginx 1.31.11 source) ≈ 33 s, module ≈ 670 KB. Dashboard 14824 uses native `nginx_vts_*`; 2949/24237 expect the old vts exporter's names. Cache counters show `STALE` then `UPDATING` with `proxy_cache_background_update on`.
* node_exporter in its own netns sees nothing of the edge's sockets: `--network container:s10-edge` (TCP_inuse 6 under the lab load).
* Scrapes of `:8080` polluted the JSON log until `access_log off;` on that server.
* The shop's `/download` stream wasn't forwarded live until it wrote 16 KB blocks (small writes were held by `postpone_output` and buffering).
* Plus (Day 1 extension): API versions 1..10; `response_time_hist` per peer; the exporter in `--nginx.plus` mode has `nginxplus_*` but **no** histogram series; `error_log ... json;` works; `-p /lab/` needs `mgmt { license_token /etc/nginx/license.jwt; }`.
* NGINX One (agent v3.13, `nginx-plus/agentv3:nginx-plus-r37.3-debian`): `NGINX_AGENT_COMMAND_AUTH_TOKENPATH` reads the key from a file; host `agent.connect.nginx.com:443`. **Not rehearsed** (no data plane key).

### Day 2: Survive
* VRRP failover gap ≈ 3.2–3.8 s (`advert_int 1`, priority 100); preempt back ≈ 4 s after the node restarts.
* NGINX stopped, keepalived alive → the virtual IP black-holes (curl exit 7) until `track_script` puts the node in FAULT (`exited with status 7`), lb2 takes over in ≈ 3 s.
* Failover cuts a download (curl exit 18, 98161 of 245760 bytes). Preempt back hangs the next one (exit 28). `nopreempt` → download completes, the VIP stays on lb2.
* 1,000 requests: 5–6 upstream connections per copy; `keepalive 0` → 500 each, ≈ 1,045 TIME_WAIT on the edge.
* Idle-close race (shop drops connections idle > 2 s without answering): POST → 502 `upstream prematurely closed connection`; GETs retried, but with 2 servers both get marked failed → 3/6 GETs 502 `no live upstreams` (`upstream_addr` shows the group name). `keepalive_timeout 1s` in the upstream → 12/12 200.
* 192.0.2.1 = connect timeout (black hole): client gives up at 15 s → log 499. `proxy_connect_timeout 2s` → `us "504, 200"`, `urt "2.001, 0.001"`. 10.60.0.99 (same subnet, no host) = `EHOSTUNREACH` after ≈ 3 s.
* `error_page` without `=` keeps the 500. A location's own `add_header` drops the server's `X-Edge`; `add_header_inherit merge;` fixes it (1.31.11).
* **Lab bug found:** both nodes shared `temp/nginx-d2.pid` through the mounted lab directory, so reloads could signal the wrong process. Fixed: `pid /run/nginx-d2.pid` (inside each container).
* Plus (Day 2 extension, R37.1): `health_check ... match=` marks a `DEGRADED`-bodied 200 `unhealthy` in ≈ 4 s; probes aren't counted as requests. Changing a zone's `sync` flag: `nginx -t` passes, reload logs `[emerg] the "sync" flag of shared memory zone "carts" had previously a different state` and the old config keeps running → `lab.sh` now checks the error log after reloads. `sticky learn ... sync` + `zone_sync` keeps the cart's copy across a failover (`records_total 1` on the survivor). API `drain` is per node.

### Day 3: Defend
* `..%2f` traversal → nginx 400 before the WAF (not in the audit log). 2 MB body → nginx 413 (`client_max_body_size 1m`) before the WAF.
* DetectionOnly logs and passes. Blocking → 403. Reload ≈ 8 s (rule set parsed again).
* PL1 false positives: `text/plain` beacon (920420), `C:\Program Files` (930120), `/bin/bash` (932xxx), `<script>` in text (941xxx). Not at PL1: "drop down", "O'Brien --", "select … union", `<b>`.
* PL2 blocks "O'Brien's review … --" (942300/942440/942520/942400), `<b>Five stars</b>` (941320 + 942131), "select the right size from the drop down" (942260).
* 60 KB body still inspected (403). 140 KB (> `SecRequestBodyNoFilesLimit` 128 KB) → 400 via rule 200002 (Reject or ProcessPartial). ProcessPartial + 200002 disabled → injection after 128 KB passes (200).
* Cost (1 worker, 20 concurrent): static file with the WAF ≈ 45 ms avg / 430 rps; without ≈ 0.8 ms / 23,600 rps. Proxied to the Python shop, both WAFs ≈ 410 rps (the shop is the bottleneck).
* F5 WAF v5: the license JWT opens the registry (`nap/*`, `nginx-ic-nap-v5`) but **not** `pkgs.nginx.com` apt (needs `nginx-repo.crt`/`.key`) → the lab borrows NIC's NAP v5 image. Compile ≈ 1–4 s; log profile `max_message_size` must be ≥ 64k for `max_request_size any`. Block page = HTTP 200 + support ID. DataGuard masks `***************1111` / `*******6789`. Transparent → `SECURITY_WAF_VIOLATION_TRANSPARENT`. The **enforcer** writes the security log file (path must be mounted in the enforcer). Enforcer ≈ 256 MB, NGINX ≈ 7 MB. config-mgr logs `config_set.json missing` until NGINX starts.

---

## Day 1 Run

## Day 2 Run

## Day 3 Run
