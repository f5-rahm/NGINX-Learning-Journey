# Sprint 9 &bull; Day 3: Policies, Gaps and the Sprint Lab
**Day:** 3 of 3  
**Estimated Time:** 105 Minutes (15 concepts, 5 setup, 45 activities, 30 sprint lab, 10 quiz)  
**Theme:** Routing became standard on Day 2. Everything around it (body sizes, rate limits, sign-in, timeouts, upstream health) is still implementation-specific. NIC put those settings in `Policy` resources, VirtualServer upstream fields and ConfigMap keys. NGF puts them in **policies and filters attached to Gateway API objects**. Today you attach each one, compare it with what NIC offered, and find the places where neither the standard nor NGF has a field: Sprint 8's 5-second timeout and half-broken pod. Then you build Copperline's edge on Gateway Fabric from the starter.

---

## 1. Concepts to Understand (15 Minutes)

### 1.1 Standard or NGF? Read the API Group
Everything you apply today is a CRD. Gateway API isn't built into Kubernetes either: it's a set of CRDs you installed on Day 1. "Native" means **defined by the Gateway API project**, so every implementation reads it the same way. The API group tells you which side an object or field is on:

| | Standard Gateway API (`gateway.networking.k8s.io`, v1.7.0) | NGF extension (`gateway.nginx.org`) |
| :--- | :--- | :--- |
| **Kinds** | GatewayClass, Gateway, HTTPRoute, ListenerSet, ReferenceGrant, and one standard policy, BackendTLSPolicy (not used this sprint) | ClientSettingsPolicy, RateLimitPolicy, ProxySettingsPolicy, UpstreamSettingsPolicy, AccessPolicy, AuthenticationFilter, SnippetsFilter, SnippetsPolicy, ObservabilityPolicy, WAFPolicy, plus NginxProxy and NginxGateway (control- and data-plane settings) |
| **Route filters** | `RequestHeaderModifier`, `ResponseHeaderModifier`, `RequestRedirect`, `URLRewrite`, `RequestMirror`, `CORS`, and the `ExtensionRef` filter type itself | What an `ExtensionRef` points at: AuthenticationFilter, SnippetsFilter |
| **Route fields** | `timeouts`, `retry` (standard, but NGF 2.9 ignores them: 1.4) | |
| **Attachment mechanics** | The policy-attachment pattern: `targetRef`/`targetRefs`, inherited vs direct, per-ancestor status | Each policy's `spec` (what `rate`, `body.maxSize` or `timeout.read` mean, and which kinds it may target) |

Two places mix the two sides:
* **A filter on a rule.** `type: ExtensionRef` is standard, so any implementation parses the rule. The object it names is NGF's, so only NGF knows what to do with it. Another implementation must refuse the rule (with an error response for its requests), not skip the filter.
* **A policy.** The way it attaches and reports status follows the Gateway API pattern, so `targetRef` and `ancestors` look familiar on every implementation. The policy kind and every field in its `spec` belong to NGF.

The test of portability: delete every `gateway.nginx.org` policy and the routes still route, with NGINX defaults for everything those objects set. Move the routes to another implementation and they still route, with that implementation's defaults.

<details>
<summary>A teammate copies Copperline's HTTPRoutes and one RateLimitPolicy to a cluster running a different Gateway API implementation. What happens to each?</summary>

The HTTPRoutes are standard, so they're accepted and route the same way (as long as the other implementation supports the filters and fields they use). The RateLimitPolicy doesn't even apply: its CRD (`ratelimitpolicies.gateway.nginx.org`) isn't installed there, so the API server rejects it with "no matches for kind". The rate limit has to be rewritten in that implementation's own extension. Any rule with an `ExtensionRef` to an NGF filter would be accepted but fail its requests, because the filter it names can't be resolved.
</details>

