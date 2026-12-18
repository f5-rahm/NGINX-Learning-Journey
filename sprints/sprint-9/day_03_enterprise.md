# Sprint 9 &bull; Day 3 Side Quest (Optional): NGINX Plus on Both Controllers, and AI Inference Routing
**Day:** 3 of 3 (optional)  
**Estimated Time:** Part 1: 60 minutes (10 concepts, 5 setup, 45 activities). Part 2: 45 minutes (15 concepts, 25 activities, 5 quiz). One quiz covers both.  
**Theme:** Two parts that can be done in either order. **Part 1** runs NIC and NGF with NGINX Plus side by side and compares what Plus adds to each. It also covers Sprint 8's deferred side quest. **Part 2** uses open source NGF and the **Gateway API Inference Extension** to route requests for Copperline's trip-planning assistant to the model server that is best placed to answer them. A normal Service can't do that, and NIC has no equivalent.

---

# Part 1: NGINX Plus on NIC and NGF

## 1. Concepts to Understand (10 Minutes)

### 1.1 Where Plus Plugs In
Both controllers can run NGINX Plus instead of open source NGINX. The control plane doesn't change; what it can **ask NGINX to do** does:

| | NIC with Plus | NGF with Plus |
| :--- | :--- | :--- |
| Image | `private-registry.nginx.com/nginx-ic/nginx-plus-ingress:5.8.0` (controller and NGINX Plus in one image) | Control plane unchanged; the **data plane** image becomes `private-registry.nginx.com/nginx-gateway-fabric/nginx-plus:2.9.2` |
| License | Secret → `controller.mgmt.licenseTokenSecretName` | Secret → `nginx.usage.secretName`; the control plane sends the JWT to each data plane over the agent connection, like a certificate |
| Endpoint changes | Written to the upstream through the Plus API, **no reload** | Upstreams have a `state` file and no `server` lines; the agent updates them through the Plus API on a local socket, **no reload** |
| Weight changes (canary) | Through the Plus API, no reload, with `enableWeightChangesDynamicReload` | A configuration change: **a reload** |
| Plus API and dashboard | Port 8080 in the pod, read-only | Port 8765 in each data plane pod, read-only, `127.0.0.1` only (`nginxPlus.allowedAddresses` in NginxProxy to widen it) |
| Two of them next to open source | Own IngressClass (`nginx-plus`) | Own GatewayClass **and controller name**, so the two control planes never both claim one Gateway; CRDs installed once (`--skip-crds`) |

### 1.2 What Each One Exposes

| Plus feature | NIC 5.8 (VirtualServer / Policy) | NGF 2.9 |
| :--- | :--- | :--- |
| Active health checks (`mandatory`, `persistent`, custom match) | VS upstream `healthCheck` | UpstreamSettingsPolicy `healthCheck.active` (on the **Service**) |
| `least_time` load balancing | VS upstream `lb-method` | UpstreamSettingsPolicy `loadBalancingMethod` |
| JWT validation and claim authorization | `jwt` Policy, `authorization` (5.8), `errorCode` | AuthenticationFilter `type: JWT`, `authorization.rules` |
| OpenID Connect | `oidc` Policy | AuthenticationFilter `type: OIDC` |
| Session persistence (`sticky cookie`) | VS upstream `sessionCookie` | Nothing in the standard-channel CRDs this lab installs, and no NGF policy |
| `max_conns` and a queue | VS upstream `max-conns`, `queue` | No field |
| Slow start | VS upstream `slow-start` | No field |
| WAF (F5 WAF for NGINX) | `waf` Policy | WAFPolicy |
| Live dashboard and metrics | Yes | Yes, per data plane pod |

Policies are read per Gateway. A Plus-only field in a policy that also applies to an **open source** Gateway makes that Gateway reject the whole policy. The Plus Gateway applies it.

<details>
<summary>NGF moved endpoint updates to the Plus API but still reloads for a weight change. Why does that matter for Copperline's canary?</summary>

