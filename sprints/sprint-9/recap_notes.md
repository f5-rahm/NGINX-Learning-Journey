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
* ProxySettingsPolicy `timeout.read: 5s` on the arrivals route: `504 after 15.02 s`, then `502` in 0.007 s (3 pods × 5 s, all benched). Same as NIC in Sprint 8. No `proxy_next_upstream` field anywhere in NGF.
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