### 1.2 Policy Attachment
Gateway API defines **how** an implementation attaches extra behavior, without defining the behavior itself:
* A **policy** is its own object with a `targetRef` (one target) or `targetRefs` (several): a Gateway, an HTTPRoute, or a Service. The route doesn't mention the policy. The policy points at the route.
* A **filter** is referenced **from** a route rule (`type: ExtensionRef`), the same way as the standard filters. It applies to that rule only.
* **Inherited** policies (for example ClientSettingsPolicy) apply to everything under their target, and a policy on a more specific object wins: a route's policy overrides the Gateway's. **Direct** policies (RateLimitPolicy, ProxySettingsPolicy, UpstreamSettingsPolicy) apply to exactly what they target.
* Status goes both ways: the policy reports `Accepted`/`Programmed` per **ancestor**, and NGF adds a condition to the target (`RateLimitPolicyAffected=True`), so the route's owner can see a policy has changed their route.

### 1.3 NGF's Catalog Next to NIC's

| Need | NGF 2.9 (`gateway.nginx.org`) | Attaches to | NIC 5.8 |
| :--- | :--- | :--- | :--- |
| Body size, client keepalive | **ClientSettingsPolicy** | Gateway or route (inherited; route wins) | ConfigMap `client-max-body-size`; VS upstream `client-max-body-size` |
| Rate limit | **RateLimitPolicy** | Gateway or route | `Policy` `rateLimit` |
| Basic, API key (OSS); JWT, OIDC (Plus) | **AuthenticationFilter** | A route rule (filter) | `Policy` `basicAuth`, `apiKey`, `jwt`, `oidc` |
| Allow/deny by IP | **AccessPolicy** | Gateway or route | `Policy` `accessControl` |
| Proxy timeouts, buffering | **ProxySettingsPolicy** (`connect`, `read`, `send`) | Gateway or route | VS upstream `connect-timeout`, `read-timeout`, `send-timeout`, `buffering` |
| Load-balancing method, keepalive to upstreams, passive health | **UpstreamSettingsPolicy** | **Service** | VS upstream `lb-method`, `keepalive`, `max-fails`, `fail-timeout` |
| Retries to another pod (which failures, how long) | **None** | | VS upstream `next-upstream`, `next-upstream-timeout`, `next-upstream-tries` |
| Tracing | ObservabilityPolicy | Route | ConfigMap OpenTelemetry keys |
| WAF | WAFPolicy (F5 WAF for NGINX, Plus) | Gateway or route | `Policy` `waf` |
| Raw NGINX | **SnippetsFilter** (a rule), **SnippetsPolicy** (a Gateway): **off** until the control plane enables snippets | | Snippet annotations and fields: off until `enableSnippets` |

### 1.4 The Standard Fields NGF Doesn't Support
HTTPRoute has standard `timeouts` (`request`, `backendRequest`) and `retry` (`attempts`, `codes`, `backoff`) fields. NGF 2.9 **accepts** a route that uses them, **ignores** those fields, and says so: `Accepted=True`, reason `UnsupportedField`. It's the most honest kind of gap: status tells you. But it's still a gap: the route is accepted and the timeout isn't applied.

### 1.5 Same NGINX, Same Traps
Sprint 8's lessons are about NGINX, so they apply to NGF unchanged:
* `proxy_read_timeout` is **per try**, and NGINX retries timeouts on another pod by default (`proxy_next_upstream error timeout`): with three slow pods, a 5-second read timeout takes 15 seconds.
* A pod that answers `500` isn't a failure unless `proxy_next_upstream` says `http_500`. With the default `max_fails=1 fail_timeout=10s`, a failed pod is benched for only 10 seconds.
* Zero-downtime restarts depend on the **pod spec** (readiness probe, `preStop` sleep), not on the controller.

NGF has fields for the read timeout (ProxySettingsPolicy) and for `max_fails`/`fail_timeout` (UpstreamSettingsPolicy), but **none for `proxy_next_upstream`**. Today you'll see what that leaves.