A canary is typically moved in steps (10%, 25%, 50%, 100%), each one a configuration change. With NGF Plus, each step is a reload: new workers, old ones draining, long-lived connections (WebSockets, gRPC streams like the tracker's `Follow`) held by old workers until they finish. With NIC Plus and `enableWeightChangesDynamicReload`, the weights change in place. Endpoint churn, which happens far more often (scaling, rollouts, node changes), causes no reloads on either.
</details>

---

## 2. Setup (5 Minutes)
Part 1 adds two controllers next to the open source ones. Start from a reset lab:
```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-9/lab
./lab.sh reset
./lab.sh plus up
source helpers.sh
```
`./lab.sh plus up` (about a minute) reads `~/plus/license.jwt` ([docs/nginx-plus-lab.md](../../docs/nginx-plus-lab.md)), stores it in each new namespace as a license Secret and as a registry pull Secret, then installs:

| Release | Namespace | Class | Host ports | Values |
| :--- | :--- | :--- | :--- | :--- |
| `nicplus` | `nginx-plus` | IngressClass `nginx-plus` | 8105 / 8106 | `lab/plus/nic-plus-values.yaml` |
| `ngfplus` | `nginx-gateway-plus` | GatewayClass `nginx-plus` | 8107 / 8108 (NodePorts 30107/30108 for listeners 80/443) | `lab/plus/ngf-plus-values.yaml` |

The helpers `who`, `load`, `burst` and `timed` take `gwplus` or `nicplus`. `gp`/`gpc` and `ip`/`ipc` are `g`/`gc` for the two Plus controllers.

---

## 3. Activities (45 Minutes)

### Activity 3.1: Two More Controllers (6 min)
```bash
# host, lab/
cat plus/ngf-plus-values.yaml
kubectl get gatewayclass,ingressclass
kubectl -n nginx-gateway-plus get pods
```
Two GatewayClasses with two controller names, two IngressClasses. The platform team's Plus Gateway, with the transit route for `/`:
```yaml
# file: lab/work/sq1-base.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: copperline-plus
  namespace: edge
spec:
  gatewayClassName: nginx-plus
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
          - {key: kubernetes.io/metadata.name, operator: In, values: [transit]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: edge-gateways-read-copperline-tls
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
  name: transit-plus
  namespace: transit
spec:
  parentRefs:
  - {name: copperline-plus, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - backendRefs:
    - {name: web, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/sq1-base.yaml
kubectl -n edge rollout status deploy/copperline-plus-nginx-plus
until [ "$(gpc /)" = 200 ]; do sleep 2; done; gpc /
kubectl -n edge get deploy,svc,secret
kubectl -n edge exec deploy/copperline-plus-nginx-plus -c nginx -- nginx -v
kubectl -n edge logs deploy/copperline-plus-nginx-plus -c nginx | grep -m1 'license accepted'
./lab.sh plus conf gw main-includes/mgmt.conf
```
The data plane is named after the Gateway **and** its class (`copperline-plus-nginx-plus`), its Service has only port 443, and it runs NGINX Plus R37. The pod is `Ready` a few seconds before its first configuration arrives (Day 1's lesson again), hence the `until` loop.

<details>
<summary>Look at the Secrets in <code>edge</code>. Where does the license live now, and who can read it?</summary>

NGF copied the license Secret and the registry Secret into the **Gateway's** namespace (`copperline-plus-nginx-plus-nplus-license`, `...-regcred`), mounts the license at `/etc/nginx/license.jwt` for NGINX Plus to start, and the agent writes it again under `/etc/nginx/secrets/` (referenced from the `mgmt` block). Every namespace that holds a Plus Gateway holds a copy of the license JWT, which is also the registry credential. Whoever can read Secrets in `edge` can read it. NIC Plus keeps its copy in its own namespace, `nginx-plus`. Keep Plus Gateways in namespaces only the platform team can read.
</details>

The NIC Plus side, as one VirtualServer (it needs its own copy of the certificate in `transit`, Day 2):
```bash
# host, lab/
kubectl -n transit create secret tls copperline-tls --cert=certs/copperline.crt --key=certs/copperline.key
```
```yaml
# file: lab/work/sq1-nic-vs.yaml
apiVersion: k8s.nginx.org/v1
kind: VirtualServer
metadata:
  name: transit-plus
  namespace: transit
spec:
  ingressClassName: nginx-plus
  host: transit.copperline.test
  tls:
    secret: copperline-tls
  upstreams:
  - {name: web, service: web, port: 80}
  - {name: arrivals, service: arrivals, port: 80}
  - {name: arrivals-v2, service: arrivals-v2, port: 80}
  routes:
  - path: /
    action: {pass: web}
  - path: /arrivals
    splits:
    - {weight: 90, action: {pass: arrivals}}
    - {weight: 10, action: {pass: arrivals-v2}}
```
And the same arrivals canary on the NGF Plus Gateway:
```yaml
# file: lab/work/sq1-arrivals.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: arrivals-plus
  namespace: transit
spec:
  parentRefs:
  - {name: copperline-plus, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /arrivals}
    backendRefs:
    - {name: arrivals, port: 80, weight: 90}
    - {name: arrivals-v2, port: 80, weight: 10}
```
```bash
# host, lab/
kubectl apply -f work/sq1-nic-vs.yaml -f work/sq1-arrivals.yaml; sleep 5
kubectl -n transit get vs transit-plus
for v in gwplus nicplus; do echo "$v: $(who $v 100 /arrivals | awk '{c[$3]+=$1} END {for (k in c) printf "%s=%d ", k, c[k]}')"; done
```

### Activity 3.2: Reloads You Don't Need (8 min)
```bash
# host, lab/
./lab.sh plus conf gw http.conf | sed -n '/^upstream transit_arrivals_80/,/^}/p' | grep -v '^\s*$'
kubectl -n edge exec deploy/copperline-plus-nginx-plus -c nginx -- sh -c 'ls /var/lib/nginx/state; cat /var/lib/nginx/state/transit_arrivals_80.conf'
./lab.sh plus conf gw plus-api.conf
```
NGF Plus's arrivals upstream has **no `server` lines**, only `state /var/lib/nginx/state/transit_arrivals_80.conf`: the pod IPs are in that file, written through the Plus API on a local socket (`api write=on`). The API on port 8765 is read-only and only answers `127.0.0.1`.

Scale arrivals out and in, then change the canary to 50/50 on both:
```bash
# host, lab/
preloads
kubectl -n transit scale deploy arrivals-v1 --replicas=5; kubectl -n transit rollout status deploy arrivals-v1; sleep 5; preloads
kubectl -n transit scale deploy arrivals-v1 --replicas=3; sleep 10; preloads
sed -i 's/weight: 90/weight: 50/; s/weight: 10/weight: 50/' work/sq1-nic-vs.yaml work/sq1-arrivals.yaml
kubectl apply -f work/sq1-nic-vs.yaml -f work/sq1-arrivals.yaml; sleep 8; preloads
for v in gwplus nicplus; do echo "$v: $(who $v 100 /arrivals | awk '{c[$3]+=$1} END {for (k in c) printf "%s=%d ", k, c[k]}')"; done
./lab.sh plus logs gw 400 | grep 'updated HTTP Upstreams' | tail -2 | cut -c1-140
```
<details>
<summary>Which of the three changes reloaded which controller? Compare with Day 1 Activity 3.7.</summary>

Scaling out and in: **no reloads on either** Plus controller (NIC Plus `endpoints` stays at 0; NGF Plus's config-apply count stays put while "Successfully updated HTTP Upstreams" goes up). On Day 1, the open source versions of both reloaded for every endpoint change. The weight change: NIC Plus **no reload** (`lab/plus/nic-plus-values.yaml` sets `enableWeightChangesDynamicReload: true`, so the split weights change through the API), NGF Plus **one config apply**, a reload. NGF's weights are a `split_clients` block in the configuration, not upstream state.
</details>

Set the canary back to 90/10:
```bash
# host, lab/
sed -i -E 's/(name: arrivals, port: 80, weight: )50/\190/; s/(name: arrivals-v2, port: 80, weight: )50/\110/; s/weight: 50(, action: \{pass: arrivals\})/weight: 90\1/; s/weight: 50(, action: \{pass: arrivals-v2\})/weight: 10\1/' work/sq1-nic-vs.yaml work/sq1-arrivals.yaml
grep -h weight work/sq1-nic-vs.yaml work/sq1-arrivals.yaml
kubectl apply -f work/sq1-nic-vs.yaml -f work/sq1-arrivals.yaml
```

### Activity 3.3: Active Health Checks, and a Policy Two Gateways Read (10 min)
On NGF, health checks belong to the **Service** (UpstreamSettingsPolicy). `pod-fail` makes one pod answer 500 to everything except `/healthz`, so check a real path:
```yaml
# file: lab/work/sq1-health.yaml
apiVersion: gateway.nginx.org/v1alpha1
kind: UpstreamSettingsPolicy
metadata:
  name: arrivals-active-health
  namespace: transit
spec:
  targetRefs:
  - {group: core, kind: Service, name: arrivals}
  healthCheck:
    active:
      path: /arrivals/health
      interval: 2s
      fails: 1
      passes: 2
      mandatory: true          # a new pod gets traffic only after it has passed
      persistent: true         # ...unless it was healthy before a reload
```
On NIC Plus, the same check is part of the upstream. In `lab/work/sq1-nic-vs.yaml`, replace the line `- {name: arrivals, service: arrivals, port: 80}` with:
```yaml
# file: lab/work/sq1-nic-vs.yaml, in spec.upstreams
  - name: arrivals
    service: arrivals
    port: 80
    healthCheck:
      enable: true
      path: /arrivals/health
      interval: 2s
      fails: 1
      passes: 2
      mandatory: true
      persistent: true
```
```bash
# host, lab/
kubectl apply -f work/sq1-health.yaml -f work/sq1-nic-vs.yaml
st upstreamsettingspolicy arrivals-active-health -n transit; kubectl -n transit get vs transit-plus
./lab.sh plus conf gw http.conf | grep -E '@hc-|health_check'
./lab.sh plus conf nic vs_transit_transit-plus.conf | grep health_check
pod-fail arrivals on v1; sleep 6
B=$(pod-stats arrivals v1 | jq .served)
for v in gwplus nicplus; do echo "$v: $(for i in $(seq 60); do curl -s -o /dev/null -w '%{http_code}\n' --resolve $S9_HOST:$(_s9port $v):127.0.0.1 --cacert $S9_CA https://$S9_HOST:$(_s9port $v)/arrivals; done | sort | uniq -c | tr '\n' ' ')"; done
echo "the broken pod answered $(( $(pod-stats arrivals v1 | jq .served) - B )) requests (health checks included)"
./lab.sh plus api
papi gw /http/upstreams/transit_arrivals_80 | jq -c '.peers[] | {server, state, health_checks}'
papi nic /http/upstreams | jq -c '.["vs_transit_transit-plus_arrivals"].peers[] | {server, state}'
pod-fail arrivals off v1
```
All `200` through both (the 10% going to v2 included), and the broken pod saw only health checks: it was `unhealthy` before any client reached it. Compare Day 3 Activity 3.6, where open source NGF needed a snippet (`http_500`) to **retry** after a client request had already failed once. The NGF health check runs from its own internal location (`location @hc-transit_arrivals_80`), not from the route's.

Now the open source Gateway serves arrivals too, and reads the same Service policy:
```yaml
# file: lab/work/sq1-oss.yaml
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
          - {key: kubernetes.io/metadata.name, operator: In, values: [transit]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: arrivals-oss
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - backendRefs:
    - {name: arrivals, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/sq1-oss.yaml; kubectl -n edge rollout status deploy/copperline-nginx
st upstreamsettingspolicy arrivals-active-health -n transit
kubectl -n transit patch upstreamsettingspolicy arrivals-active-health --type=merge -p '{"spec":{"loadBalancingMethod":"least_time header"}}'
sleep 5; ./lab.sh plus conf gw http.conf | grep -A1 '^upstream transit_arrivals_80'
gc /arrivals
```
<details>
<summary>One policy, two ancestors, two answers. What does the open source Gateway do with it, and what's the risk?</summary>

The Plus Gateway: `Accepted=True`, and it now uses `least_time header` too. The open source Gateway: `Accepted=False Invalid: spec.healthCheck.active: Forbidden: active health checks are only supported with NGINX Plus`, and it ignores the **whole** policy, passive health and load-balancing method included. Traffic through it still works (`gc /arrivals` is `200`), but none of the policy applies there. When open source and Plus Gateways share a Service, read the policy's status per ancestor, or keep Plus-only settings on Services that only the Plus Gateway uses.
</details>

```bash
# host, lab/
kubectl delete -f work/sq1-oss.yaml
```

### Activity 3.4: A Health Check Isn't a Readiness Probe (6 min)
`arrivals-v1` still has no readiness probe and no `preStop` (Sprint 8's starter spec). With `mandatory` health checks, new pods only get traffic after passing. Is that enough for a clean rollout?
```bash
# host, lab/
( load gwplus 35 3 '/arrivals/slow/x?ms=200' -X POST -d trip=42 --http1.1 > work/sq1-gw.txt ) &
( load nicplus 35 3 '/arrivals/slow/x?ms=200' -X POST -d trip=42 --http1.1 > work/sq1-nic.txt ) &
sleep 2; kubectl -n transit rollout restart deploy arrivals-v1; kubectl -n transit rollout status deploy arrivals-v1; wait
cat work/sq1-gw.txt work/sq1-nic.txt
```
<details>
<summary>Hundreds of <code>502</code>s on both. Why didn't <code>mandatory</code> save the rollout?</summary>

Kubernetes decides the rollout's pace from **readiness**, and without a probe each new pod is "ready" the moment its container starts. Kubernetes then terminates an old pod, and the next, while NGINX still holds the new pods in their mandatory check (`passes: 2` × 2 s, after an app that needs 3 s to start). Soon no old pod is left and no new one has passed: "no live upstreams", `502`. The health check is NGINX's opinion; Kubernetes can't see it. Zero downtime still needs a readiness probe and a `preStop` sleep in the pod spec, as in Sprint 8 Day 3.
</details>

```bash
# host, lab/
kubectl apply -f solution/arrivals-v1.yaml; kubectl -n transit rollout status deploy arrivals-v1; sleep 8
( load gwplus 35 3 '/arrivals/slow/x?ms=200' -X POST -d trip=42 --http1.1 > work/sq1-gw.txt ) &
( load nicplus 35 3 '/arrivals/slow/x?ms=200' -X POST -d trip=42 --http1.1 > work/sq1-nic.txt ) &
sleep 2; kubectl -n transit rollout restart deploy arrivals-v1; kubectl -n transit rollout status deploy arrivals-v1; wait
cat work/sq1-gw.txt work/sq1-nic.txt
```
With the probe and `preStop`: every request `200` on both.

### Activity 3.5: Dispatchers by Token Claim (9 min)
Dispatchers carry `roles: [dispatcher]` in a JWT signed with the lab's key (`lab/secrets/jwt.key`, HS256). Each controller wants the key in its own Secret format:
```bash
# host, lab/
python3 tools.py jwk | jq .
kubectl -n transit create secret generic copperline-jwks --from-literal=auth="$(python3 tools.py jwk)"
kubectl -n transit create secret generic copperline-jwk --type=nginx.org/jwk --from-literal=jwk="$(python3 tools.py jwk)"
decode "$(token alice gold dispatcher,staff)" | jq -c .claims
```
NGF Plus: an AuthenticationFilter of type JWT on the dispatch rule:
```yaml
# file: lab/work/sq1-dispatch-gw.yaml
apiVersion: gateway.nginx.org/v1alpha1
kind: AuthenticationFilter
metadata:
  name: dispatchers-jwt
  namespace: transit
spec:
  type: JWT
  jwt:
    realm: Copperline Dispatch
    source: File
    file:
      secretRef: {name: copperline-jwks}   # Opaque Secret, the JWKS under the key "auth"
    authorization:
      rules:
      - claims:
        - name: roles
          values: [dispatcher]
        - name: sub
          match: Regex
          values: [".+"]
          proxySetHeader: X-User         # the token's sub, sent to the app as X-User
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: dispatch-plus
  namespace: transit
spec:
  parentRefs:
  - {name: copperline-plus, namespace: edge}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /dispatch}
    filters:
    - type: ExtensionRef
      extensionRef: {group: gateway.nginx.org, kind: AuthenticationFilter, name: dispatchers-jwt}
    backendRefs:
    - {name: dispatch, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/sq1-dispatch-gw.yaml; sleep 5
st authenticationfilter dispatchers-jwt -n transit
echo "no token $(gpc /dispatch/board)  rider $(gpc /dispatch/board -H "Authorization: Bearer $(token carol free rider)")  dispatcher $(gpc /dispatch/board -H "Authorization: Bearer $(token alice gold dispatcher,staff)")"
kubectl -n transit get authenticationfilter dispatchers-jwt -o jsonpath='{.spec.jwt.authorization}{"\n"}'
./lab.sh plus conf gw | grep require
```
<details>
<summary>The rider, with a valid token but no <code>dispatcher</code> role, got in. Read the stored object and the include file's name. What happened, and what's the fix?</summary>

The rule's `require` defaulted to **`Any`** (the stored object shows `"require":"Any"` inside the rule, and the include is `..._rule_0_require_any.conf`): a token passes if **any one** claim in the rule matches, and every token has a `sub`. Add `require: All` to the rule (`- require: All` with `claims:` under it), so both claims must match. The top-level `authorization.require` combines **rules**, not the claims inside one. A default that turns two conditions into "either" is worth a test in any pipeline that changes these filters.
</details>

Fix it: in `lab/work/sq1-dispatch-gw.yaml`, change `      - claims:` to `      - require: All` followed by `        claims:` on the next line (same indentation as `require`), and apply. Then NIC Plus, with 5.8's claim authorization:
```yaml
# file: lab/work/sq1-dispatch-nic.yaml
apiVersion: k8s.nginx.org/v1
kind: Policy
metadata:
  name: dispatchers-jwt
  namespace: transit
spec:
  ingressClassName: nginx-plus
  jwt:
    realm: Copperline Dispatch
    secret: copperline-jwk                # type nginx.org/jwk, the JWKS under the key "jwk"
    authorization:
      errorCode: 403
      rules:
      - require: All
        claims:
        - name: roles
          match: Contains
          values: [dispatcher]
        - name: sub
          match: Present
          proxySetHeader: X-User
```
In `lab/work/sq1-nic-vs.yaml`, add `- {name: dispatch, service: dispatch, port: 80}` to `spec.upstreams`, and at the end of `spec.routes`:
```yaml
# file: lab/work/sq1-nic-vs.yaml, at the end of spec.routes
  - path: /dispatch
    policies:
    - name: dispatchers-jwt
    action: {pass: dispatch}
```
```bash
# host, lab/
kubectl apply -f work/sq1-dispatch-gw.yaml -f work/sq1-dispatch-nic.yaml -f work/sq1-nic-vs.yaml
kubectl -n transit get vs transit-plus; kubectl -n transit get policy dispatchers-jwt
for v in gwplus nicplus; do c() { curl -s -o /dev/null -w '%{http_code}' --resolve $S9_HOST:$(_s9port $v):127.0.0.1 --cacert $S9_CA "$@" https://$S9_HOST:$(_s9port $v)/dispatch/board; }
  echo "$v: no token $(c)  rider $(c -H "Authorization: Bearer $(token carol free rider)")  dispatcher $(c -H "Authorization: Bearer $(token alice gold dispatcher,staff)")  forged $(c -H "Authorization: Bearer $(token alice gold dispatcher | sed 's/.$/x/')")"; done
gp /dispatch/board -H "Authorization: Bearer $(token alice gold dispatcher)" -H 'X-User: mallory' | jq -r '.headers."X-User"'
ip /dispatch/board -H "Authorization: Bearer $(token alice gold dispatcher)" -H 'X-User: mallory' | jq -r '.headers."X-User"'
```
Both: no token `401`, forged `401`, dispatcher `200`, `X-User: alice` (not the `mallory` the client sent). The rider: **`401` on NGF, `403` on NIC**. NIC's `errorCode` separates "who are you?" from "you may not"; NGF's filter answers `401` for both.

### Activity 3.6: What Only NIC Plus Has (5 min)
In `lab/work/sq1-nic-vs.yaml`, add to the `arrivals` upstream (after `persistent: true`, at the indentation of `healthCheck`):
```yaml
# file: lab/work/sq1-nic-vs.yaml, in the arrivals upstream
    sessionCookie:
      enable: true
      name: copperline_route       # letters, digits and _ only: a dash makes the VirtualServer Invalid
      expires: 1h
    max-conns: 2
    queue:
      size: 20
      timeout: 10s
```
```bash
# host, lab/
kubectl apply -f work/sq1-nic-vs.yaml; sleep 3; kubectl -n transit get vs transit-plus
./lab.sh plus conf nic vs_transit_transit-plus.conf | sed -n '/upstream vs_transit_transit-plus_arrivals {/,/}/p'
: > work/jar.txt; echo "with the cookie: $(who nicplus 8 /arrivals -c work/jar.txt -b work/jar.txt | tr -s ' ' | tr '\n' ' ')"
echo "without:         $(who nicplus 8 /arrivals | tr -s ' ' | tr '\n' ' ')"
for v in nicplus gwplus; do S=$(date +%s); echo "$v, 15 parallel 2-second requests: $(burst $v 15 '/arrivals/slow/q?ms=2000' | tr -s ' ' | tr '\n' ' ') in $(( $(date +%s) - S )) s"; done
```
<details>
<summary>NIC Plus took 6–7 s for the 15 slow requests, NGF Plus 2 s, all <code>200</code>. Which is better? And why did the cookie keep most, but not all, answers on one pod?</summary>

NIC Plus let at most 2 requests per pod (6 in all) reach the arrivals pods at once and **queued** the rest in NGINX, so they arrived in waves. NGF Plus sent all 15 at once. For an app that falls over at 3 concurrent requests per pod, the queue is the difference between slower answers and errors; for this app, which handles concurrency fine, it only added latency. `sticky cookie` kept the client's v1 answers on one pod. The canary split is decided first, so about 1 in 10 still went to v2: the cookie belongs to the v1 upstream and only pins the pod inside it. NGF has no session persistence field in this lab's CRDs. Neither does NGF have `slow-start` (Sprint 8's side quest showed NIC's, and that it's disabled under `random two least_conn`).
</details>

### Activity 3.7: Two Dashboards (3 min)
`./lab.sh plus api` (run in Activity 3.3) forwards NIC Plus's API to `127.0.0.1:8085` and NGF Plus's to `127.0.0.1:8109`. From a workstation, tunnel them (`ssh -L 8085:127.0.0.1:8085 -L 8109:127.0.0.1:8109 <lab-host>`) and open `/dashboard.html` on each.
```bash
# host, lab/
papi gw /http/server_zones | jq 'keys'; papi nic /http/server_zones | jq 'keys'
curl -s -o /dev/null -w 'NGF Plus write: %{http_code}\n' -X DELETE http://127.0.0.1:8109/api/9/http/upstreams/transit_arrivals_80/servers/0
./lab.sh plus api-stop
```
Both expose zones per host and upstreams per Service (NGF names them `<namespace>_<service>_<port>`, NIC `vs_<namespace>_<vs>_<upstream>`). Writes are refused (`405`): on NGF only the agent writes, through the socket.

When you're done:
```bash
# host, lab/
./lab.sh plus down          # both Plus controllers, their Gateway and namespaces; the open source lab keeps running
```

---

## 4. Part 1 Takeaways
* Both controllers apply endpoint changes through the Plus API without reloads. NIC Plus also changes split weights without a reload; NGF Plus reloads for them.
* NGF puts Plus features where its open source features are: active health checks and `least_time` on the Service (UpstreamSettingsPolicy), JWT and OIDC in an AuthenticationFilter. NIC puts them on the VirtualServer upstream and in Policies, and adds what NGF doesn't have: sticky sessions, `max-conns` with a queue, slow start, and `403` for a valid token without the right claims.
* A Plus-only field makes an open source Gateway reject the whole policy. Read status per ancestor when Gateways share Services.
* Active health checks keep broken pods away from clients before they fail a request, but they don't replace readiness probes: Kubernetes paces rollouts by readiness only.
* JWT claim rules on NGF default to `Any` within a rule. Say `require: All` when you mean it.

---

# Part 2: Ask Copperline: the Gateway API Inference Extension

## 1. Concepts to Understand (15 Minutes)

### 1.1 Why a Service Is the Wrong Load Balancer for a Model
Copperline runs a small language model, `copperline/assist-8b`, on three model server pods, with two LoRA adapters (`trip-planner`, `lost-and-found`) loaded on top of it. Requests to it don't look like web requests:

| | A web request | A completion request |
| :--- | :--- | :--- |
| Duration | Milliseconds, similar each time | Seconds to minutes, depending on prompt and answer length |
| What makes a pod "best" | Fewest connections | Shortest **queue**, free **KV cache**, the requested **LoRA adapter already loaded**, and above all: the **prompt's prefix already cached** |
| Cost of a wrong choice | A few milliseconds | The whole prompt is processed again (prefill), on a pod that may already be busy |

A long system prompt shared by many requests ("You are Copperline Assist…" plus rules) is processed once and cached on the pod that answered. Sending the next request with the same prefix to that pod skips most of the work. Round robin or `least_conn` sends it anywhere.

### 1.2 The Pieces
| Piece | What it is | Who provides it |
| :--- | :--- | :--- |
| **InferencePool** (`inference.networking.k8s.io/v1`) | A group of model server pods (a label selector and a port), like a Service, plus a reference to its endpoint picker | Inference Extension CRDs |
| **Endpoint picker (EPP)** | A separate service that knows each pod's queue, cache and adapters (it scrapes the model servers' metrics and tracks prefixes) and answers one question per request: "which pod?" | This lab: the `llm-d` router (EPP), installed with Helm. Not part of NGINX. |
| **HTTPRoute** | Unchanged Gateway API: a `backendRef` of kind `InferencePool` instead of a Service | The application team |
| **NGF** | For every request on that rule, NGINX asks the EPP over gRPC, then proxies to the pod it named | NGF 2.9 with `gwAPIInferenceExtension` turned on: native NGINX directives (`inference_epp`), no njs |

**Failure mode.** The InferencePool says what happens if the EPP doesn't answer: `FailOpen` (send the request to any pod in the pool) or `FailClose` (refuse it). The lab's pool is `FailOpen`.

### 1.3 NIC
F5 NGINX Ingress Controller 5.8 has no Inference Extension support: no InferencePool backend, no endpoint picker. With NIC, the model servers would be an ordinary upstream behind a Service. Part 2 is Gateway Fabric only, with an ordinary Service route next to it for comparison.

<details>
<summary>The EPP decides the pod, and NGINX proxies to it. Why not let the EPP proxy the request itself?</summary>

Then every completion request (and every streamed token of the answer) would pass through another proxy hop, and the EPP would need its own TLS, timeouts, retries and scaling for the full traffic. In this design, the EPP only answers a small gRPC question per request (it does read the request body, to find the model and the prompt) and never handles the response. NGINX keeps doing what it does well (TLS, connection handling, streaming the answer back), and if the EPP fails, `FailOpen` lets NGINX carry on without it.
</details>

---

## 2. Setup (5 Minutes)
Part 2 starts from a reset lab, with only an HTTP listener on the Gateway. Your sprint lab files stay in `lab/work/sprint/`, ready to apply again later.
```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-9/lab
./lab.sh reset
./lab.sh assist up
source helpers.sh
```
`./lab.sh assist up` (about 30 seconds) installs the Inference Extension CRDs that match NGF 2.9.2 (InferencePool, bundle v1.6.2), turns on NGF's support with a Helm upgrade (`nginxGateway.gwAPIInferenceExtension.enable=true`, the rest of NGF's settings unchanged), and starts the model servers in namespace `assist`. They are three pods of **llm-d-inference-sim**, a vLLM simulator that speaks the OpenAI API, reports vLLM's metrics and simulates a prefix cache, without a GPU or model weights. It answers with nonsense text and an `X-Inference-Pod` header naming the pod that answered.
```bash
# host, lab/
kubectl -n assist get pods,svc
kubectl get crd | grep inference
```

---

## 3. Activities (25 Minutes)

### Activity 3.1: The Pool and Its Endpoint Picker (6 min)
The Gateway, with one HTTP listener that only namespace `assist` may use:
```yaml
# file: lab/work/sq-gateway.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: copperline
  namespace: edge
spec:
  gatewayClassName: nginx
  listeners:
  - name: http
    protocol: HTTP
    port: 80
    hostname: "*.copperline.test"
    allowedRoutes:
      namespaces:
        from: Selector
        selector:
          matchExpressions:
          - {key: kubernetes.io/metadata.name, operator: In, values: [assist]}
```
The InferencePool and EPP come from the llm-d router's Helm chart. `lab/assist/router-values.yaml` selects the model server pods and lowers the EPP's resource requests (by default it asks for 8 CPUs and 8 GiB, and would stay `Pending` on a lab box):
```bash
# host, lab/
cat assist/router-values.yaml
kubectl apply -f work/sq-gateway.yaml
helm install assist oci://ghcr.io/llm-d/charts/llm-d-router-gateway --version v0.11.0 -n assist -f assist/router-values.yaml --wait
kubectl -n assist get deploy,svc,inferencepool
kubectl -n assist get inferencepool assist -o jsonpath='{.spec}' | jq .
```
The chart's version tag starts with `v` (`v0.11.0`): without it, Helm reports `not found`. The pool selects `app: assist-sim` on port 8000 and points (`endpointPickerRef`) at the Service `assist-epp`, port 9002, with `failureMode: FailOpen`.

### Activity 3.2: Two Routes: Pool and Plain Service (6 min)
```yaml
# file: lab/work/sq-assist-route.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: assist
  namespace: assist
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: http}
  hostnames: ["assist.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /v1}
    backendRefs:
    - {group: inference.networking.k8s.io, kind: InferencePool, name: assist}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: assist-plain                  # the same model servers through an ordinary Service, for comparison
  namespace: assist
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: http}
  hostnames: ["assist-plain.copperline.test"]
  rules:
  - backendRefs:
    - {name: assist-plain, port: 8000}
```
```bash
# host, lab/
kubectl apply -f work/sq-assist-route.yaml
kubectl -n edge rollout status deploy/copperline-nginx
st httproute assist -n assist; st inferencepool assist -n assist
ask copperline/assist-8b "When is the next 14 bus from Union Station?"
ask trip-planner "Plan a trip from the airport to the stadium"
ASK_HOST=assist-plain.copperline.test ask copperline/assist-8b "When is the next 14 bus?"
nconf http.conf | grep -E 'inference|proxy_pass'
```
`ask MODEL "PROMPT"` sends an OpenAI-style completion request to host port 8101 and prints the pod that answered, the model, and the text. If the first answer is empty, the data plane was still loading: ask again.

<details>
<summary>The route has a condition <code>EndpointPickerTLSVerificationSkipped=True</code>. What does it tell you, and what does NGF's generated config do differently for the pool?</summary>

NGINX talks to the EPP over TLS (`inference_epp_ssl_name assist-epp.assist.svc.cluster.local`), but with no BackendTLSPolicy for the EPP Service, NGF doesn't verify the EPP's certificate, and says so on the route. In production, give the EPP a certificate from a CA you trust and add a BackendTLSPolicy. The pool's location has `inference_epp on`, the EPP's address, `inference_failopen` naming an upstream of all pool pods (for fail-open), and `proxy_pass http://$inference_endpoint`: the pod address the EPP returned for this request. The plain route is an ordinary `proxy_pass` to an upstream of pod IPs.
</details>

### Activity 3.3: Prefix Affinity (7 min)
A long system prompt, shared by every question (about 3 KB), sent eight times through each route:
```bash
# host, lab/
PRE=$(python3 -c "print('You are Copperline Assist, the trip planner for Copperline Transit. ' + 'Rules: answer with routes, times and stops only. ' * 60)")
echo "== pool:";  for i in $(seq 8); do ask copperline/assist-8b "$PRE Question $i: next bus to the airport?" | awk '{print $1}'; done | sort | uniq -c
echo "== plain:"; for i in $(seq 8); do ASK_HOST=assist-plain.copperline.test ask copperline/assist-8b "$PRE Question $i: next bus?" | awk '{print $1}'; done | sort | uniq -c
PRE2=$(python3 -c "print('Lost and found desk instructions for Copperline staff. ' * 70)")
echo "== pool, another prefix:"; for i in $(seq 8); do ask copperline/assist-8b "$PRE2 Item $i: a red umbrella" | awk '{print $1}'; done | sort | uniq -c
```
<details>
<summary>The pool sent all eight to one pod, and the second prompt family to a different pod; the plain Service spread them. Which is better, and when isn't it?</summary>

For a real model server, the pool's choice is better: after the first request, the pod has the shared prefix in its KV cache and only processes the new question. The plain Service makes each pod process the 3 KB prefix from scratch. The EPP also spreads *different* prefixes across pods, so the cache is used without piling everything on one pod. It isn't better if one prefix is so popular that its pod saturates: then queue depth and KV-cache use must outweigh affinity. That's why the EPP scores several signals, not just the prefix.
</details>

```bash
# host, lab/
curl -s -i -H 'Host: assist.copperline.test' -H 'Content-Type: application/json' \
  -d '{"model":"no-such-model","prompt":"hi","max_tokens":5}' http://127.0.0.1:8101/v1/completions | head -1
```
**Expected:** `404`, with no `X-Inference-Pod`: the EPP read the request body, found no pod serving that model or adapter, and the request never reached a model server.

### Activity 3.4: The Endpoint Picker Goes Away (6 min)
```bash
# host, lab/
kubectl -n assist scale deploy assist-epp --replicas=0
until [ -z "$(kubectl -n assist get pods -o name | grep epp)" ]; do sleep 2; done
for i in $(seq 8); do ask copperline/assist-8b "$PRE Question $i: next bus?" | awk '{print $1}'; done | sort | uniq -c
glogs 20 | grep inference | tail -2
kubectl -n assist scale deploy assist-epp --replicas=1; kubectl -n assist rollout status deploy assist-epp
```
Wait for the EPP pod to be **gone** before testing: while it's still terminating, it keeps answering.

<details>
<summary>Every request still got <code>200</code>, spread across pods, and the log says <code>fail-open to 'assist_assist-pool-svc_8000'</code>. What would <code>FailClose</code> have done, and which would you choose for Copperline's assistant?</summary>

`FailClose` refuses requests while the EPP is unavailable (a `5xx` for every request). With `FailOpen`, users still get answers, just without smart placement: slower, with no cache reuse and no adapter awareness. For a trip-planning assistant, an answer from any pod beats no answer, so `FailOpen`. `FailClose` fits when a wrong pod is worse than no answer: for example, when only some pods are allowed to serve some adapters or tenants, and the EPP is what enforces that. Either way, run more than one EPP replica.
</details>

### Cleanup
```bash
# host, lab/
helm -n assist uninstall assist
kubectl delete -f work/sq-assist-route.yaml
./lab.sh assist down
```
`./lab.sh assist down` removes the `assist` namespace and turns NGF's Inference Extension support off again. The CRDs stay. Re-apply your sprint lab with `kubectl apply -f work/sprint/` after a `./lab.sh reset`.

---

## 4. Side Quest Quiz (5 Minutes)
With the quiz server from Day 3 running: 👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=9&day=3&pool=enterprise**

## 5. Takeaways
* An **InferencePool** is a Service-like group of model server pods plus an endpoint picker. An HTTPRoute sends traffic to it as a normal `backendRef`.
* NGF asks the EPP for each request (native `inference_epp` directives), then proxies to the pod it chose. The EPP looks at prefixes, queues, KV cache and adapters, which NGINX's load balancers can't see.
* Shared prompt prefixes go to the same pod, unknown models are refused before they reach a model server, and `FailOpen` keeps answering without the EPP.
* NIC has no equivalent. This is Gateway API territory, and Gateway Fabric's.
