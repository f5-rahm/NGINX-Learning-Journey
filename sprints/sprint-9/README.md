# Sprint 9: Gateway API and NGINX Gateway Fabric
**Cadence:** 3 sessions, any days that week  
**Milestone:** Copperline Transit's edge moved to the Gateway API on F5 NGINX Gateway Fabric: a Gateway owned by the platform team with the security team's certificate read in place, only named team namespaces attaching routes, the fares team running their own path and their own hostname with their own certificate, the arrivals canary, dispatch sign-in, the 5-second limit and half-broken-pod handling ported from Sprint 8, a gRPC vehicle tracker with its own canary, and body limits set per Gateway and per route  
**Shape:** 3 days, then an optional side quest in two parts: NGINX Plus on both controllers, and the Gateway API Inference Extension.

> **Two F5 controllers, compared with each other.** This sprint runs **F5 NGINX Gateway Fabric** 2.9.2 (`github.com/nginx/nginx-gateway-fabric`, Gateway API `gateway.networking.k8s.io` plus `gateway.nginx.org` extensions) next to **F5 NGINX Ingress Controller** 5.8.0 from Sprint 8, in one cluster, on the same apps. Comparisons are NIC vs NGF.

---

## 1. Sprint at a Glance

| Day | Theme | Concepts (~15–20 min) | Lab | Guide |
| :--- | :--- | :--- | :--- | :--- |
| **1** | Gateway API and NGF next to NIC | What Ingress couldn't say, the resources and their owners, CRDs and channels, NGF's control plane / data plane split vs NIC's one pod, status conditions vs STATE, translation differences | Installing the CRDs and NGF, a Gateway and the NGINX it creates, who can read Secrets, the same routes as HTTPRoute and Ingress, the generated configs and headers, broken routes on both, reloads, a new listener port, the control plane going away | [`day_01.md`](day_01.md) |
| **2** | Routes, teams and certificates | Matching and precedence vs VirtualServer, filters vs actions, ownership by namespace (`allowedRoutes`, `allowedListeners`, ReferenceGrant), TLS on the Gateway, gRPC | A Gateway that picks its tenants, a certificate from another namespace, HTTP → HTTPS, the canary both ways, a team that overreaches (and NIC's answer), ListenerSet, a cross-namespace backend, GRPCRoute vs a gRPC VirtualServer | [`day_02.md`](day_02.md) |
| **3** | Policies, gaps and the sprint lab | Policy attachment and inheritance, NGF's policy catalog next to NIC's, unsupported standard fields, the same NGINX traps | Body sizes inherited, a rate limit, Basic sign-in, `timeouts` that NGF ignores, the 15-second timeout again, SnippetsFilter, the half-broken pod, a rollout vs a long `failTimeout`, **build Copperline's edge**, `test_sprint09.sh` | [`day_03.md`](day_03.md) |
| **Side quest** | NGINX Plus on both; the Inference Extension | Part 1: what Plus adds to NIC and to NGF. Part 2: InferencePool, the endpoint picker, fail-open | Part 1: a Plus Gateway and a Plus VirtualServer side by side, endpoint and weight changes without reloads, active health checks (and an open source Gateway rejecting the same policy), a rollout they can't save, JWT claims on both, sticky sessions and a queue on NIC only. Part 2: a model pool behind an endpoint picker, prefix affinity vs a plain Service, an unknown model refused, the picker going away | [`day_03_enterprise.md`](day_03_enterprise.md) |

---

## 2. Lab Environment

The lab is a **kind** cluster named `s9`: one control-plane node and two workers, each a Docker container. Everything is driven from `/srv/nginx-journey/sprints/sprint-9/lab` by `lab.sh`. It needs `kind`, `kubectl`, `helm`, `jq` and Docker (the top README's one-time setup, step 5). The kubeconfig is **`lab/.kube/config`** (git ignores it); `source helpers.sh` points `KUBECONFIG` at it.

| Host port | Goes to |
| :--- | :--- |
| 8081–8099 | Earlier sprints (reserved) |
| **8101** / **8102** | NGINX Gateway Fabric: the `edge/copperline` Gateway's listeners on ports 80 / 443 (NodePorts 30101 / 30102, mapped through the GatewayClass's NginxProxy) |
| **8103** / **8104** | F5 NGINX Ingress Controller (open source), HTTP / HTTPS (NodePorts 30103 / 30104) |
| **8105** / **8106** | Side quest Part 1: NIC with NGINX Plus, HTTP / HTTPS (NodePorts 30105 / 30106) |
| **8107** / **8108** | Side quest Part 1: NGF with NGINX Plus, the `edge/copperline-plus` Gateway's listeners 80 / 443 (NodePorts 30107 / 30108) |
| 127.0.0.1:8085 / 8109 | Side quest Part 1, after `./lab.sh plus api`: the read-only NGINX Plus API and dashboard of NIC Plus / of the `copperline-plus` data plane |
| random 127.0.0.1 port | The Kubernetes API server (kubectl's context `kind-s9`) |

| Namespace | What's in it |
| :--- | :--- |
| `transit` | `web` (2 pods, readiness probe), `arrivals` v1 (3 pods: 3 s to start, no probe) and `arrivals-v2` (1), `dispatch` (1), the gRPC `tracker` v1 (2) and `tracker-v2` (1), a `client` pod with curl |
| `fares` | The fares team's `fares` app (2 pods) |
| `edge` | The platform team's Gateway, and the NGINX Deployment and Service NGF creates for it (`copperline-nginx`) |
| `certs` | The security team's Secret `copperline-tls` |
| `nginx-gateway` | NGF's control plane (Helm release `ngf`, values `lab/ngf-values.yaml`, GatewayClass `nginx`) |
| `nginx-ingress` | NIC 5.8.0 (Helm release `nic`, values `lab/nic-values.yaml`, IngressClass `nginx`, HTTP/2 on) |
| `nginx-plus`, `nginx-gateway-plus` | Side quest Part 1 only: NIC with NGINX Plus (release `nicplus`, IngressClass `nginx-plus`) and NGF with NGINX Plus (release `ngfplus`, GatewayClass `nginx-plus`); values in `lab/plus/`, license and pull Secrets from `~/plus/license.jwt` |
| `assist` | Side quest Part 2 only: three model server simulators, the InferencePool and its endpoint picker |

The web apps are Sprint 8's Python program (`lab/app.py`): JSON naming the app, version, pod and node, and the headers received; switchable to answer 500 or fail readiness. The tracker (`lab/tracker/`) serves `copperline.tracker.v1.Tracker` (`Locate`, and `Follow`, a server stream) with health checks and server reflection.

```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-9/lab
./lab.sh up                  # cluster, certificates, apps, Gateway API CRDs, both controllers (Day 1: ./lab.sh up --no-ngf)
source helpers.sh            # in every new terminal
./lab.sh heal                # after a host or Docker restart, before anything else: keeps your work
./lab.sh reset               # between days: removes Gateway API objects, NGF policies, NIC resources and your Secrets; restores apps and both controllers
./lab.sh down                # deletes the cluster
```

**Memory:** about 2.6 GB for the three nodes with both controllers. Two kind clusters at once need more inotify instances than Ubuntu's default: `./lab.sh up` raises `fs.inotify.max_user_instances` to 512 and `max_user_watches` to 524288 until the next reboot, and says so. To keep them across reboots, put both settings in a file under `/etc/sysctl.d/`.

**After a reboot:** run `./lab.sh heal` before anything else. Docker can give the kind nodes new IP addresses, and kind's network agent (kindnet) can keep the old one. Then new pods on that node get no network, and DNS, kube-proxy, the controllers or the tracker can be left crash-looping. `heal` raises the inotify limits if needed, restarts kindnet, kube-proxy and CoreDNS in that order, recreates pods that got an address from the wrong node's range or aren't Ready (a bare pod such as `client` is saved and created again), and runs `check`. Your Gateways, routes and other resources stay. `check` reports a kindnet pod still using an old node IP.

**Generated on the first `up` (owner-only, not in git):** `lab/certs/` (the Copperline Lab CA, `copperline.crt` for `transit.copperline.test` and `*.copperline.test`, and `fares.crt` for `fares.copperline.test`), `lab/secrets/htpasswd` (`dispatcher` / `radio-check`). Your own files go in **`lab/work/`**, which git ignores.

**`lab.sh`**
* `up [--no-ngf]`, `check`, `crds`, `ngf`, `nic`, `reset`, `down`, `kubeconfig`, `pki`.
* `conf [FILE|DIR/FILE|-T] [NS/GW]`: what NGF's agent wrote into the Gateway's data plane pod. `iconf`: NIC's `conf.d`. `reloads`: NGF config applies (from the data plane log: NGF has no reload metric) and NIC's reload counters. `logs gw|ngf|nic`.
* `plus up|down|api|api-stop|reloads|conf nic|gw [FILE]|logs nic|gw|ngf [N]`: side quest Part 1 (needs `~/plus/license.jwt`, see [docs/nginx-plus-lab.md](../../docs/nginx-plus-lab.md)).
* `assist up|down`: side quest Part 2.

**`helpers.sh`** (all run on the host; `s9help` lists them)
* NGF: `g PATH`, `gh`, `gc` (HTTPS to `transit.copperline.test:8102`), `ghttp HOST PATH` (plain HTTP to 8101), `gs HOST PATH` (HTTPS to any host on 8102).
* NIC: `i`, `ih`, `ic` (8104), `ihttp HOST PATH` (8103).
* Either (`gw` or `nic` first): `who`, `hwho`, `load`, `burst`, `timed`, `grpc` (grpcurl with reflection), `grpcp` (with `lab/tracker/tracker.proto`).
* Cluster and status: `incluster`, `pod-fail` / `pod-unready APP on|off`, `pod-stats`, `st KIND NAME -n NS` (status conditions, one per line), `nconf`, `iconf`, `reloads`, `glogs`, `ngflogs`, `niclogs`.
* Side quest Part 1: `gwplus` and `nicplus` work wherever `gw`/`nic` do; `gp`, `gpc` (8108), `ip`, `ipc` (8106); `token SUB TIER [ROLES]` and `decode TOKEN` (lab JWTs, `lab/tools.py`); `papi gw|nic /PATH` (Plus API); `preloads`.
* Side quest Part 2: `ask MODEL "PROMPT"`.

> **Version notes (verified with NGINX Gateway Fabric 2.9.2, NGINX Agent 3.13, nginx 1.31.11; Gateway API v1.7.0 standard channel; F5 NGINX Ingress Controller 5.8.0 / nginx 1.31.9; Kubernetes 1.37.0 on kind 0.33.0; NGF with NGINX Plus R37.3.2 / nginx 1.31.8 and NIC 5.8.0 with NGINX Plus (side quest Part 1); Inference Extension CRDs v1.6.2, llm-d router chart v0.11.0, llm-d-inference-sim v1.0.0):**
> * A Gateway is `Programmed=True` before its data plane pod is ready (about 25 s on first creation).
> * Adding or removing a listener **port** replaces the data plane pod. A data plane pod started while the control plane is down serves nothing until the control plane is back (plus up to ~50 s of reconnect back-off).
> * `PathPrefix /arrivals` doesn't match `/arrivalsboard` on NGF (it does on NIC). Exact header values are case-sensitive on NGF, case-insensitive on NIC.
> * `server_tokens off` and HTTP/2 are NGF defaults. The upstream `Host` header is the client's original (with its port).
> * HTTPRoute `timeouts` and `retry` are `UnsupportedField`. No NGF policy sets `proxy_next_upstream`; SnippetsFilter needs `nginxGateway.snippets.enable`.
> * A GRPCRoute rule with a header match breaks client-streaming and bidirectional calls (gRPC reflection hangs).

---

## 3. Daily Detail

### Day 1: Gateway API and NGINX Gateway Fabric, Next to the Controller You Know
**Concepts:**
* Ingress + annotations + VirtualServer: what each couldn't do.
* GatewayClass, Gateway, routes, ReferenceGrant, ListenerSet, and who owns each; routes attach, listeners decide.
* CRDs shared by every implementation; standard and experimental channels; Core, Extended, implementation-specific; `UnsupportedField`.
* NGF's control plane, data plane per Gateway, NGINX Agent over gRPC, NginxProxy; Secret access; failure modes.
* Conditions per parent vs STATE and events.

**Lab:**
* Gateway API v1.7.0 CRDs; NGF with Helm; GatewayClass, NginxProxy, `gateway.nginx.org` CRDs.
* A Gateway: the provisioned Deployment and Service, `Programmed` before ready, the agent, RBAC on Secrets.
* An HTTPRoute and an Ingress for the same paths: `NotAllowedByListeners`, `/arrivalsboard`, `Server`, `Host`.
* `http.conf` vs one file per Ingress; broken routes (`RefNotPermitted`, `NoMatchingListenerHostname`, `500` vs `502`).
* Reloads on endpoint changes, a listener port that rolls the pod, the control plane down.

### Day 2: Routes, Teams and Certificates: HTTPRoute vs VirtualServer
**Concepts:**
* Matches, precedence across routes and namespaces, case sensitivity, no cookie match.
* Standard filters vs VirtualServer actions.
* `allowedRoutes`, `allowedListeners`, ReferenceGrant; no per-path delegation.
* TLS on listeners, certificates in another namespace, HTTP → HTTPS by route.
* GRPCRoute vs a gRPC VirtualServer.

**Lab:**
* A Gateway with namespace selectors; a certificate from `certs` (and NIC needing a copy).
* The redirect, with and without the port.
* The canary as HTTPRoute and VirtualServer; `ALWAYS` vs `always`; njs matches vs maps.
* The fares team on a shared host, overreaching: NGF accepts silently, NIC invalidates the VirtualServerRoute.
* A ListenerSet for `fares.copperline.test`; a cross-namespace backend.
* The tracker over gRPC; a header canary that breaks reflection on NGF and not on NIC.

### Day 3: Policies, Gaps and the Sprint Lab
**Concepts:**
* Policy attachment: `targetRef(s)`, filters by `ExtensionRef`, inherited vs direct, status on both sides.
* ClientSettingsPolicy, RateLimitPolicy, AuthenticationFilter, AccessPolicy, ProxySettingsPolicy, UpstreamSettingsPolicy, ObservabilityPolicy, WAFPolicy, snippets, vs NIC's Policy, upstream fields and ConfigMap.
* Unsupported standard fields; per-try timeouts, `http_500`, `fail_timeout`, the pod spec.

**Lab:**
* Body sizes on the Gateway and a route; a rate limit; Basic sign-in and the forwarded header.
* `timeouts`/`retry` ignored; a 5-second read timeout that took 15; SnippetsFilter (Helm first).
* The half-broken pod: `least_conn` attracting traffic, `http_500`, a 30-second bench on the Service.
* A rolling restart without a probe, made worse by a long `failTimeout`.
* Then build Copperline's edge (Section 4) and pass `test_sprint09.sh`.

---

## 4. Lab Specification: Copperline's Edge on Gateway Fabric

Start from a reset lab, copy `lab/starter/` to `lab/work/sprint/`, and apply it (`kubectl apply -f work/sprint/`). The starter is the Gateway `edge/copperline` (class `nginx`) with one HTTP listener for `*.copperline.test` that accepts routes from its own namespace only, and a copy of the arrivals v1 Deployment. Add files and objects as you need them. Secrets, and any NGF control plane setting, are made with commands (`kubectl create secret`, `helm upgrade` with a second values file in `lab/work/`), not files in `work/sprint/`.

**Requirements:**
1. **HTTPS with the security team's certificate.** `transit.copperline.test` is served over HTTPS by the Gateway `edge/copperline` with the Secret `copperline-tls` **from namespace `certs`**, read where it is (not copied). Plain HTTP requests get a `301` to the same URL on HTTPS at the lab's HTTPS port (`https://transit.copperline.test:8102/...`).
2. **Routes.** `/` goes to `web`, `/arrivals` to the arrivals API, and `/dispatch` to `dispatch`. `/arrivalsboard` is web's, not the arrivals API's.
3. **The fares team's path, and nobody else's.** `/fares` on `transit.copperline.test` is an HTTPRoute in namespace `fares`, reaching the `fares` service. Only namespaces `transit` and `fares` may attach routes to the Gateway: a route from any other namespace is not accepted.
4. **Fares rate limit.** Each client may make 5 requests per second to `/fares`, plus a burst of up to 10 served without delay; beyond that, `429`. Other paths aren't limited.
5. **The arrivals canary.** Requests with the header `X-Canary: always`, or the cookie `canary=always`, always go to arrivals v2 (`arrivals-v2`). Other requests to `/arrivals` go to v2 about 10% of the time and to v1 (`arrivals`) otherwise.
6. **Dispatch sign-in.** `/dispatch` requires HTTP Basic sign-in with the users in `lab/secrets/htpasswd` (`dispatcher` / `radio-check`); anything else gets `401`. The dispatch app never receives the credentials.
7. **Five seconds.** NGINX waits at most 5 seconds for either arrivals version, and the client has its `504` within about 5 seconds.
8. **Zero-downtime restarts.** A rolling restart of `arrivals-v1` under steady traffic, including POSTs, doesn't fail a single request.
9. **A half-broken pod.** When one arrivals v1 pod answers `500` to every request (its readiness check still passing), clients' GET requests to `/arrivals` still get `200`, and that pod is left alone for at least 30 seconds.
10. **The vehicle tracker.** `tracker.copperline.test` serves the gRPC service `copperline.tracker.v1.Tracker` over HTTPS on the Gateway, from the `tracker` service (v1), and from `tracker-v2` for calls with the metadata `x-canary: always`.
11. **The fares team's own host.** `fares.copperline.test` is served over HTTPS with `lab/certs/fares.crt` / `fares.key` (Secret `fares-tls` in namespace `fares`), reaching `fares`. Its listener, certificate and route all live in namespace `fares`; the `edge` Gateway's own listeners don't name that host.
12. **Body limits.** Request bodies on `transit.copperline.test` may be at most 1 MB (`413` beyond), except `/fares`, which accepts up to 5 MB.

`lab/solution/` is the reference; `lab/solution/apply.sh` applies it to a reset lab.

---

## 5. Automated Test Suite (`test_sprint09.sh`)

```bash
# host
cd /srv/nginx-journey/sprints/sprint-9 && ./test_sprint09.sh
```
* It runs `lab/lab.sh check` first. If the lab isn't ready (cluster, apps, both controllers), it stops with a setup message and tests nothing.
* It takes about 90 seconds: test 8 restarts `arrivals-v1` under load, test 9 makes one arrivals pod fail for 15+ seconds, and test 10 runs `grpcurl` in a container (`fullstorydev/grpcurl:v1.9.3`, pulled on first use).
* Run against the untouched starter, it reports 0/12 and **`Sprint 9 start is ready to go`**. HTTPS checks show status `000`: the starter has no HTTPS listener.
* Override `HTTP_PORT` / `HTTPS_PORT` to point it elsewhere. It uses `lab/.kube/config` and the context `kind-s9`.

| # | Assertion (gate: 12/12) | Requirement |
| :--- | :--- | :---: |
| 1 | The Gateway's port-443 listener references `certs/copperline-tls`; the certificate served on 8102 is `lab/certs/copperline.crt`; HTTP on 8101 answers `301` to exactly `https://transit.copperline.test:8102/<path>?x=1` | 1 |
| 2 | `/` → web, `/arrivals` → arrivals, `/dispatch` (signed in) → dispatch, `/arrivalsboard` → web | 2 |
| 3 | `/fares` → fares, from an accepted HTTPRoute in `fares`; a route from a temporary namespace `intruder` isn't `Accepted` and its path doesn't work | 3 |
| 4 | 30 quick `/fares` requests: 10–20 × `200`, at least 8 × `429`, nothing else, in under 1.5 s; 30 `/arrivals` requests: no `429`; `/fares` answers `200` again 3 s later | 4 |
| 5 | `X-Canary: always` → v2 10/10; cookie `canary=always` (with another cookie before it) → v2 10/10; 200 plain requests: 6–40 to v2 | 5 |
| 6 | `/dispatch`: `401` without credentials and with a wrong password; `dispatcher` / `radio-check` reaches dispatch, which received no `Authorization` header (any case) | 6 |
| 7 | `/arrivals/slow?ms=9000` answers `504` after 4.5–7.5 s, for v1 and for v2 (`X-Canary: always`) | 7 |
| 8 | Three loops of slow POSTs (HTTP/1.1) to `/arrivals` during `kubectl rollout restart deploy/arrivals-v1`: every response `200` (at least 30), and the pods were replaced | 8 |
| 9 | One ready arrivals v1 pod switched to answer 500: 30 GETs, a 15 s pause, 30 more GETs, all `200`; the failing pod received at most 1 of them | 9 |
| 10 | `Locate` on `tracker.copperline.test:8102` (with `tracker.proto`, no reflection): v1 4/4; with `x-canary: always`: v2 4/4 | 10 |
| 11 | A `Programmed` ListenerSet in `fares` with hostname `fares.copperline.test`; no Gateway listener with that hostname; Secret `fares/fares-tls` is `kubernetes.io/tls`; the certificate served for that name is `lab/certs/fares.crt`; GET → fares | 11 |
| 12 | 2 MB POSTs to `/` and `/arrivals` → `413`; 2 MB to `/fares` → `200`; 6 MB to `/fares` → `413`; a small POST → `200` | 12 |

---

## 6. Daily Quizzes

All pools live in [`data/quizzes.json`](../../data/quizzes.json). Each day has 20 questions (8 scenario, 6 config, 3 diagnose, 3 recall). The quiz draws 10, and 8/10 passes.

* **Day 1:** the resource model and roles, CRDs and channels, NGF's architecture vs NIC's, RBAC on Secrets, conditions, translation differences, reloads, listener ports, control plane outages.
* **Day 2:** matches and precedence, case sensitivity and cookies, filters, redirects, `allowedRoutes`/`allowedListeners`/ReferenceGrant, overreaching routes vs VirtualServerRoute, TLS on listeners, ListenerSet, GRPCRoute.
* **Day 3:** policy attachment and inheritance, NGF's policies vs NIC's, `UnsupportedField`, ProxySettingsPolicy and the per-try timeout, SnippetsFilter, UpstreamSettingsPolicy, the half-broken pod, rollouts.
* **Enterprise:** InferencePool, the endpoint picker, prefix affinity, fail-open/fail-close, NGF's inference directives; Part 1: reloads on each Plus controller, a Plus-only policy on an open source Gateway, health checks vs readiness, JWT claim rules, NIC-only queueing, where the license and API live.

```bash
# host
cd /srv/nginx-journey && python3 -m http.server 8090
# http://<lab-host>:8090/quiz.html?sprint=9&day=1   (day=2, day=3, and day=3&pool=enterprise)
```

---

## 7. Optional Extras

* **9.1 ingress2gateway.** The Kubernetes SIG project `ingress2gateway` (v1.2.0) converts Ingress objects to Gateway API resources, and has an `nginx` provider for F5 NGINX Ingress Controller. Run it against Sprint 8's Day 1 Ingress (download a release from `github.com/kubernetes-sigs/ingress2gateway`, then run its `print` command with the `nginx` provider; the project README lists the current flags). What does it translate, and what can't it?

  <details>
  <summary>Answer</summary>

  It reads **Ingress** objects (and the Services they use) plus a set of `nginx.org/*` annotations (rewrites, redirect to HTTPS, HSTS, header changes, gRPC and WebSocket services, listen ports, regex paths) and prints a Gateway and HTTPRoutes. It doesn't read VirtualServer, VirtualServerRoute or Policy, which is where most of Sprint 8's Copperline edge lived (canary, delegation, rate limit, sign-in, upstream timeouts). Those you translate by hand, as on Days 2 and 3. It's also a translation, not a behavior check: `/arrivalsboard` will route differently after the move, and nothing will tell you.
  </details>

* **9.2 One route, two Gateways.** An HTTPRoute can list two `parentRefs`. When would you attach one route to two Gateways, and what does its status look like if only one accepts it?

  <details>
  <summary>Answer</summary>

  For example, an internal and an external Gateway (different addresses and certificates) serving the same application, or an old and a new Gateway during a migration. Status has one entry per parent: the route can be `Accepted=True` on one and `Accepted=False` (`NotAllowedByListeners`, say) on the other, at the same time. Tools that only look at "the" `Accepted` condition miss that.
  </details>

* **9.3 NGF without NodePorts.** This lab maps listener ports to fixed NodePorts in the NginxProxy. In a cloud cluster, what would you change, and what does the platform team still decide?

  <details>
  <summary>Answer</summary>

  Leave the Service type at its default, `LoadBalancer`: each Gateway's data plane Service gets a cloud load balancer address, reported in the Gateway's `status.addresses`. The platform team still decides the Service type and annotations, replica count, resources and placement (in NginxProxy, globally through the GatewayClass or per Gateway with `infrastructure.parametersRef`), and how many Gateways (and so how many load balancers) exist.
  </details>

---

## 8. Tracker Sync

* **Platform milestone:** Copperline Transit's edge runs on the Gateway API with F5 NGINX Gateway Fabric: a platform-owned Gateway using the security team's certificate in place, team namespaces allowed by name, the fares team's own path, hostname and certificate, the Sprint 8 canary, sign-in, timeout and broken-pod requirements carried over (two of them through snippets), a gRPC tracker with a canary, and body limits by Gateway and route. Differences from NIC are documented in `recap_notes.md`.
* **Graduation:** `test_sprint09.sh` 12/12, and at least 80% on each day's quiz.