<details>
<summary>An UpstreamSettingsPolicy targets a <em>Service</em>, not a route. What does that mean when two teams' routes use the same Service?</summary>

The setting goes into the NGINX upstream for that Service, and NGF builds one upstream per Service and port **per Gateway**, shared by every route on that Gateway that uses it. Both teams get the same load-balancing method, keepalive and passive-health settings, whoever wrote the policy. The policy lives in the Service's namespace, so the Service's owner decides. In NIC every VirtualServer has its own upstreams, so two VirtualServers using one Service could have different settings.
</details>

---

## 2. Lab Setup (5 Minutes)
```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-9/lab
./lab.sh reset
source helpers.sh
```
Today starts from a small base: the Gateway with only an HTTPS listener (Day 2's ReferenceGrant included), the transit routes for `/` and `/dispatch`, a separate route for `/arrivals`, and the fares team's `/fares`.
```yaml
# file: lab/work/day3-base.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: copperline
  namespace: edge
spec:
  gatewayClassName: nginx
  listeners:
  - name: https
    protocol: HTTPS
    port: 443
    hostname: "*.copperline.test"
    tls:
      certificateRefs:
      - {kind: Secret, name: copperline-tls, namespace: certs}
    allowedRoutes:
      namespaces:
        from: Selector
        selector:
          matchExpressions:
          - {key: kubernetes.io/metadata.name, operator: In, values: [transit, fares]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: edge-gateway-reads-copperline-tls
  namespace: certs
spec:
  from:
  - {group: gateway.networking.k8s.io, kind: Gateway, namespace: edge}
  to:
  - {group: "", kind: Secret, name: copperline-tls}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: transit
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - backendRefs:
    - {name: web, port: 80}
  - matches:
    - path: {type: PathPrefix, value: /dispatch}
    backendRefs:
    - {name: dispatch, port: 80}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: arrivals
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /arrivals}
    backendRefs:
    - {name: arrivals, port: 80}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: fares
  namespace: fares
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /fares}
    backendRefs:
    - {name: fares, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/day3-base.yaml
kubectl -n edge rollout status deploy/copperline-nginx
for p in / /arrivals /dispatch /fares; do echo "$p → $(who gw 1 $p | awk '{print $2}')"; done
```
If a path prints nothing, the data plane was still loading: run the loop again.

---

## 3. Hands-on Guided Discovery Activities (45 Minutes)

### Activity 3.1: Body Sizes, Inherited (6 min)
Two test files, and NGINX's default first:
```bash
# host, lab/
head -c 2000000 /dev/zero > work/2mb.bin; head -c 6000000 /dev/zero > work/6mb.bin
for p in / /fares; do echo "$p  2 MB: $(gc $p --data-binary @work/2mb.bin)"; done
```
**Expected:** `413` everywhere: neither NGF nor NIC sets `client_max_body_size`, so NGINX's default of 1 MB applies. The platform team allows 3 MB on the whole Gateway, and the fares team 8 MB on their route:
```yaml
# file: lab/work/day3-body.yaml
apiVersion: gateway.nginx.org/v1alpha1
kind: ClientSettingsPolicy
metadata:
  name: body-limit
  namespace: edge                    # the platform team's, next to the Gateway
spec:
  targetRef: {group: gateway.networking.k8s.io, kind: Gateway, name: copperline}
  body:
    maxSize: 3m
---
apiVersion: gateway.nginx.org/v1alpha1
kind: ClientSettingsPolicy
metadata:
  name: fares-uploads
  namespace: fares                   # the fares team's, next to their route
spec:
  targetRef: {group: gateway.networking.k8s.io, kind: HTTPRoute, name: fares}
  body:
    maxSize: 8m
```
```bash
# host, lab/
kubectl apply -f work/day3-body.yaml
st clientsettingspolicy body-limit -n edge; st httproute fares -n fares
for p in / /arrivals /fares; do echo "$p  2 MB: $(gc $p --data-binary @work/2mb.bin)  6 MB: $(gc $p --data-binary @work/6mb.bin)"; done
nconf | sed -n '/includes/,/secrets/p'
nconf http.conf | grep -n ClientSettingsPolicy
```
<details>
<summary>Where does each policy land in <code>http.conf</code>, and why does <code>/fares</code> accept 6 MB when the Gateway says 3 MB?</summary>

Each policy becomes a file in `includes/`. The Gateway's is included once, in the `server` block, and the route's is included in each `location` generated for the fares route. NGINX's `client_max_body_size` in a `location` overrides the one in its `server`, so the more specific policy wins. That's the "inherited policy" rule from 1.2, implemented with NGINX's own inheritance. NIC set the same directive from a ConfigMap key (globally) or per VirtualServer upstream.
</details>

### Activity 3.2: The Fares Rate Limit (5 min)
```yaml
# file: lab/work/day3-ratelimit.yaml
apiVersion: gateway.nginx.org/v1alpha1
kind: RateLimitPolicy
metadata:
  name: fares-limit
  namespace: fares
spec:
  targetRefs:
  - {group: gateway.networking.k8s.io, kind: HTTPRoute, name: fares}
  rateLimit:
    rejectCode: 429
    local:
      rules:
      - {key: "$binary_remote_addr", rate: "5r/s", burst: 10, noDelay: true}
```
```bash
# host, lab/
burst gw 25 /fares
kubectl apply -f work/day3-ratelimit.yaml
st ratelimitpolicy fares-limit -n fares; st httproute fares -n fares | grep Affected
sleep 3; burst gw 25 /fares
nconf http.conf | grep -n RateLimitPolicy
```
Before: 25 × `200`. After: 11 × `200` (the burst of 10, plus one at the rate) and 14 × `429`. The route now carries `RateLimitPolicyAffected=True`. The policy becomes two includes: a `limit_req_zone` at `http` level and a `limit_req` in each of the route's locations. This is Sprint 5's `limit_req`, and the same fields as NIC's `Policy` `rateLimit`. The difference is the attachment: NIC's Policy was named **from** the VirtualServer (`policies:`), and NGF's points **at** the route.

### Activity 3.3: Dispatchers Sign In (6 min)
The dispatch app needs sign-in. NGF's AuthenticationFilter reads an htpasswd file from an Opaque Secret, under the key `auth` (`lab/secrets/htpasswd` holds `dispatcher` / `radio-check`):
```bash
# host, lab/
kubectl -n transit create secret generic dispatch-users --from-file=auth=secrets/htpasswd
```
The filter, and the transit route with the filter on its `/dispatch` rule (this replaces the base `transit` route):
```yaml
# file: lab/work/day3-dispatch.yaml
apiVersion: gateway.nginx.org/v1alpha1
kind: AuthenticationFilter
metadata:
  name: dispatchers
  namespace: transit
spec:
  type: Basic
  basic:
    realm: Copperline dispatch
    secretRef: {name: dispatch-users}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: transit
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - backendRefs:
    - {name: web, port: 80}
  - matches:
    - path: {type: PathPrefix, value: /dispatch}
    filters:
    - type: ExtensionRef
      extensionRef: {group: gateway.nginx.org, kind: AuthenticationFilter, name: dispatchers}
    backendRefs:
    - {name: dispatch, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/day3-dispatch.yaml
st authenticationfilter dispatchers -n transit
echo "no password: $(gc /dispatch)  wrong: $(gc /dispatch -u dispatcher:nope)  right: $(gc /dispatch -u dispatcher:radio-check)"
g /dispatch -u dispatcher:radio-check | jq .headers
```
<details>
<summary>Signing in works, and the dispatch app receives an <code>authorization</code> header with the password in it (Base64 isn't encryption). How do you stop that with a <em>standard</em> filter, and how did NIC do it?</summary>

Add a `RequestHeaderModifier` filter with `remove: [Authorization]` to the same rule, after the AuthenticationFilter. NGINX checks the password first (`auth_basic` runs in the access phase), then the header is removed before the request goes upstream (`proxy_set_header Authorization ""`). On NIC (Sprint 8's solution): the `basicAuth` Policy plus `action.proxy.requestHeaders.set` with `{name: Authorization, value: ""}`. Same NGINX directive, but NIC's field can only *set* a header, so "remove" is written as "set to empty". Gateway API has a real `remove`. The header name shows in lower case here because curl spoke HTTP/2, where header names are always lower case. A check that looks for `Authorization` with a capital A would miss it.
</details>

### Activity 3.4: The 5-Second Timeout, the Standard Way (8 min)
The arrivals team wants answers in 5 seconds or less. Gateway API has a field for it. Replace the `arrivals` route:
```yaml
# file: lab/work/day3-arrivals.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: arrivals
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /arrivals}
    timeouts:
      request: 5s
    retry:
      attempts: 1
      codes: [500]
    backendRefs:
    - {name: arrivals, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/day3-arrivals.yaml
st httproute arrivals -n transit
timed gw '/arrivals/slow/a?ms=9000'
```
**Expected:** `Accepted=True UnsupportedField: … spec.rules[0].timeouts: Forbidden: Timeouts, spec.rules[0].retry: Forbidden: Retry`, and `200 after 9 s`. Take the unsupported fields back out (replace the whole file):
```yaml
# file: lab/work/day3-arrivals.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: arrivals
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /arrivals}
    backendRefs:                         # timeouts and retry removed
    - {name: arrivals, port: 80}
```
and try NGF's own policy, a new file:
```yaml
# file: lab/work/day3-proxysettings.yaml
apiVersion: gateway.nginx.org/v1alpha1
kind: ProxySettingsPolicy
metadata:
  name: arrivals-read-timeout
  namespace: transit
spec:
  targetRefs:
  - {group: gateway.networking.k8s.io, kind: HTTPRoute, name: arrivals}
  timeout:
    read: 5s
```
Apply both: the trimmed route and the new policy.
```bash
# host, lab/
kubectl apply -f work/day3-arrivals.yaml -f work/day3-proxysettings.yaml
st proxysettingspolicy arrivals-read-timeout -n transit
timed gw '/arrivals/slow/b?ms=9000'; timed gw '/arrivals/slow/c?ms=9000'
```
<details>
<summary><code>504 after 15 s</code>, twice (<code>glogs</code> shows three <code>upstream timed out</code> lines per request, one per pod). You've seen this before. What happened, and which field would fix it?</summary>

Sprint 8 Day 3, Activity 3.7, on a different controller. The policy sets `proxy_read_timeout 5s`, which applies **per try**. NGINX's default `proxy_next_upstream error timeout` then tries the next arrivals pod, and the next: 3 pods × 5 s = 15 s. Each timeout also counted as a failure (`max_fails=1`, `fail_timeout=10s`), so each pod was benched for 10 seconds. But the pods failed 5 seconds apart, so the first one was back in rotation just as the second request arrived, and that request walked all three again. In Sprint 8 the `fail-timeout` was 30 s, so the benches overlapped and the next request got `502` ("no live upstreams") straight away. Here that happens only now and then, because NGINX checks the bench time in whole seconds. The fix is `proxy_next_upstream_timeout 5s` (a budget for all tries) or not retrying timeouts. On NIC those are the VS upstream fields `next-upstream` and `next-upstream-timeout`. **NGF has no field for either**: not in ProxySettingsPolicy, not in UpstreamSettingsPolicy, and the standard `retry` field is unsupported.
</details>

### Activity 3.5: The Escape Hatch: SnippetsFilter (7 min)
When neither the standard nor NGF has a field, NGF allows raw NGINX directives, but only if the **control plane** allows snippets, which is a Helm setting. Keep it in a second values file, so `ngf-values.yaml` (the lab's own settings) stays unchanged:
```yaml
# file: lab/work/ngf-settings.yaml
nginxGateway:
  snippets:
    enable: true
```
```bash
# host, lab/
helm upgrade ngf oci://ghcr.io/nginx/charts/nginx-gateway-fabric --version 2.9.2 -n nginx-gateway \
  -f ngf-values.yaml -f work/ngf-settings.yaml --wait
kubectl -n edge get pods
```
About 20 seconds. Only the control plane restarts: the data plane pod keeps its name and age. Now the snippet, as a filter the arrivals rule references:
```yaml
# file: lab/work/day3-snippet.yaml
apiVersion: gateway.nginx.org/v1alpha1
kind: SnippetsFilter
metadata:
  name: arrivals-upstream
  namespace: transit
spec:
  snippets:
  - context: http.server.location        # inside each location of the rules that reference this filter
    value: |
      proxy_read_timeout 5s;
      proxy_next_upstream error timeout;
      proxy_next_upstream_timeout 5s;
```
Then give the arrivals rule the filter (replace the whole file):
```yaml
# file: lab/work/day3-arrivals.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: arrivals
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /arrivals}
    filters:                             # new: the snippet filter
    - type: ExtensionRef
      extensionRef: {group: gateway.nginx.org, kind: SnippetsFilter, name: arrivals-upstream}
    backendRefs:
    - {name: arrivals, port: 80}
```
```bash
# host, lab/
kubectl delete -f work/day3-proxysettings.yaml
kubectl apply -f work/day3-snippet.yaml -f work/day3-arrivals.yaml
st snippetsfilter arrivals-upstream -n transit; st httproute arrivals -n transit
timed gw '/arrivals/slow/d?ms=9000'; timed gw '/arrivals/slow/e?ms=9000'; timed gw '/arrivals/slow/f?ms=3000'
nconf http.conf | grep -n SnippetsFilter
```
**Expected:** `504 after 5 s` twice, and the 3-second answer still gets through. If the filter shows no status, it was created before snippets were enabled: apply it again after the Helm upgrade.

<details>
<summary>The snippet fixed it. Why is "off by default, and only through Helm" the right design, and what do you lose by using it?</summary>

A snippet is NGINX text that NGF copies into the configuration without understanding it. Anyone who can create a SnippetsFilter in their namespace can change what NGINX does for their routes (and a broken snippet can stop the whole Gateway's configuration from loading, for every team). So the platform team, who controls the control plane's Helm values, decides whether snippets exist at all. With a snippet you lose validation (Kubernetes checks the YAML, not the directives), portability, and the guarantee that NGF's own directives don't clash with yours. NIC had the same switch (`enableSnippets`) and the same trade-off. The difference on this requirement: NIC had **typed fields** for it, and NGF doesn't.
</details>

### Activity 3.6: The Half-Broken Pod (7 min)
One arrivals pod starts answering `500` to everything except its health check:
```bash
# host, lab/
pod-fail arrivals on
for i in $(seq 60); do gc /arrivals; done | sort | uniq -c
```
<details>
<summary>About half the requests failed, not a third, with one bad pod out of three. Why more than a third?</summary>

The load-balancing method is `random two least_conn`: pick two pods at random, send to the one with fewer active connections. The broken pod answers `500` instantly, so it rarely has an open connection, and it wins most comparisons it's part of. A fast-failing pod attracts traffic. NGINX doesn't count a `500` as a failure unless `proxy_next_upstream` includes `http_500`.
</details>

Add `http_500` to the snippet's `proxy_next_upstream` line (`proxy_next_upstream error timeout http_500;`) in `lab/work/day3-snippet.yaml`:
```bash
# host, lab/
kubectl apply -f work/day3-snippet.yaml
for i in $(seq 60); do gc /arrivals; done | sort | uniq -c
pod-stats arrivals
```
All `200`: each `500` is retried on another pod (for GET; NGINX doesn't retry a POST once it was sent). `pod-stats` shows the broken pod still gets tried now and then: every 10 seconds, when its `fail_timeout` runs out. To leave it alone for 30 seconds, set passive health on the **Service**:
```yaml
# file: lab/work/day3-upstream.yaml
apiVersion: gateway.nginx.org/v1alpha1
kind: UpstreamSettingsPolicy
metadata:
  name: arrivals-passive-health
  namespace: transit
spec:
  targetRefs:
  - {group: core, kind: Service, name: arrivals}
  healthCheck:
    passive:
      maxFails: 1
      failTimeout: 30s
```
```bash
# host, lab/
kubectl apply -f work/day3-upstream.yaml
st upstreamsettingspolicy arrivals-passive-health -n transit
nconf http.conf | sed -n '/^upstream transit_arrivals_80/,/^}/p' | grep server
pod-stats arrivals; for i in $(seq 60); do gc /arrivals; done | sort | uniq -c; pod-stats arrivals
pod-fail arrivals off
```
**Expected:** `server … max_fails=1 fail_timeout=30s` on every arrivals pod, and the broken pod's `served` counter barely moves.

### Activity 3.7: A Rolling Restart, and What a Long failTimeout Costs (6 min)
`arrivals-v1` still has Sprint 8's starter pod spec: no readiness probe, no `preStop`. Restart it under steady POSTs:
```bash
# host, lab/
( load gw 30 4 /arrivals -X POST -d x=1 > work/restart.txt ) &
sleep 2; kubectl -n transit rollout restart deploy arrivals-v1; kubectl -n transit rollout status deploy arrivals-v1; wait
cat work/restart.txt
```
<details>
<summary>Thousands of <code>502</code>s, far more than in Sprint 8. What did the 30-second <code>failTimeout</code> from Activity 3.6 have to do with it?</summary>

Without a readiness probe, each new pod joins the upstream before its app is listening. The first request to it is refused, NGINX counts the failure, and with `failTimeout: 30s` it benches that pod for 30 seconds. Old pods are leaving at the same time, so soon **every** pod in the upstream is benched and NGINX answers `502` ("no live upstreams") instantly. The fast `502`s are why the count is so high. Passive health makes a broken rollout worse, not better. The fix is the one from Sprint 8 Day 3: a readiness probe (no traffic until the app answers) and a `preStop` sleep (keep serving while NGINX is told the pod is leaving). The controller can't do this part.
</details>

If you see a handful of `000 curl-exit-16` even with a correct pod spec: that's curl reporting an HTTP/2 stream closed during an NGINX reload under heavy load. It happens with NIC too, and not with `--http1.1`. The sprint test sends its POSTs over HTTP/1.1 for that reason. A few `000 curl-exit-28` (no answer within `load`'s 10 seconds) are requests sent to an old pod whose network was already gone: no reset comes back, and the snippet sets the read timeout and the retry budget, not `proxy_connect_timeout` (60 s by default).

---

## 4. The Sprint Lab: Copperline's Edge on Gateway Fabric (30 Minutes)

Build Copperline's edge on NGF from the starter. The requirements are in [`README.md` section 4](README.md#4-lab-specification-copperlines-edge-on-gateway-fabric). Most of them are Sprint 8's, ported; three are new (a certificate kept in `certs`, the tracker over gRPC, the fares team's own hostname). You may reuse anything from this week's `work/` files.

**Start from a clean lab, then take the baseline.** The starter applies cleanly and every requirement fails:
```bash
# host, lab/
./lab.sh reset
rm -rf work/sprint && cp -r starter work/sprint
kubectl apply -f work/sprint/
cd .. && ./test_sprint09.sh; cd lab
```
The run ends with `Requirements: 0 / 12 passed` and **`Sprint 9 start is ready to go`**. The HTTPS checks show status `000`: the starter Gateway has no HTTPS listener.

**Then build.** Edit and add files in **`lab/work/sprint/`**, and apply the folder with `kubectl apply -f work/sprint/` as often as you like. Secrets are made with commands (`kubectl create secret …`, as in Activity 3.3 and Day 2). If you use snippets, enable them with Helm as in Activity 3.5. `lab/work/ngf-settings.yaml` stays in `work/`, **not** in `work/sprint/`: it's a Helm values file, so `kubectl apply -f work/sprint/` would fail on it.

Run the test from `sprints/sprint-9` (`cd .. && ./test_sprint09.sh; cd lab`). It takes about 90 seconds, because requirement 8 does a real rolling restart under load and requirement 9 waits for a pod's bench time. Each failure says what it sent and what came back.

<details>
<summary>Hints, if you're stuck (one per requirement, no YAML)</summary>

1. **HTTPS:** who must allow the Gateway to use a Secret in `certs`, and where does that object live? The redirect's `Location` must carry the lab's HTTPS port.
2. **Routes:** `/arrivalsboard` must reach web. Which path type gives that?
3. **Fares:** the test creates a namespace `intruder` and attaches a route from it. "All" isn't an answer.
4. **Rate limit:** a policy on the fares route, with the burst served at once.
5. **Canary:** Gateway API has no cookie match.
6. **Dispatch:** one NGF filter and one standard filter, on the same rule, in the right order.
7. **Five seconds:** Activities 3.4 and 3.5. The test also checks the canary's path.
8. **Zero downtime:** your copy of `arrivals-v1.yaml`. Sprint 8 Day 3.
9. **Half-broken pod:** what counts as a failure, and for how long is a failed pod left alone?
10. **Tracker:** a GRPCRoute; the test uses the `.proto` file, not reflection.
11. **fares.copperline.test:** the fares team's own listener, with their own certificate, from their namespace. The Gateway's owner has to allow it.
12. **Body limits:** 1 MB happens to be NGINX's default, but the platform team states it on the Gateway. What lets one route go higher?
</details>

`lab/solution/` is the reference (`lab/solution/apply.sh` applies it to a reset lab).

---

## 5. Day 3 Concept Examination (10-Question Randomized Quiz)
```bash
# host, any directory (a second terminal)
cd /srv/nginx-journey && python3 -m http.server 8090
```
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=9&day=3**

**Enterprise side quest (optional):** [NGINX Plus on Both Controllers, and AI Inference Routing](day_03_enterprise.md). Part 1 covers NIC and NGF with NGINX Plus: API-driven upstream updates instead of reloads, active health checks, session persistence, JWT, and the Plus dashboards. Part 2 adds the Gateway API Inference Extension on Gateway Fabric: routing completion requests to the model server that already holds their prompt. Its quiz is at `quiz.html?sprint=9&day=3&pool=enterprise`.

---

## 6. Key Takeaways for Day 3
* NGF's extensions are typed objects that **attach** to Gateway API objects: policies point at a Gateway, route or Service; filters are referenced from a rule. Status shows on both sides.
* Inherited policies (ClientSettingsPolicy) let the platform team set a default and a team override it on their route. UpstreamSettingsPolicy targets a **Service** and is shared by every route using it.
* The standard `timeouts` and `retry` are `UnsupportedField` on NGF 2.9: accepted, ignored, reported.
* NGF has no field for `proxy_next_upstream` or its timeout, so Sprint 8's 5-second limit and half-broken-pod fixes need a SnippetsFilter, enabled through Helm by the platform team. NIC had typed fields for both.
* NGINX behaves the same under both controllers: per-try timeouts, `500`s that aren't failures, and zero downtime that depends on the pod spec. A long `failTimeout` without a readiness probe turns a rollout into an outage.
