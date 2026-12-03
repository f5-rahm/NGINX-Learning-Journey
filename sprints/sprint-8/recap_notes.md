# Sprint 8 Recap Notes (working file)
Raw findings and clarifications collected during the sprint, to be shaped into the recap. Everything here was verified on F5 NGINX Ingress Controller 5.8.0 (Helm chart 2.9.0, nginx 1.31.9), the Plus build of 5.8.0 (NGINX Plus R37.3, nginx 1.31.8), Kubernetes 1.37.0 on kind 0.33.0 (3 nodes, kindnet, kube-proxy in iptables mode), unless marked otherwise.

---

## Findings From Building the Sprint

### The two "NGINX ingress" projects
* **Community Ingress-NGINX** (`kubernetes/ingress-nginx`): retirement announced 11 Nov 2025, repository archived 24 Mar 2026, final release v1.15.1 (19 Mar 2026). No fixes after that, security fixes included.
* **F5 NGINX Ingress Controller** (`nginx/kubernetes-ingress`): 5.7.0 (14 Oct 2026), 5.7.1 (5 Nov), **5.8.0 (18 Nov 2026)**; an LTS line since June 2026. 5.8 added the ConnectionLimit Policy, ExternalAuth auth response headers, JWT claim authorization (Plus), variables in `nginx.org/proxy-set-headers`, a 2-second reload batch window (`-batch-reload-window`), and fewer Plus reloads.
* Both default to an IngressClass **named `nginx`**. The difference is `spec.controller`: `nginx.org/ingress-controller` vs `k8s.io/ingress-nginx`.

### The controller's generated configuration (Day 1)
* Ingress → `/etc/nginx/conf.d/<namespace>-<name>.conf`; VirtualServer → `vs_<namespace>_<name>.conf`. The image has no `curl`, `wget` or `ps`.
* **Upstreams are pod IPs** from EndpointSlices (no ClusterIP, no kube-proxy). Defaults: `random two least_conn`, `max_fails=1 fail_timeout=10s max_conns=0`, `zone ... 256k`, `server_tokens on`, `proxy_next_upstream error timeout` with `proxy_next_upstream_tries 0` and `_timeout 0s` (unlimited).
* `Prefix` `/arrivals` → `location "/arrivals"`: **`/arrivalsboard` matches too**, although the Kubernetes spec defines Prefix element-wise.
* **Reloads, measured:** scaling arrivals 3 → 5 = 2 endpoint reloads, 5 → 3 = 4; one rolling restart of 3 pods ≈ 9–13. The metric is `nginx_ingress_controller_nginx_reloads_total{reason="endpoints"|"other"}` on :9113, readable without a port-forward through the API server proxy (`kubectl get --raw /api/v1/namespaces/nginx-ingress/pods/<pod>:9113/proxy/metrics`).
* `externalTrafficPolicy: Cluster` → the app's `X-Real-IP` is `10.244.0.1` (SNAT). `Local` → `172.19.0.1` (the Docker network gateway = the host), but the NodePort on worker nodes (no controller pod) times out.
* kube-proxy's rules for a 3-pod Service: `statistic --mode random --probability 0.33333333349`, then `0.5`, then the rest.
* A pod without a readiness probe is `1/1 Ready` while its app is still sleeping through its start; `pod-unready` on arrivals changed nothing in the EndpointSlice.

