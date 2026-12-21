# Sprint 9 Recap Notes (working file)
Raw findings and clarifications collected during the sprint, to be shaped into the recaps. Everything here was verified on NGINX Gateway Fabric 2.9.2 (Helm chart 2.9.2, NGINX Agent 3.13.0, nginx 1.31.11), Gateway API v1.7.0 standard channel, F5 NGINX Ingress Controller 5.8.0 (chart 2.9.0, nginx 1.31.9), Kubernetes 1.37.0 on kind 0.33.0 (3 nodes), unless marked otherwise.

---

## Findings From Building the Sprint

### Installing (Day 1)
* Gateway API CRDs: `standard-install.yaml` from the v1.7.0 release = 10 CRDs (ListenerSet, TCPRoute and UDPRoute are standard in 1.7) + a `ValidatingAdmissionPolicy` `safe-upgrades` that blocks downgrades and experimental bundles. Version and channel are **annotations** (`gateway.networking.k8s.io/bundle-version`, `/channel`), not labels. `--server-side` needed (CRDs too big for the last-applied annotation).
* `helm install ngf` ≈ 18–21 s. 14 `gateway.nginx.org` CRDs (NginxProxy and ObservabilityPolicy v1alpha2, the rest v1alpha1, including PayloadProcessor, SnippetsPolicy and WAFPolicy). A `cert-generator` Job creates `server-tls` and `agent-tls`.
* The Helm `nginx:` values become NginxProxy `ngf-proxy-config`, referenced from the GatewayClass `parametersRef`. Service NodePorts per listener port: `nginx.service.nodePorts: [{port, listenerPort}]`.
* GatewayClass `nginx` (NGF) and IngressClass `nginx` (NIC) coexist: different kinds.
* A second kind cluster (Sprint 8's `s8` still running) failed with "too many open files": inotify limits. `fs.inotify.max_user_instances=512`, `max_user_watches=524288` fix it; `lab.sh up` sets them.

### Architecture (Day 1)
* Each Gateway gets a Deployment and Service `<gateway>-nginx` in the Gateway's namespace: image `ghcr.io/nginx/nginx-gateway-fabric/nginx:2.9.2`, NGF's image as init container. The Service has **only the listener ports**.
* **`Programmed=True` at 0 s** while the data plane pod was `Init:0/1`; ready ≈ 25 s later.
* Data plane: `/agent/entrypoint.sh` → nginx master + `nginx-agent` v3.13, gRPC (mutual TLS + service-account token) to `ngf-nginx-gateway-fabric.nginx-gateway.svc:443`. Files: `conf.d/http.conf` (**one file for every route on the Gateway**), `matches.json` (for njs), `stream-conf.d/stream.conf`, `includes/` (policies, snippets), `secrets/` (`ssl_keypair_<ns>_<name>.pem`, 0640).
* RBAC: the data plane's service account `edge:copperline-nginx` can't get or list Secrets. NGF's control plane and NIC's `nic-nginx-ingress` can, cluster-wide.
* **Listener port added → data plane pod replaced** (new container ports). 1 of 40–60 requests failed with 1 replica. Removed → replaced again. A new hostname on an existing port doesn't do this.
* **Control plane down:** existing data plane keeps serving. A data plane pod started meanwhile stays `0/1` with nothing listening (curl 000) and agent gRPC errors. Control plane back → data plane ready 35–50 s later (reconnect back-off).
* No reload metric on NGF. Control plane :9113 has `nginx_gateway_fabric_event_batch_*`; data plane :9113 is the agent's OTel collector (stub_status metrics). Count `Config apply successful` in the data plane log.
* Reloads per endpoint change on open source NGINX, both controllers: scale 3 → 5 → 3 gave NGF +2/+2 applies, NIC `endpoints` +2/+4.

### Translation differences (Day 1)
* `PathPrefix /arrivals` → `location /arrivals/` + `location = /arrivals` on NGF (element-wise: `/arrivalsboard` → web); NIC `location "/arrivals"` (`/arrivalsboard` → arrivals).
* NGF: `server_tokens off`, HTTP/2 on, default server returns 404 on HTTP and `ssl_reject_handshake on` on 443.
* Upstream `Host`: NGF `$http_host` (the client's Host, port included: `transit.copperline.test:8101`); NIC `$host` (no port). NGF also sends `X-Forwarded-Port`.
* Upstreams: pod IPs, `random two least_conn`, `zone 512k`, no `max_fails` written (NGINX defaults 1/10 s). NIC writes `max_fails=1 fail_timeout=10s max_conns=0`.
* Missing backend → `ResolvedRefs=False BackendNotFound`, that rule `500` (an internal server), other rules fine. Cross-namespace backend without ReferenceGrant → `RefNotPermitted`, `500`. **Only one reason shows** when a route has both problems.
* NIC Ingress with a missing Service: only a `Normal AddedOrUpdated` event, `502`.
* A listener whose certificate isn't permitted: listener `Programmed=False`, Gateway `Accepted=True ListenersNotValid`, and a route without `sectionName` shows `Accepted=False InvalidListener` **while still serving over the HTTP listener**.

### Routing (Day 2)
* Header **values** match case-sensitively on NGF (`X-Canary: ALWAYS` → v1); names case-insensitively. NIC's maps are case-insensitive for both header and cookie values.
* No cookie match in Gateway API: a `Cookie` header `RegularExpression` `(^|;\s*)canary=always(;|$)` works.
* Header/query/method matches go through njs (`js_content httpmatches.redirect` + `matches.json` → `/_ngf-internal-ruleN-routeM`). Weights: `split_clients $request_id` (same as NIC `splits`). 200 requests: 187/13 in one run, 91/9 of 100 in another.
* RequestRedirect: no `port` and a changed path → `Location` with an explicit `:80`; `scheme: https` without `port` → no port (`https://transit.copperline.test/...`); `port: 8102` → `:8102`. NIC's `tls.redirect` has `code` and `basedOn` but no port: it sends `https://transit.copperline.test/x?y=1` too, and can't be pointed at 8102.
* URLRewrite ReplacePrefixMatch → `rewrite ... break`. RequestHeaderModifier remove → `proxy_set_header X ""`. ResponseHeaderModifier add → `add_header ... always`.
* **Hijack:** with `allowedRoutes from: All`, a route from `fares` for `transit.copperline.test` took an unclaimed path; for an identical path the older route won silently; both `Accepted=True`, no conflict condition. With a namespace Selector, the third namespace's route got `NotAllowedByListeners`. Even with a Selector, an allowed namespace can take a **more specific** path (`/dispatch/console` beat transit's `/dispatch`) silently.
* NIC, same overreach in a VirtualServerRoute: the VirtualServer goes `Warning` ("spec.subroutes[1].path: must start with '/fares'"), and the **whole VSR is ignored** (its valid `/fares` fell through to web).
* NIC VirtualServer `tls.secret: certs/copperline-tls` → `Invalid` (must be a name in the VS namespace). NGF + ReferenceGrant reads it in place.
* ListenerSet: `NotAllowed` until the Gateway sets `allowedListeners`. Then works on port 443 with its own certificate (same namespace, no ReferenceGrant), no data plane restart, listener condition `OverlappingTLSConfig=True OverlappingHostnames` (the Gateway's `*.copperline.test`). Gateway status `attachedListenerSets: 1`.
* Backend ReferenceGrant (in `fares`, from HTTPRoute in `transit`, to Service `fares`) fixes `RefNotPermitted`.

### gRPC (Day 2)
* Own tracker app (python:3.12-slim + grpcio-tools/health/reflection 1.76.0, installed at start ≈ 10 s; reflection on). The stock kic-test-grpc-server has no reflection and no pod identity.
* NGF: GRPCRoute → `grpc_pass grpc://...`; method match → `location = /svc/Method` (no njs); header or weight rules → njs.
* **A GRPCRoute rule with a header match breaks client-streaming and bidirectional calls**: reflection (`grpcurl list`, or any call without `-proto`) hangs to `DeadlineExceeded`, even for calls without the header. Unary and server-streaming work, with `-proto`. Weights-only and method-match rules: reflection works.
* NIC: `type: grpc` upstreams need HTTP/2 (ConfigMap `http2: "True"`, a string: `helm --set ...=True` fails on the bool; or `spec.http2` per VS). Without it: `Warning` "gRPC requires enabled HTTP/2", TLS "no application protocol". With it, reflection works alongside header matches (maps, not njs), and `ALWAYS` matches.
* The grpcurl container runs as non-root and couldn't read `lab/certs/` (0700): mount only `ca.crt`.

### Policies and gaps (Day 3)
* Body size: neither controller writes `client_max_body_size` by default (NGINX's 1 MB). ClientSettingsPolicy (singular `targetRef`) on the Gateway → include in `server`; on a route → include in each of its locations; route wins (3m Gateway / 8m route: 6 MB to `/` 413, to `/fares` 200). The route gets `ClientSettingsPolicyAffected=True`.
* RateLimitPolicy → `limit_req_zone` include at http level + `limit_req ... burst=10 nodelay` per location + `limit_req_status 429`. 25 parallel: 11 × 200, 14 × 429. Route gets `RateLimitPolicyAffected=True`; policy ancestors are the route.
* AuthenticationFilter Basic: Opaque Secret, key `auth` (htpasswd apr1) → `auth_basic` + `auth_basic_user_file /etc/nginx/secrets/basic_auth_<ns>_<secret>`. Authorization is **forwarded** to the app (as NIC). RequestHeaderModifier `remove: [Authorization]` on the same rule strips it; auth still works. AuthenticationFilter types: Basic, APIKey (OSS), JWT, OIDC (Plus).
* Over HTTP/2, the app sees `authorization` (lower case): the sprint test's first version passed requirement 6 by accident because it looked for `Authorization`.
* HTTPRoute `timeouts` and `retry`: `Accepted=True UnsupportedField` "spec.rules[0].timeouts: Forbidden: Timeouts, spec.rules[0].retry: Forbidden: Retry"; ignored (200 after 9 s).
* ProxySettingsPolicy `timeout.read: 5s` on the arrivals route: `504 after 15.02 s` (3 pods × 5 s). The second request: usually `504 after 15 s` again (user's run 2026-12-21), only sometimes a fast `502`. With `fail_timeout=10s` and tries 5 s apart, pod 1 is back as pod 3 fails; the 502 the build saw was the whole-second clock (`now - checked <= fail_timeout`). Sprint 8's 30 s `fail-timeout` made the 502 reliable. Same as NIC in Sprint 8. No `proxy_next_upstream` field anywhere in NGF.
* SnippetsFilter: needs `nginxGateway.snippets.enable=true` (Helm upgrade ≈ 17 s, control plane only, data plane pod unchanged). **A SnippetsFilter created before snippets were enabled stayed without status after enabling**, until it was changed (an annotation was enough). `http.server.location` snippet with `proxy_read_timeout 5s; proxy_next_upstream error timeout; proxy_next_upstream_timeout 5s;` → `504 after 5.01 s`; a 3 s answer still 200. Included in the rule's internal locations too.
* Half-broken pod with `random two least_conn`: **31 of 60** failed (not a third): the fast-failing pod has no open connections, so it wins comparisons. With `http_500` in the snippet: 60/60 200, the pod tried every 10 s. UpstreamSettingsPolicy (`targetRefs: [{group: core, kind: Service}]`) passive `maxFails 1`, `failTimeout 30s` → `server ... max_fails=1 fail_timeout=30s` for every route using that Service on the Gateway.
* **Rolling restart of the starter arrivals-v1 (no probe, no preStop) with `failTimeout: 30s` in place: 4183 × 502 and 427 × 200 in 30 s** (4 workers). Every new pod was refused once, benched for 30 s, while old pods left: "no live upstreams", answered fast. With the solution's pod spec: no 502s.
* Under heavy HTTP/2 load (4 tight loops, ~100 req/s) during a rolling restart, a handful of `curl` exit 16 (HTTP/2 stream error) on **both** NGF (5 of ~3000) and NIC (15 of ~4300) at reload time; none with `--http1.1`. At the sprint test's lower rate (3 loops of 200 ms POSTs) it still hit 1 run in 5 with the correct pod spec (one `000`), so test 8 now uses `--http1.1`: the requirement is about the pod lifecycle, not HTTP/2 framing during reloads. With HTTP/1.1, the solution passed 3/3 full runs and 5/5 isolated runs, and the starter pod spec still failed (472 × 502 of 582).
* AccessPolicy (Allow 192.0.2.0/24 on a route) → `allow` + `deny all` → 403 from outside.
* All NGF policies report `status.ancestors[]` with `Accepted` and `Programmed`.

### Inference Extension (side quest Part 2)
* CRDs: `kubectl kustomize "https://github.com/nginx/nginx-gateway-fabric/config/crd/inference-extension/?ref=v2.9.2"` → InferencePool (`inference.networking.k8s.io/v1`) + InferencePoolImport, bundle v1.6.2. NGF: `nginxGateway.gwAPIInferenceExtension.enable=true`.
* Model servers: `ghcr.io/llm-d/llm-d-inference-sim:v1.0.0` standalone (no render sidecar: the upstream sample's vLLM CPU render sidecar wants 2 GiB per pod and a model download). The simulator itself sets `X-Inference-Pod` from `POD_NAME`, so the header shows up on the plain Service route too: it identifies the pod, not the EPP's involvement.
* Router: `oci://ghcr.io/llm-d/charts/llm-d-router-gateway`, **version tag `v0.11.0`** (`0.11.0` → "not found"). The EPP asks for 8 CPU / 8 GiB by default and stays Pending; 100m/256Mi requests work (ready in ~5 s). The chart creates InferencePool `assist` (selector, targetPort 8000, `endpointPickerRef` Service `assist-epp:9002`, `FailOpen`).
* Route to the pool: `gateway.nginx.org/EndpointPickerTLSVerificationSkipped=True BackendTLSPolicyNotFound`. Config: native `inference_epp on; inference_epp_endpoint <EPP ClusterIP>:9002; inference_epp_ssl_name ...; inference_failopen <pool upstream>; proxy_pass http://$inference_endpoint;`.
* Prefix affinity: a ~3 KB shared prefix → 8/8 to one pod; a different prefix → 8/8 to another; through the plain Service → 4/2/2.
* Unknown model → 404 from the EPP, never reaches a model server.
* EPP scaled to 0: while its pod was **Terminating** it still answered; once gone, `[warn] inference: EPP ... failed (fail-open to 'assist_assist-pool-svc_8000'): ... Connection refused`, all 200, spread across pods. After the EPP came back, its fresh state picked a different pod for the same prefix.
* NIC 5.8: no Inference Extension support.

### NGINX Plus (side quest Part 1)
* Before the renewal: an expired license made the NGF Plus 2.9.2 data plane CrashLoop with `nginx: [emerg] license expired`; the registry pull still worked with the same JWT.
* NGF copies the license and pull Secrets into every namespace with a Plus Gateway (`<gw>-nginx-plus-nplus-license`, `...-regcred`), mounts the license at `/etc/nginx/license.jwt`, and the agent writes it again to `/etc/nginx/secrets/license.jwt` with a `mgmt` block in `main-includes/mgmt.conf`.
* NGF Plus upstreams: no `server` lines, `state /var/lib/nginx/state/<ns>_<svc>_<port>.conf`; the agent writes them through `api write=on` on a unix socket. Read-only API + dashboard on 8765, `allow 127.0.0.1` (NginxProxy `nginxPlus.allowedAddresses`).
* Reloads: endpoint changes reload neither Plus controller. A weight change reloads NGF Plus (split_clients) but not NIC Plus with `enableWeightChangesDynamicReload: true`.
* Active health checks: NGF USP `healthCheck.active` → `location @hc-<upstream>` with `health_check ... mandatory persistent`; NIC VS upstream `healthCheck`. A pod answering 500: 60/60 `200` on both; the bad pod saw only the checks; Plus API shows `unhealthy` (NGF also a `health_checks` object per peer).
* The same USP read by an open source Gateway: `Accepted=False Invalid: ... active health checks are only supported with NGINX Plus` for that ancestor; the whole policy is ignored there, traffic still works.
* `loadBalancingMethod: "least_time header"` accepted on the Plus Gateway.
* Rolling restart with mandatory health checks and NO readiness probe: hundreds of 502s on both Plus controllers. Kubernetes paces by readiness; the probe + preStop spec gives 0 errors.
* NGF JWT: AuthenticationFilter `type: JWT`, `source: File`, Opaque Secret key `auth` (JWKS). A rule's `require` defaults to `Any` (claims OR'ed within the rule; top-level `require` combines rules), so a rider token passed until `require: All` on the rule. Failed claims → 401 (no error code field); NIC 5.8 `authorization.errorCode: 403`. Both overwrite a client-sent `X-User`.
* NIC only: `sessionCookie` name must match `[_A-Za-z0-9]+` (a dash makes the VS Invalid and drops the host); the split is decided before the cookie, so ~10% still went to v2. `max-conns: 2` + `queue 20/10s`: 15 parallel 2 s requests took 6–7 s vs 2 s on NGF. NGF 2.9: no session persistence (standard channel CRDs), slow start or queue.
* Timing: a fresh NGF Plus pod is Ready before its first config (`000` for a few seconds); NIC Plus's port answered `000` right after `helm --wait`.
* NGF Plus install that got as far as the license check: `nginx.plus=true`, `nginx.image.repository=private-registry.nginx.com/nginx-gateway-fabric/nginx-plus`, `nginx.imagePullSecret`, `nginx.usage.secretName`. A second NGF install next to the OSS one: its own `nginxGateway.gatewayClassName` and `gatewayControllerName` (`gateway.nginx.org/nginx-plus-gateway-controller`), `--skip-crds`. Data plane named `<gateway>-nginx-plus`.

### ingress2gateway (read, not run)
* v1.2.0 (7 Jul 2026), provider `nginx` = F5 NIC: reads Ingress (+ Services) and 14 `nginx.org/*` annotations (ssl/grpc/websocket services, proxy-hide/set headers, listen ports, path-regex, rewrites, redirect-to-https, ssl-redirect, HSTS). Not VirtualServer/VirtualServerRoute/Policy. Read from the project's source and README; downloading and running the binary was not done while building.

### Lab mechanics
* kubeconfig lives in `lab/.kube/config` (shells here have no HOME); `helpers.sh` and `test_sprint09.sh` export it.
* `ask` originally read the response headers before curl had written them (showing the previous call's pod): fixed by capturing first.

---

## Q&A During the Sprint

### Day 1: How did Gateway API come about, and what did it cost?
- **Origin:** SIG Network proposed it as "Ingress v2" at KubeCon 2019 (Bowei Du, Google). It was renamed Services API, then Gateway API. v1.0 GA on 31 Oct 2023 covered Gateway, GatewayClass and HTTPRoute. The GA post's authors came from Kong, Isovalent and Google. Sources: [GA post](https://kubernetes.io/blog/2023/10/31/Gateway-API-GA/), [Google: The story of Gateway API](https://opensource.googleblog.com/2023/11/the-story-of-gateway-api.html), [CNCF/Contour 2021](https://www.cncf.io/blog/2021/04/27/mapping-out-the-future-of-cluster-ingress-with-contour-and-gateway-api/).
- **Industry response:** vendors co-wrote the API instead of each extending Ingress with its own annotations. They also kept their own CRDs for advanced features (Contour's HTTPProxy, NIC's VirtualServer). The [ingress-nginx retirement](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/) (Nov 2025) and [ingress2gateway 1.0](https://kubernetes.io/blog/2026/03/20/ingress2gateway-1-0-release) (Mar 2026) turned "you can move" into "move".
- **Cons the project itself acknowledges:** more objects and roles to learn. The GA post says stable "does not mean complete". The CRDs are cluster-wide and shared, so one version and channel serve every implementation. Policy attachment ([GEP-713](https://gateway-api.sigs.k8s.io/geps/gep-713/)) has a discoverability problem and a status fan-out problem, and is still not a standard object. Features are graded Core, Extended and Implementation-specific, so portability holds only for Core.
- **Gaps seen in this lab:** HTTPRoute timeouts and retries are UnsupportedField on NGF, which needs ProxySettingsPolicy and SnippetsFilter instead. On a shared host, path overreach wins silently, with no path delegation like a VSR. Rate limiting, auth and upstream settings all go through each vendor's policy CRDs. ingress2gateway can't translate snippets or some timeout and size annotations.

### Day 1: Why don't NIC's CRDs and Gateway API's line up? (KEY for the Day 1 recap)
The user flagged this as a key observation for the Day 1 recap:
- **NIC divides by protocol.** One VirtualServer holds everything about an HTTP host in one object: hostname, TLS certificate, routes, upstreams and policy references. TransportServer does the same for TCP/UDP.
- **Gateway API divides by who owns each piece.** The platform team owns the Gateway (listeners, certificates, which namespaces may attach routes). The application teams own the routes. Only then does it divide by protocol (HTTPRoute, GRPCRoute, TLSRoute, TCPRoute, UDPRoute).

So one VirtualServer becomes part of a Gateway plus an HTTPRoute, and maybe a ReferenceGrant. Mapping from NIC outward: VS host/tls → Gateway listener; VS routes/matches/splits/upstreams → HTTPRoute (GRPCRoute for a gRPC upstream); VSR → HTTPRoute, but trust runs the other way (VS delegates a path, whereas the Gateway's allowedRoutes accepts or refuses whole namespaces, not paths); TransportServer → TCPRoute/UDPRoute/TLSRoute; GlobalConfiguration → Gateway listeners or a ListenerSet; Policy → no Gateway API object, NGF's own gateway.nginx.org policy CRDs. The pattern repeats one level down: Ingress + annotations became Gateway API + vendor policy CRDs. The difference is that these are typed objects that report status. NIC's chart installs its 5 CRDs for NIC alone, while the 10 Gateway API CRDs are a separate, shared, cluster-wide install.

### Day 1: CRDs shared cluster-wide vs owned by one controller (KEY for the Day 1 recap)
The user flagged this as a second key point for the Day 1 recap.
- **NIC:** its Helm chart installs its 5 CRDs (`k8s.nginx.org`), and only NIC reads them. Upgrading NIC upgrades its CRDs, so there is one owner and one decision.
- **Gateway API:** 10 CRDs installed separately, once per cluster, and read by every implementation in it (NGF, a mesh, a cloud load balancer controller). The cluster has one version and one channel. Upgrading them is a cluster-wide change that every implementation must support (GatewayClass `SupportedVersion`). The bundle ships the `safe-upgrades` ValidatingAdmissionPolicy to block accidental downgrades or swaps to the experimental channel.
- **Nuance:** every CRD is technically cluster-scoped, NIC's included. "Isolated" means only one product consumes them, not that they're namespaced. Two NIC releases in one cluster (OSS + Plus, Sprint 8) share the same CRDs. A VirtualServer without `ingressClassName` was picked up by both controllers (Sprint 8 finding).
- **Trade:** the shared CRDs are what make routes portable between implementations. The cost is coordinating upgrades with every other implementation in the cluster.

### Day 1: Threat landscape, NIC vs NGF, and how NIC users harden
- **The core difference (3.3):** NIC's internet-facing pod also holds a service-account token that can read every Secret in the cluster. In NGF, the data plane can read no Secrets and the control plane, which handles no traffic, holds that permission. In BIG-IP terms, NIC is like a config daemon running inside TMM with cluster-wide credentials. NGF looks more like F5 CIS: the controller holds the Secrets and pushes config to a separate data plane.
- **Reference incident:** IngressNightmare (CVE-2025-1974, Wiz, March 2025) hit the community **ingress-nginx**, not NIC. Its admission webhook was reachable without authentication from inside the cluster and could be driven to code execution, and the controller's service account could read every Secret in the cluster. Earlier ingress-nginx snippet CVEs (e.g. CVE-2021-25742) used configuration snippets to read Secrets. This is the category of attack that NGF's control plane / data plane split is meant to contain.
- **NGF's new attack surfaces:** the control plane (cluster-wide Secret read; gRPC on :443 reachable cluster-wide unless a NetworkPolicy restricts it); the logic that decides which config reaches which Gateway (2.9.2 fixed a CVE where AuthenticationFilter credentials were sent to every Gateway); multi-tenant route overreach (Day 2); keys are still on disk inside each data plane pod.
- **How NIC users harden** (chart 2.9.0 keys checked with `helm show values`): keep `controller.enableSnippets: false` (the default); `readOnlyRootFilesystem` (default false); seccomp RuntimeDefault is the default, and runAsNonRoot/drop-capabilities need setting in `securityContext`; `watchNamespace`/`watchNamespaceLabel` to scope what a controller serves, or one NIC per tenant; NetworkPolicy on the NIC pods; admission policies (Kyverno/Gatekeeper) on annotations; etcd encryption at rest; patching cadence; App Protect WAF (Plus) for L7 attacks. Caveat from Sprint 8: `watchSecretNamespace` adds a Role but the chart KEEPS the ClusterRole secrets rule, so it does NOT shrink the token's reach by itself.

### Day 1: Same Prefix, different match (KEY for the Day 1 recap)
The user flagged this from Activity 3.4 as a key point for the Day 1 recap:
"Both were given the same Prefix /arrivals. The Kubernetes spec defines a prefix as matching path elements split by /, so /arrivalsboard doesn't start with the element arrivals. NGF follows that. NIC writes location /arrivals, which NGINX matches by characters (Sprint 8 Day 1 found the same thing). Moving from NIC to NGF changes behavior for paths like these, even with identical YAML intent."
- How NGF implements it (3.5): `location /arrivals/` + `location = /arrivals`. So `/arrivals` and `/arrivals/…` go to arrivals, and `/arrivalsboard` falls through to `web`. Under NIC, `/arrivalsboard` goes to arrivals.
- Migration angle: a NIC → NGF cutover with the "same" config can move traffic silently. No condition or event reports it, because both controllers are behaving correctly by their own rules. Test paths that share a prefix as characters but not as path elements before cutting over.

### Day 1: Troubleshooting NIC: a missing Service nobody has requested yet (Activity 3.6)
The user asked to keep this for troubleshooting:
"How would you have found the missing Service on NIC, if no one had sent a request to /ghost? Not from the Ingress: NIC configured it, raised only a Normal event, and filled the upstream with nothing that answers (hence 502). You'd have to look in the generated config (iconf transit-broken.conf) or the controller log. Gateway API's ResolvedRefs condition puts that on the route itself, where the team that wrote it can see it, and NGF answers 500 from an internal server rather than trying a non-existent upstream."

What it looked like in this run (NIC 5.8.0), useful for spotting it elsewhere:
- **Ingress event:** `Normal AddedOrUpdated  Configuration for transit/broken was added or updated`. Nothing says a Service is missing.
- **Generated config:** the upstream gets a placeholder, `server 127.0.0.1:8181 max_fails=1 fail_timeout=10s`. To audit a whole controller: `./lab.sh iconf -T | grep -B3 '127.0.0.1:8181'`, or grep the files in `conf.d/` inside the NIC pod.
- **Controller log, at configure time, before any traffic:** `W… controller.go:… resource_namespace=transit resource_kind=Ingress resource_name=broken Error retrieving endpoints for the service ghost: service transit/ghost doesn't exist`. In production, alert on this log line.
- **On request:** the NGINX error log shows `connect() failed (111: Connection refused) while connecting to upstream … upstream: "http://127.0.0.1:8181/ghost"`, and the access log shows 502.
- **NGF equivalent:** HTTPRoute `ResolvedRefs=False`, visible with `st httproute broken -n transit`. NGF returns 500 without trying any upstream. **Caveat seen in this run:** a route has one ResolvedRefs condition per parent, with one reason and one message. With both mistakes in the route, it reported only `RefNotPermitted` for the `/fares` rule ("Backend ref to Service fares/fares not permitted by any ReferenceGrant"), so the missing `ghost` Service was hidden until that was fixed. Conditions tell you *something* is wrong, not *everything*: NGF is better than NIC's silent Normal event, but it isn't a full audit.

---

### Day 2: AND/OR in HTTPRoute matches (KEY for the Day 2 recap)
The user flagged the AND/OR flexibility. Inside one `match`, path, headers, query parameters and method are ANDed. Several `matches` in one rule are ORed, and every alternative goes to the same `backendRefs`. NIC's VirtualServer ANDs the conditions inside one `matches` entry, but each entry carries its own action, so an OR means repeating the action, and the **first** entry that matches wins. NGF ignores the order routes and matches are written in: the most specific match wins across all routes on the host (oldest route on a tie). That's the same rule behind the cross-namespace overreach in 1.3.
Seen in the user's 3.3 config: NGF gets most-specific-wins by **sorting at config time**. The control plane writes `matches.json` in precedence order (header Exact, cookie regex, then `any: true` for the weighted rule), and `httpmatches.js` walks it **first match wins** at request time, then `internalRedirect`s to `/_ngf-internal-ruleN-routeM`. NIC does the same job with chained `map`s (one per condition, then a map over the concatenated results) and `split_clients`.

### Day 2: Header value case sensitivity (KEY for the Day 2 recap)
The user flagged the change in case sensitivity. Header **names** are case-insensitive on both. Header **values**: an `Exact` match on NGF is case-sensitive (`X-Canary: ALWAYS` doesn't match `always`), while NIC's maps compare case-insensitively (cookie values too). A canary keyed on a header value can stop matching after a NIC → NGF move, with nothing reporting it. Fix it in the route (`RegularExpression` with `(?i)`, or several matches) or make clients consistent.
Where the case sensitivity comes from: `httpmatches.js` checks Exact with `values.includes(value)` (a plain JavaScript string comparison) and RegularExpression with `new RegExp(value)`, so NGF's regex syntax is njs's, not NGINX's `~`. Tested with njs 1.0.2 in the data plane pod: `(?i)(^|;\s*)canary=always(;|$)` matches `canary=Always`, and `(?i:always)` matches `ALWAYS`. Regex flavor is implementation-specific in Gateway API, so recheck on other implementations.
User's run (3.3, 2026-12-18): NGF `always` v2=5, `ALWAYS` v1=5, cookie `canary=always` v2=5, `canary=Always` v1=5; NIC v2=5 for all four. No header, 100 requests: v1=87 v2=13 on both.

### Day 2: What about HTTP/3? (asked at 1.5)
Neither controller offers HTTP/3 in this lab's versions (NIC 5.8.0, NGF 2.9.2), checked on the running cluster:
- **The NGINX binaries could do it:** both data planes are built `--with-http_v3_module`. The gap is in the controllers, not NGINX.
- **Gateway API:** no HTTP/3 in the spec. Listener `protocol` is HTTP, HTTPS, TLS, TCP or UDP (plus implementation-specific `domain/Name` values), and nothing advertises `Alt-Svc`. NGF's `NginxProxy` has `disableHTTP2` but no HTTP/3 or QUIC field, and the Service NGF provisions for a Gateway is TCP only.
- **NIC:** no ConfigMap key, VirtualServer field or Policy for HTTP/3; the `http3`/`quic` strings in the controller binary come from Go's TLS library. It would take a custom template or snippets (`listen 443 quic`, `add_header Alt-Svc`), plus a UDP 443 port on the controller Service: untested here, and snippets are off in this lab.
- **Where HTTP/3 usually ends:** in front of the cluster (a load balancer or CDN tier) or on a standalone NGINX, which is how Sprint 3 did it on the host. Upstream traffic from NGINX is HTTP/1.1 or h2c (gRPC) either way.
- Kind side note: this lab's host-port mappings are TCP, so UDP 443 wouldn't reach the cluster without changing `kind.yaml`.

### Day 2: Cross-team mapping as a choke point (asked at 3.1; KEY for the Day 2 recap, lead with "walking the chain")
The user noticed that teams which don't own everything must share names to wire resources together (Gateway name + `sectionName`, Secret name + namespace, ReferenceGrant `from`/`to`), and that this looks like a choke point for administration and troubleshooting. Seen in 3.1: the symptom shows on the transit team's route (`InvalidListener`), the cause is on the platform team's listener (`RefNotPermitted`), and only the security team can fix it.
Common practices:
- **Remove the hand-off where you can:** cert-manager's Gateway support issues the certificate into the Gateway's own namespace (no ReferenceGrant to `certs`); a ListenerSet per team lets the team own its hostname and certificate.
- **Label-based contracts:** `allowedRoutes` on a team label (e.g. `copperline.test/edge-access: "true"`) instead of namespace names, so onboarding is labelling a namespace, not editing the Gateway.
- **Published contract + GitOps:** the platform team documents Gateway, listener names and hostnames per team; resources live in Git (platform repo, tenant repos, security repo), and a ReferenceGrant is a pull request to its owner. Templates (Helm/Kustomize bases, portal scaffolding) fill in `parentRefs` correctly.
- **Admission policy closes the gaps Gateway API leaves (1.3):** ValidatingAdmissionPolicy (CEL, built in), Kyverno or Gatekeeper for hostname and path ownership per namespace, a required `sectionName`, and limits on who may grant Secrets.
- **Troubleshooting is a graph walk:** route → parentRef → listener → certificateRef/backendRef → ReferenceGrant. Read the route status, then the Gateway's listener status. Alert on conditions (kube-state-metrics custom-resource config exporting `Accepted`/`ResolvedRefs`/`Programmed`). Gateway API's `gwctl` aimed to show this graph and the effective policies; check its maintenance status before relying on it.
- The NIC alternative isn't free either: it avoids the grant by copying the key into each namespace (more copies to rotate and protect) and delegates by path, which also needs coordination.

### Day 2: HTTPRoute vs iRule, LTM policy and Distributed Cloud HTTP LB (BIG-IP aside)
The user compared HTTPRoute to an iRule, a local traffic policy or a Distributed Cloud HTTP load balancer.
- **Closest match: an LTM local traffic policy.** Declarative conditions (host, path, header, method) and actions (forward to pool, redirect, rewrite, header changes). Gateway API's precedence works like a policy using the best-match strategy, not first-match: most specific wins, whatever order the rules are written in.
- **As a routing iRule, yes** (user's clarification: `HTTP::` commands in `HTTP_REQUEST`). An HTTPRoute is that iRule as data: `HTTP::host`/`HTTP::path`/`HTTP::header`/`HTTP::method`/`HTTP::query` tests → `matches`; `pool` → `backendRefs`; `HTTP::redirect` → RequestRedirect; `HTTP::uri` → URLRewrite; `HTTP::header insert/replace/remove` → RequestHeaderModifier; response header edits that needed `HTTP_RESPONSE` → ResponseHeaderModifier in the same rule. Deltas: (1) an `if/elseif` chain is first-match in the author's order, HTTPRoute is most-specific-wins across every team's routes on the host; (2) Tcl `eq` is case-sensitive too, but an iRule writer could `string tolower`, an Exact match can't (use a `(?i)` regex); (3) only the listed request attributes: no client IP, data groups, variables or `HTTP::respond`-style logic. Past that, the escape hatches are SnippetsFilter or njs (NIC: snippets, njs).
- **Distributed Cloud HTTP LB:** similar shape (domains, routes, origin pools with weights), but one object, one owner. Gateway API splits it: listener, port and certificate on the Gateway (platform team), routes in HTTPRoutes (app teams).
- **The real delta is the direction of attachment.** On BIG-IP the virtual server's owner attaches the policy or iRule. In Gateway API the route attaches itself through `parentRefs`, and the listener only decides which namespaces may do that (`allowedRoutes`). Gateway ≈ virtual server + client SSL profile; backendRefs ≈ pools whose members come from the Service's endpoints.
- **Weights:** `backendRefs[].weight` splits across Services (pools); an LTM policy doesn't do a percentage split between pools (that usually took an iRule or member ratios).

### Day 2: NGF fills in a fixed njs program from your YAML (KEY for the Day 2 recap)
The user hadn't known NGF's config includes njs. What they flagged: the **template being populated**, and the **NIC vs NGF** difference.
- NGF doesn't write JavaScript. `httpmatches.js` is fixed code in the data plane image (`/usr/lib/nginx/modules/njs/`, `js_import` in `nginx.conf`). From your Gateway and HTTPRoutes the control plane generates `conf.d/http.conf` (locations, `set $match_key`, `js_content httpmatches.redirect`, `/_ngf-internal-…` locations, `split_clients`, upstreams) and `conf.d/matches.json` (conditions sorted by precedence, loaded once by `js_preload_object matches from …`), pushes both over the agent gRPC connection, and reloads. YAML → data for a fixed program, not code.
- njs only when a path has header, query or method conditions; a path-only rule is a plain `location`.
- Behavior details (case-sensitive Exact, JavaScript regex syntax) live in the script, not the spec: other Gateway API implementations may differ.
- **NIC vs NGF:** NIC does the same matching with no njs: chained `map` blocks + `split_clients`, all in one generated `.conf`. To troubleshoot NGF you read two files (`http.conf` for where a request goes, `matches.json` for which conditions it must meet); for NIC, one. Same Sprint 6 pattern (`js_import`, `js_content`, `r.internalRedirect()`), with the config written for you.

### Day 2: Why reflection hangs behind a GRPCRoute header match (asked at 3.7)
- `grpcurl` without a `.proto` makes a reflection call (`ServerReflectionInfo`) before the real call; `list` is only that call. Reflection is **bidirectional**: the client asks, waits for the answer, asks again, all on one stream, so its request body isn't finished until the conversation is.
- Without matches: `location /` is plain `grpc_pass`, which forwards the body as it arrives, so every call shape works.
- With a header match: `location /` runs `js_content httpmatches.redirect` first. njs's `js_content` waits for the **full request body** before the request is routed. Unary/server-streaming clients send one message and close their side → routed → works. Bidirectional/client-streaming clients wait for a response before sending more → nobody moves → `DeadlineExceeded` after grpcurl's 10 s. The reflection call has no `x-canary` header and still hangs: njs applies to the whole `location /`.
- `grpcp` (`.proto` file) skips reflection → only unary/server-streaming calls → works.
- NIC: `map`s are worked out from the headers alone, before the body is read; `grpc_pass` forwards the body as it arrives → no hang.
- What breaks on NGF 2.9.2: reflection-based tooling (grpcurl, Postman, grpcui) and any client-streaming/bidirectional method on that hostname. Unary, server-streaming and gRPC health checks are fine. Workarounds: method matches (plain `location`, no njs), streaming services on a hostname without header rules, `.proto` files for tooling, weight-based canaries (`split_clients`, no njs).
- Ties to the njs-template KEY point: the njs step decides on the whole request.

## Day 1

### Day 1 run (user's cluster, 2026-12-17)
* **Pre-flight:** cluster `s9` was still in its rehearsal state (CRDs + NGF installed), so it was rebuilt with `./lab.sh down` + `./lab.sh up --no-ngf` (1 m 42 s). My rehearsal files were moved out of `lab/work/`.
* **3.2:** install took about 40 s. The `cert-generator` job runs before the install and is then deleted by Helm, so it never shows in `get`. Its Secrets `server-tls` and `agent-tls` stay. The control plane Service `ngf-nginx-gateway-fabric` listens on 443 (agent gRPC) and 9113 (metrics). The guide text was fixed.
* **3.3:** `PROGRAMMED True` at 0 s while the pod was `Init:0/1`, ready within 22 s. Service `80:30101` only. Gateway `ADDRESS` = the data plane Service's ClusterIP. A repeated `kubectl apply` printed `configured` although `metadata.generation` stayed 1 and `kubectl diff` was empty: nothing actually changed.
* **3.6:** with two bad rules in one route, `ResolvedRefs` reported only `RefNotPermitted` for `/fares`. The missing `ghost` Service wasn't mentioned (details in the Q&A above). `ghttp`/`ihttp` output had `\r` in the status line, which garbled the loop's output; the helpers now strip it.
* **3.7 reloads:** scale 3→5→3 gave NGF +2/+1 and NIC `endpoints` +2/+3 (rehearsal +2/+2 and +2/+4). Counts depend on how endpoint updates are batched; the guide now says so. NIC `other` didn't move.
* **3.7 recovery:** Control plane ready 22:44:04, data plane pod ready 22:45:51: **107 s**, against the rehearsal's 35–50 s. The control plane had been down about 3 minutes, and the agent's reconnection backoff had grown during that time. So recovery time depends on how long the outage lasted, not only on startup speed. The guide now says this, and warns that the `until` loop is silent while it waits.
* **Availability vs security trade-off (3.3 + 3.7):** NGF moved Secret access out of the internet-facing pod. The price is that a data plane pod that **starts** while the control plane is down serves nothing (node failure, scale-out, rollout). So run the control plane with more than one replica as well as the data plane. A restarted NIC pod rebuilds its own config.

### Day 1: For the recap (user's notes)
* Key points the user flagged: (1) NIC divides by protocol, Gateway API divides by owner; (2) shared cluster-wide Gateway API CRDs vs NIC's own; (3) same `Prefix /arrivals`, different match (`/arrivalsboard`).
* Infographic: the NIC vs NGF pros, cons and gaps discussed today → `nic-vs-ngf.svg/.png`.

### Day 1: Quiz
* **6/10 on the first attempt, 9/10 on the retake.** On the first attempt the user misread one question, missed two on Gateway logging and specs, and missed one on routing. Question IDs weren't given.

## Day 2

### Day 2 run (user's cluster, 2026-12-18)
* **Pre-flight, host rebooted:** the runtime inotify limit had gone back to 128, so kube-proxy, NIC and the tracker crash-looped (`fsnotify watcher init: too many open files`). Then CoreDNS was stuck (`Plugins not ready: "kubernetes"`) because it started before kube-proxy. Fixed with `sysctl` + pod restarts, CoreDNS first. The inotify limit is now persistent: `/etc/sysctl.d/90-nginx-journey-inotify.conf`.
* **3.1, second reboot effect:** Docker gave the kind nodes new IPs (control plane .6 → .5, worker2 took .6). kindnet restarted in place and kept the old host IP, so the control-plane node handed out worker2's pod range (10.244.1.x). The new data plane pod there couldn't reach DNS (`lookup ngf-nginx-gateway-fabric… i/o timeout`), never got its config, and `rollout status` waited forever. `./lab.sh check` didn't notice, because older pods were fine. Fix: delete the kindnet pods, then the pods with wrong-range IPs. Planned: `./lab.sh heal` + a kindnet IP check.
* **3.2:** "between `scheme` and `statusCode`" read as a rule; YAML keys have no order. Reworded.
* **3.3:** results in the case-sensitivity Q&A above (87/13 on both controllers).
* **3.7:** the expected-result line (`grpc_pass grpc://…`) was pasted into the shell as a command. All 11 such lines in the Sprint 9 guides now start with **Expected:**. The canary step's fragment ("first entry under rules") led to stray lines under `hostnames`; the guide now gives the whole file.
* **3.7 output notes:** `Locate` and `Follow` landed on different pods; all three `Follow` messages came from one pod (load balancing per call, not per message). `x-forwarded-for: 10.244.0.1` is the node's pod-network address (NodePort), not the client. `grpc-error-pages.conf` maps NGINX errors to `grpc-status` (502/503/504/429 → Unavailable, 404 → Unimplemented, 408 → Deadline exceeded).

### Day 2: For the recap (user's notes)
* Key points the user flagged: (1) AND/OR matching, most specific wins vs NIC's first match; (2) header values case-sensitive on NGF, not on NIC; (3) cross-team name mapping as a choke point → **walking the chain**; (4) NGF fills in a fixed njs program (`httpmatches.js`) from YAML: `http.conf` + `matches.json`, vs NIC's `map`s.
* Infographics (two, shared separately): `one-request-two-answers.svg/.png` (points 1, 2, 4 + gRPC body wait, measured 3.3 results) and `walking-the-chain.svg/.png` (point 3, the 3.1 failure hop by hop, NIC + BIG-IP bands). Recap `day02_recap.md` = two self-contained posts. Generator: `infographics/` (`render.sh` redraws both; fonts and rsvg-convert come from the `s8-svgrender:local` image, built if missing).
* Also available: HTTP/3 (neither controller), BIG-IP mapping (HTTPRoute ≈ a routing iRule as data / LTM policy with best-match), gRPC reflection hang.

### Day 2: Quiz
* **9/10.** The one miss was a RequestRedirect question (ID not given; the bank's two are s9d2q08, `sectionName: http` vs `https`, and s9d2q10, the `Location` for `scheme: https` + `statusCode: 301`).

## Day 3

### Day 3 run (user's cluster, 2026-12-21)
* **3.4:** `504 after 15 s` twice; the guide promised a fast `502` on the second request (see Policies and gaps above). Guide, hidden answer and quiz s9d3q04 corrected. The "remove five lines" step was also unclear (edit + reapply?): 3.4 and 3.5 now give the whole `day3-arrivals.yaml`.
* **3.5:** as expected: `504 after 5.01 s` twice, a 3 s answer `200`.
* **3.6:** as expected: `max_fails=1 fail_timeout=30s` on all three servers, 60/60 `200`, broken pod's `served` 28 → 29.
* **3.7:** as expected: 3446 × `502`, 355 × `200`, 3 × `curl-exit-16`, 3 × `curl-exit-28`. The guide explained 16 but not 28 (POST to a vanished old pod; connect hangs, `proxy_connect_timeout` 60 s untouched by the snippet, curl's `-m 10` gives up first): sentence added.

### Day 3: For the recap (user's notes)
* Key points the user flagged: (1) **attachment direction flips** (from 3.2): RateLimitPolicy is Sprint 5's `limit_req` with the same fields as NIC's `Policy` `rateLimit`; the difference is the reference. NIC's VirtualServer names the Policy (`policies:`), so the route owner opts in and the route's YAML shows it. NGF's policy points at the route (`targetRef`), so the route's YAML doesn't mention it; only the route's status does (`RateLimitPolicyAffected=True`).
* (2) **Basic auth forwards the password** (from 3.3): after `auth_basic` passes, NGINX still sends `Authorization` (Base64, not encryption) to the app, on both controllers. Fix on NGF: a standard RequestHeaderModifier `remove: [Authorization]` on the same rule as the AuthenticationFilter (auth runs in the access phase, so the check happens first; the removal is `proxy_set_header Authorization ""`). NIC (Sprint 8 solution): `basicAuth` Policy + `action.proxy.requestHeaders.set` `{name: Authorization, value: ""}`. Same directive underneath, but NIC can only *set*, so "remove" is spelled "set to empty"; Gateway API has a real `remove`. Side note: over HTTP/2 the app sees `authorization` in lower case, so a check for `Authorization` with a capital A misses it (it fooled the first version of the sprint test).
* (3) **Snippets: the escape hatch has a gate** (from 3.5): a SnippetsFilter is NGINX text NGF copies in without understanding it, so anyone who can create one in their namespace can change NGINX for their routes, and a broken one can stop the whole Gateway's config from loading for every team. Hence off by default, and only the platform team (control plane Helm values) can turn it on. The cost: no validation of the directives (Kubernetes checks only the YAML), no portability, no guarantee against clashing with NGF's own directives. NIC: same switch (`enableSnippets`), same trade-off. The difference on this requirement (5 s total timeout): NIC had **typed fields** (`next-upstream`, `next-upstream-timeout`); NGF needs the snippet.

### Day 3: Quiz and sprint lab
* **Quiz 8/10** (passed; IDs of the misses not given).
* **Sprint lab:** 4/12 on the first run, 12/12 on the second.
* Recap `day03_recap.md` (one post + Sprint 9 wrap) and infographic `who-holds-the-pen.svg/.png` (the ladder: 7 rungs from standard Gateway API to the pod spec, NIC + BIG-IP bands). Generator `infographics/gen_s9d3.py`; `render.sh` draws all three.