### Annotations and the migration (Day 2)
* **The Ingress-NGINX manifest applied cleanly** (`Normal AddedOrUpdated`, no warning). Every `nginx.ingress.kubernetes.io/*` key was ignored: the regex path became a literal prefix location (`/api/next` → 404, only `/api(/|$)(.*)` literally reached the app), no allow-list (200 from outside `192.0.2.0/24`), no rate limit, `proxy_read_timeout 60s`, no snippet.
* Translation that worked: `nginx.org/path-regex: case_sensitive` + `nginx.org/rewrite-target: /$2` (→ `location ~ "^/api(/|$)(.*)"` + `rewrite ... break`), `nginx.org/proxy-read-timeout: 5s`, `nginx.org/limit-req-rate/-key/-burst/-reject-code`, and an `accessControl` Policy via `nginx.org/policies` (403).
* `limit-req-burst: 10` without `nginx.org/limit-req-no-delay: "true"` queued everything: 16 quick requests all `200`. With no-delay: 11 × `200`, then `429`. The annotation names came from the controller binary: `limit-req-rate`, `-key`, `-burst`, `-delay`, `-no-delay`, `-dry-run`, `-log-level`, `-reject-code`, `-scale`, `-zone-size`.
* **A `rateLimit` Policy on an Ingress:** `Warning ... Policy transit/legacy-rate is not supported on Ingress resources`, and `return 500;` at the top of the **server** block: the whole host fails.
* **Snippet annotations with snippets disabled are rejected**, not ignored: `annotations.nginx.org/location-snippets: Forbidden: snippet specified but snippets feature is not enabled` (the Ingress isn't applied; its host 404s).

### VirtualServer, VirtualServerRoute, Policy (Day 2)
* Schema errors are refused by the API server: `spec.upstreams[0].port in body must be of type integer`, `strict decoding error: unknown field "spec.routes[0].colour"`.
* **Invalid** (`spec.routes[2].action.pass: Not found: "dispatcher"`) **removes the host's configuration**: HTTPS fails at the handshake (curl `000`), HTTP gets the default server's 404. It doesn't keep the last good version.
* Missing TLS Secret → `Warning` (`TLS secret transit-tls-2027 is invalid: secret ... doesn't exist`) and `ssl_reject_handshake on` for that host (curl exit 35, `unrecognized name`), while HTTP still 301s to the dead HTTPS.
* Missing Policy → `Warning`, that route `500`, the other routes fine. Policies are copied into every internal split location.
* An Ingress and a VirtualServer for the same host: the newer one is `Rejected`, `Host is taken by another resource`.
* VirtualServerRoute without the VirtualServer's `route:` → `Warning`, `VirtualServer transit/transit ignores VirtualServerRoute`. A subroute outside the delegated path (`/admin` under `/fares`) → `must start with '/fares'` and **the whole VSR is ignored**: `/fares/zones` fell through to the parent's `/` route (web).
* ConnectionLimit (5.8): 5 parallel 1.5 s requests with `connections: 2` → 2 × 200, 3 × 429.
* BasicAuth forwards the `Authorization` header to the app (`Basic ZGlzcGF0Y2hlcjpyYWRpby1jaGVjaw==`); `action.proxy.requestHeaders.set` with `Authorization: ""` removes it.
* `tls.redirect` builds `https://$host$request_uri`: in the lab it drops `:8099`.

### Where the private key goes (Day 2)
* The Secret is base64. **etcd held it in plain text**: `etcdctl get /registry/secrets/transit/transit-tls` showed `BEGIN PRIVATE KEY`, and the API server has no `--encryption-provider-config`.
* The controller's ClusterRole: `configmaps, namespaces, pods, secrets: get, list, watch`. `kubectl auth can-i list secrets --all-namespaces --as=system:serviceaccount:nginx-ingress:nic-nginx-ingress` → yes. `controller.watchSecretNamespace` renders an extra namespaced Role, but the ClusterRole keeps `secrets`.
* `/etc/nginx/secrets/ssl_keypair_transit_transit-tls.pem` (certificate + key, one file) is 0600 `nginx:nginx` (uid 101, the same user as the controller and workers); `basic_auth_transit_dispatch-users` is **0644**. The PEM is on the node's disk under `/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots/<n>/fs/etc/nginx/secrets/`. With `readOnlyRootFilesystem: true` the chart mounts emptyDirs (disk, no `medium: Memory`).
* Production notes are in Day 2 concept 1.5 (KMS encryption at rest, RBAC, issuance without humans, encrypted nodes). They connect to Sprint 3's A.5 findings and come back in Sprints 11 and 14.

### Day 2 run (user's cluster, read-only checks)
* **Keepalive recheck on the VirtualServer path:** `vs_transit_transit.conf` sends `proxy_set_header Connection $vs_connection_header`, and `nginx.conf` maps that to `$default_connection_header`, whose only value is `""`. No upstream has `keepalive`, and no `Connection: close` is written anywhere. So with this lab's default controller settings, **VirtualServers behave like Ingresses**: no `Connection` header is sent, and nginx 1.31's default upstream keepalive is on. The build-time statement that "the controller sets `Connection: close` when an upstream has no `keepalive`" (keepalive-trap finding above) doesn't hold for this install and needs an isolated recheck before it goes into anything public.
* Generated VS upstream names: `vs_<ns>_<vs>_<upstream>`; a delegated VSR's upstream is `vs_transit_transit_vsr_fares_fares_fares`. A ConnectionLimit Policy writes a `limit_conn_zone` named after the policy, the VS and a hash, plus `limit_conn_status 429` in each location.

### The NGINX Ingress Migration Tool (read 2026-12-03, not run)
* Page: <https://kubernetes.nginx.org/ingress-nginx-migration.html>, F5's "NGINX Ingress Migration Tool". A browser analyzer (paste an Ingress-NGINX manifest, get the F5 equivalent) plus a CLI, `nic-migrate` (**Beta**), that runs the same engine over a directory or a live cluster. It's based on Ingress-NGINX v1.15.1 and NGINX Ingress Controller v5.8.0. Source: `github.com/nginx/kubernetes.nginx.org`, `tools/nic-migrate` (checked at commit 75ec436, 25 Nov 2026). Node 18+, no dependencies, run from a checkout.
* Commands: `report -f DIR` (or `--kubectl -n NS`), `convert -f DIR [--target ingress] [-o OUT] [--validate]`, `checklist`. Default `convert` output is one VirtualServer per host plus Policies; `--target ingress` keeps Ingresses with `nginx.org/*` annotations. `--validate` = `kubectl apply --dry-run=server`, which (Activity 3.4) only catches schema errors, not `Invalid`. Also has `--source haproxy` and `--source traefik`.
* Its own rule: "Neither command drops anything silently: where a construct has no equivalent on the target you choose, it is named rather than omitted."
* **What its mapping data says about our Activity 3.1 manifest** (read from `assets/js/migration-ingress-nginx.js`; executing it in a container was blocked in this session):
  * `use-regex` + `rewrite-target` → `nginx.org/rewrite-target` (Ingress) or VirtualServer `rewritePath`.
  * `whitelist-source-range` → an `accessControl` Policy, attached with `nginx.org/policies` on an Ingress.
  * `limit-rps` → a `rateLimit` Policy marked **`onIngress: false`**: with `--target ingress` it writes `nginx.org/limit-req-rate/-burst/-no-delay/-reject-code` instead. That's exactly the trap we hit by hand (rateLimit Policy on an Ingress → 500 for the host).
  * It reproduces the community semantics: burst = rate × `limit-burst-multiplier` (default 5), `no-delay: true` ("the community controller always used nodelay"), reject code **503** (Ingress-NGINX's default; NIC's own default differs, our lab used 429). That connects to our burst-without-no-delay finding: a hand translation without `no-delay` queues instead of rejecting.
  * `proxy-read-timeout: "5"` → `nginx.org/proxy-read-timeout` / VS `read-timeout` with a unit added (`appendTimeUnit`).
  * `configuration-snippet` → `nginx.org/location-snippets`, and it flags `more_set_headers` (and `*_by_lua`, `modsecurity*`): "NGINX Ingress Controller does not build in: the reload fails with \"unknown directive\", for every resource. Rewrite with add_header / proxy_set_header ... (or a VirtualServer requestHeaders / responseHeaders block)."
  * Default load balancing changes to `random two least_conn` (stated on the page).
* Takeaway: the tool is the right first step and knows the traps we found by hand, but it is Beta and its own `--validate` uses the check that misses `Invalid`. Test traffic, not apply results.

### Rollouts and retries (Day 3)
* **Rolling restart of 3 arrivals pods (3 s start, exits on SIGTERM) under 3 loops of 200 ms POSTs:** no probes ≈ 488 × 502 of ~1000; readiness probe only: GETs clean (retried), POSTs 2–5 × 502; readiness + `preStop` sleep 5: **0 errors** (628/628, 321/321 in the test). Each run with readiness only also had one request with no answer within 5 s: in flight when its pod's network disappeared, so no reset, and NGINX waits up to `proxy_read_timeout` (60 s).
* **`read-timeout: 5s` → 504 after 15 s** (three `upstream timed out` lines): unlimited `next-upstream` tries, `timeout` included. `next-upstream-tries: 2` + `next-upstream-timeout: 5s` → 5.0 s.
* Half-broken pod (500 on everything but `/healthz`): 8 × 500 in 30 requests with defaults; with `next-upstream: "error timeout http_500"`, `max-fails: 1`, `fail-timeout: 30s` → 60/60 × 200, the pod received 1 request (the first, retried).
* `max-conns: 2` on open source, 12 parallel 1 s requests over 3 pods → 6 × 200, 6 × 502 at once (`no live upstreams`).

### The keepalive trap (found while building; Extra 8.1)
* The first version of the demo app (Python `http.server`, HTTP/1.1) gave **~35–58% `502`s at steady state**, no deployment involved. Errors: a few `upstream prematurely closed connection while reading response header`, then hundreds of `no live upstreams`.
* Cause: since nginx 1.29.7, `keepalive` is on in upstream blocks by default (Sprint 7 recap). The controller still sets `Connection: close` upstream when an upstream has no `keepalive`. Python closes after a `Connection: close` request **without saying so in its response**, so NGINX treats the connection as reusable and parks it. Under load the next request grabs the socket before the FIN is processed → "prematurely closed" → `max_fails=1` benches the pod for 10 s → soon all pods → "no live upstreams". Evidence: with a silent close, the controller held no sockets afterwards (the app closed first); with the app announcing `Connection: close`, NGINX closed first (6 sockets in TIME_WAIT on the controller side for 6 requests).
* Fixes, each measured clean: the app sends `Connection: close` (the lab app's default, `ANNOUNCE_CLOSE=1`), or `keepalive: 16` on the upstream (the controller then drops the `Connection: close`: 1043/1043).
* RFC 9112 §9.6: a client that sends `close` must not send further requests on that connection. A reverse proxy that both sets `Connection: close` and keeps the connection is arguably wrong; worth raising with the NIC team.
* Also on the way: Python's `ThreadingHTTPServer` listen backlog is 5 by default (raised to 512 in the app).

### NGINX Plus controller (side quest)
* Install: Secrets `nplus-license` (generic, `license.jwt`) and `regcred` (docker-registry, the JWT as username), values `nginxplus: true`, image `private-registry.nginx.com/nginx-ic/nginx-plus-ingress:5.8.0`. Ready in about 9 s. Log: `license accepted from "/etc/nginx/secrets/license.jwt"; expires in 15 days; reporting exempt`.
* **Both controllers configure resources without `ingressClassName`** (a throwaway `noclass` VirtualServer showed up in both `conf.d` directories).
* Scaling 3 → 5 → 3: open source +7 to +8 endpoint reloads, Plus **0**, while its API peer list followed the pods. Changing split weights: open source +1 reload, Plus 0. Plus pre-generates **101** `split_clients` blocks (`..._0_100` to `..._100_0`) and selects one with a keyval (`..._50_50`).
* `slow-start` with the default `random two least_conn` → `Warning: Slow start will be disabled for upstream arrivals-v1 because lb method 'random two least_conn' is incompatible with slow start`.
* Health check on `/arrivals/health` (interval 1 s, fails 1, passes 2, `mandatory`, `persistent`): the half-broken pod was `unhealthy` within 2 s and got **0 user requests** (the API's `requests` counter stayed put) while Kubernetes showed it `1/1 Ready`. After repair: `up` after two passes, then slow start: 2, 4, 7 of each ~36 requests in three windows 6 s apart.
* `max-conns: 2` + `queue {size: 10, timeout: 3s}`: 12 parallel 1 s requests → 12 × 200 (slowest 2 s); 30 parallel 2 s requests → 15 × 200, 15 × 502 (11 `upstream queue is full`, 4 `upstream queue timeout`); the API counts `overflows: 11`.
* JWT tiers: gold (10 r/s, burst 20, no delay) 23/25 × 200; free (1 r/s, burst 2) 3/25. A free token edited to say `gold` → 401 (signature).
* JWT claim authorization (5.8): no token 401, `roles: [rider]` 403, `roles: [dispatcher, staff]` 200 with `X-User: alice` overwriting a spoofed `X-User: mallory`. It compiles to `auth_jwt_claim_set`, chained `map`s, and `auth_jwt_require ... error=403`.

### Lab mechanics
* `kind load docker-image` failed on Docker 29 (`ctr: content digest ... not found`); the nodes pull images from Docker Hub instead.
* With all nodes not yet Ready, the first apply put every pod on one worker; `lab.sh up` now waits for all three.
* After the host restarted, the cluster came back but some pods on one worker were unreachable from the other (routes looked right; restarting kindnet fixed part of it). `lab.sh check` now tests every app pod from the client pod; the fix is `./lab.sh down && ./lab.sh up`.

### Day 1 run (user's cluster, read-only checks)
* **The Ingress config writes no `keepalive` and no `Connection` header**, yet NGINX reuses upstream connections: after 6 requests through `transit.copperline.test/arrivals/x`, the controller pod held **4 ESTABLISHED** sockets to pods on :8080 (`/proc/net/tcp`, state `01`). That's nginx 1.29.7+'s default (keepalive on, HTTP/1.1, no `Connection` sent), not something the controller chose. The main `nginx.conf` has `map $http_upgrade $default_connection_header { default ""; }` and the `$vs_connection_header` map, but the Ingress locations don't use either. So the generated file writes out many defaults (`max_fails=1 fail_timeout=10s max_conns=0`, `server_tokens on`, `proxy_*_timeout 60s`, `client_max_body_size 1m`, `proxy_buffering on`), **but not the one that bit during the build**. Correction to the Day 1 Q&A answer ("NIC's default `keepalive: 0` sends `Connection: close`"): that describes the VirtualServer path in the keepalive-trap finding above, not this Ingress; recheck on a VS on Day 2.
* Generated upstream name: `<namespace>-<ingress>-<host>-<service>-<port>` (`transit-transit-transit.copperline.test-arrivals-80`), with `zone ... 256k`. The server block also sets `$resource_type/_name/_namespace` and `$service` per location (for logging).

---

## Q&A During the Sprint

### Day 1, Setup: where does kind map host 8098/8099?
* **Q:** `nic-values.yaml` says "kind maps host 8098/8099 to these NodePorts". Where is that map?
* **A:** `lab/kind.yaml`, `extraPortMappings` on the control-plane node (30080→8098, 30443→8099, 30086→8086, 30087→8087). It's a Docker port publish of the node container, fixed when the cluster is created. It works only with two settings in `nic-values.yaml`: fixed `nodePort`s (otherwise Kubernetes picks a random port in 30000–32767) and `nodeSelector` + control-plane `tolerations`, so the controller pod runs on the one node that has the mapping. Path: host:8098 → Docker DNAT → `s8-control-plane`:30080 → kube-proxy NodePort rule → NIC pod :80.
* **BIG-IP delta:** the Docker map stands in for the outside VIP that `type: LoadBalancer` would get from a cloud (or from CIS/MetalLB on premises); the NodePort is a listener that exists as a kernel rule on every node.

### Day 1, Concepts 1.5: is the Ingress a config blob the controller applies to the Service?
* **Q:** Controller (Go), the NodePort Service, "both pods", and the Ingress as a config blob the controller applies to the Service?
* **A:** The Ingress is a config blob (a declaration in the API server, inert on its own), but it's **not applied to the Service**. The controller renders it into `nginx.conf` **in its own pod**. That pod has one container with two processes: the Go controller (main process) and the NGINX master it starts, sharing a filesystem. Two different kinds of Service are involved: the **NodePort Service** (`nic-nginx-ingress-controller`) is only the front door to the NIC pod, made once by Helm, never touched by Ingresses; the **backend Service** named in the Ingress (`arrivals`) is only a **lookup key**: the controller follows it to its EndpointSlices and writes the ready pod IPs into an `upstream`. NGINX proxies straight to pod IPs, bypassing the ClusterIP and kube-proxy.
* **BIG-IP delta:** CIS and the data plane in one pod; the app Service + EndpointSlices = a pool fed by service discovery; the controller's real job is keeping that pool (the `upstream` block) current, at the cost of a reload per change on open source.
* This became the Day 1 infographic (`what-an-ingress-is.svg/.png`).

### Day 1, Activity 3.6: the controller writes defaults out
* **Q (observation):** Interesting to see defaults written out in the generated config, since many defaults in a hand-written nginx.conf aren't even addressable.
* **A:** A Go template renders every field of a struct, so every value gets printed: `max_fails=1 fail_timeout=10s`, `proxy_*_timeout 60s`, `client_max_body_size 1m`, `server_tokens on`. They're the **controller's** defaults, mostly equal to NGINX's; where they differ is where surprises live, and you change them only through the NIC ConfigMap or annotations. "Not addressable" is true for absence-type defaults: no `proxy_pass` "none" value, upstream `keepalive` historically refused `0`, the compiled-in `listen`/`error_log`. Value-type defaults (timeouts, sizes, `max_fails`, `server_tokens`) can be written and pass `nginx -t`; NIC just writes them everywhere.
* **The twist (measured afterwards, above):** the one default the Ingress template does *not* write is upstream keepalive, and nginx 1.31 has it on. The file looks exhaustive and still hides the default that mattered most during the build.
* **BIG-IP delta:** the generated file is the `tmsh list ... all-properties` view NGINX never had. Kubernetes does the same to its own objects: the API server fills in defaults (`kubectl get svc arrivals -n transit -o yaml` shows `sessionAffinity: None`, `internalTrafficPolicy: Cluster`). Plain `nginx -T` shows only what's written.

### Day 2, Concepts 1.3: an Invalid resource removes the host's config?
* **Q:** Talk to me about a host config being removed altogether if there's an error.
* **A:** Bare NGINX and BIG-IP fail safe: `nginx -t` fails and the old workers keep serving; tmsh/AS3 refuse or roll back. F5's controller validates *before* rendering, so NGINX never sees the bad config: an `Invalid` VirtualServer is simply left out, `nginx -t` passes, the reload succeeds, and that host is gone (HTTPS: handshake refused; HTTP: default server 404). Other hosts are untouched. Reasons (my reading of the design, not stated by F5): the API server is the source of truth and already holds the bad version; a remembered "last good" would differ across restarts and replicas; one VS = one `server {}` block with a hole it won't guess about.
* Three outcomes: **Refused** (schema; nothing stored), **Warning** (missing referenced object; one route 500 or TLS refused), **Invalid** (broken reference inside the object; whole host gone). Delegation limits blast radius, but a VSR that's ignored lets its paths **fall through to the parent's `/` route**: served by the wrong backend, not failed closed.
* Production: git is the rollback; `--dry-run=server` catches only the schema; apply to staging in CI and require `STATE Valid`; alert on any STATE that isn't Valid.
* **BIG-IP delta:** on BIG-IP a bad change fails safe; here it fails open at `apply` and closed on traffic.

### Day 2, wrap-up: Kubernetes has too many objects describing objects
* **Q (observation):** Kubernetes is overkill in how many objects describe objects describe objects.
* **A:** The delivery chain is the same depth as BIG-IP's: VirtualServer ≈ virtual server, Secret ≈ cert/key behind the client SSL profile, Policy ≈ iRule / LTM policy, Service ≈ pool, EndpointSlice ≈ pool members, Pod ≈ node, readinessProbe ≈ monitor. The extra layers run the app (Deployment → ReplicaSet → Pod), grant permissions (ServiceAccount/Role/RoleBinding), and run the controller itself; BIG-IP never creates your servers. Each object has one owner and one controller keeping it in shape: multi-tenancy assumed from the start, where BIG-IP adds it later with partitions/AS3 tenants. Fair verdict for one team with a few services.
* The genuinely annoying part: objects are linked by **label selectors**, not references. A typo gives a Service with no endpoints and no error: strings nobody checks, the same lesson as today's annotations.

---

## Day 1

### Day 1: For the recap (user's notes)
* **Infographic source: concept 1.5, "What an Ingress Controller Is"** (user, tentative at the time). Focus: what an Ingress actually is, with components (things that run) and declarations (objects that are only data) clearly separated for the reader. Built as `what-an-ingress-is.svg/.png`: three bands, DECLARED (Ingress, IngressClass, Service, EndpointSlice, Deployment), RUNS (NIC pod = controller + NGINX, kubelet, kube-proxy), WRITTEN (the generated `transit-transit.conf`, annotated), plus one request's path.
* **Possible follow-up (on hold):** a short brief on `kubectl` and `helm` for readers who've never used either.

### Day 1: Quiz
* **8/10.** Missed:
  * `s8d1q11` (load-balancing method the controller writes when nothing is set): answered **round robin**, correct is **`random two least_conn`** (C). Round robin is plain NGINX's default (no directive); the controller writes its own choice into every upstream. Same theme as the Day 1 Q&A on defaults: what's in the file is the controller's opinion, not NGINX's.
  * `s8d1q03` (no readiness probe, app needs 3 s to listen: when is the pod ready in the EndpointSlice?): correct is **as soon as its container starts, before the app listens** (C). There's no default readiness delay and nothing checks the port; that's the gap Day 3's rollout under load measures (no probes ≈ half the requests `502`).

## Day 2

### Day 2: Quiz
* **7/10.** Missed:
  * `s8d2q19` (which annotation attaches Policy resources to an Ingress): **`nginx.org/policies`** (C). The F5 names are close to Ingress-NGINX's but not the same (`use-regex` → `path-regex`, `whitelist-source-range` → a Policy attached by `nginx.org/policies`), which is why a search-and-replace on the prefix migrates nothing.
  * `s8d2q07` (a route references a Policy that doesn't exist): **`500` on that route, other routes keep working** (C). It fails closed per route, and the resource is `Warning`, not `Invalid`, so the host stays up.
  * `s8d2q13` (`port: eighty` in a VirtualServer upstream): **the API server refuses it, nothing is stored** (A). That's the schema check from the CRD, before the controller ever sees it; contrast with `pass: dispatcher`, which is stored and then made `Invalid` by the controller, taking the host down.
* The three misses map onto the three outcomes of the day: Refused (q13), Warning with a per-route 500 (q07), and names that only one controller understands (annotations).
