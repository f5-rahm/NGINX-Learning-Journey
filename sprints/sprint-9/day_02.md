# Sprint 9 &bull; Day 2: Routes, Teams and Certificates: HTTPRoute vs VirtualServer
**Day:** 2 of 3  
**Estimated Time:** 100 Minutes (20 concepts, 5 setup, 65 activities, 10 quiz)  
**Theme:** Sprint 8's VirtualServer gave Copperline canaries, redirects and a delegated `/fares` path, all in NIC's own dialect. Today you write the same things in **Gateway API's** standard vocabulary on NGF, and the NIC version next to it. Most of it maps cleanly. Two things don't: **ownership** (Gateway API decides by namespace, NIC delegated by path), and a few matching details that change behavior. New today: a certificate that stays in the security team's namespace, a team bringing its own hostname and certificate (ListenerSet), and gRPC.

---

## 1. Concepts to Understand (20 Minutes)

### 1.1 Matching: What Goes Where
An HTTPRoute has `hostnames` and a list of `rules`. Each rule has `matches`, optional `filters`, and `backendRefs`.

| | HTTPRoute (Gateway API) | VirtualServer (NIC) |
| :--- | :--- | :--- |
| Path | `PathPrefix` (by path element), `Exact`, `RegularExpression` | `path: /x` (NGINX prefix, by character), `=/x`, `~regex` |
| Header | `headers: [{name, value}]`, `type: Exact` (default) or `RegularExpression` | `conditions: [{header, value}]` |
| Cookie | No cookie match. Match the `Cookie` header with a regular expression. | `conditions: [{cookie, value}]` |
| Query parameter, method | `queryParams`, `method` | `conditions: [{argument}]`, `{variable: $request_method}` |
| AND / OR | Conditions inside one match are ANDed; several `matches` in one rule are ORed | Conditions in one `matches` entry are ANDed; entries are tried in order |
| Which rule wins | **Most specific**, across *all* routes on the host: `Exact` path, then longest prefix, then method, then the most header matches, then the most query matches. On a tie, the **oldest route**, then alphabetical order. | NGINX `location` rules pick the route; inside a route, the **first** `matches` entry that matches |
| Value comparison | Exact header values are **case-sensitive** | NIC's maps compare **case-insensitively** |
| Weights | `backendRefs[].weight` (relative numbers) | `splits[].weight` (must add up to 100) |

### 1.2 Filters vs Actions
| Need | Gateway API (standard) | NIC VirtualServer |
| :--- | :--- | :--- |
| Redirect (scheme, host, port, path, code) | `RequestRedirect` filter | `action.redirect`, `tls.redirect` |
| Rewrite the path or Host | `URLRewrite` filter | `action.proxy.rewritePath`, `requestHeaders` |
| Add, set or remove request headers | `RequestHeaderModifier` | `action.proxy.requestHeaders` |
| Add, set or remove response headers | `ResponseHeaderModifier` | `action.proxy.responseHeaders` |
| Copy traffic to a second backend | `RequestMirror` | No field (snippets) |
| Anything the implementation adds | `ExtensionRef` to an implementation's filter: NGF has `AuthenticationFilter` and `SnippetsFilter` (Day 3) | Policies and snippets |

### 1.3 Who May Use What: Namespaces Instead of Paths
NIC delegated by **path**: the VirtualServer owner wrote `path: /fares` → `route: fares/fares`. The fares team's VirtualServerRoute could only contain paths under `/fares`. Anything else made it invalid, and the host stayed the VirtualServer owner's.

Gateway API controls access with namespaces, at three points:

| Control | Written by | Lives in | Says |
| :--- | :--- | :--- | :--- |
| `allowedRoutes` on a listener | Platform team | The Gateway | Which **namespaces** may attach routes to this listener (`Same` by default, `All`, or a label `Selector`) |
| `allowedListeners` on the Gateway | Platform team | The Gateway | Which namespaces may add their own listeners to it through a **ListenerSet** (default: none) |
| **ReferenceGrant** | The owner of the referenced object | The **referenced** object's namespace | "Gateways in `edge` may use my Secret `copperline-tls`", "HTTPRoutes in `transit` may use my Services" |

What none of them can say: **which paths or hostnames a namespace may claim**. A route from an allowed namespace can use any hostname that matches the listener and any path on it. Precedence (1.1) then decides, **across namespaces**. A more specific path from another team wins, and an identical path goes to the older route. Both routes report `Accepted`. To keep teams apart, give them separate listeners or hostnames (a ListenerSet each), or add your own admission rules.

### 1.4 TLS on the Gateway
* A listener with `protocol: HTTPS` and `tls.mode: Terminate` names its certificates in `certificateRefs`. Several HTTPS listeners can share port 443, chosen by SNI and hostname.
* The Secret may be in **another namespace**, if that namespace has a ReferenceGrant for it. The security team keeps the key in their namespace, and nobody copies it. A NIC VirtualServer's `tls.secret` **must be in the VirtualServer's own namespace**, so with NIC the key is copied to every namespace that uses it.
* **HTTP → HTTPS** is a route with a `RequestRedirect` filter attached only to the HTTP listener (`sectionName: http`); the real routes attach to the HTTPS listener. NIC did it with one `tls.redirect` flag.
* A listener whose certificate can't be used is `Programmed=False`, and NGF refuses TLS handshakes on it. The rest of the Gateway keeps working.

### 1.5 gRPC
| | GRPCRoute (Gateway API) | NIC VirtualServer |
| :--- | :--- | :--- |
| Resource | Its own kind, `GRPCRoute`, matching on gRPC **service and method** and on metadata (headers) | A VirtualServer whose upstreams have `type: grpc`, routed by path (`/package.Service/Method`) |
| HTTP/2 | On by default on NGF's listeners | Off by default: the `http2` ConfigMap key, or `spec.http2` per VirtualServer (this lab turns it on globally) |
| Backend Service | Usually marked `appProtocol: kubernetes.io/h2c` | The upstream's `type: grpc` |

<details>
<summary>The fares team needs <code>/fares</code> on <code>transit.copperline.test</code>. Under Gateway API, what must the platform team allow, and what can't they stop the fares team from doing?</summary>

They must allow the `fares` namespace on the HTTPS listener (`allowedRoutes`). Once it's allowed, the fares team can attach routes for **any path** on any host under the listener's hostname: `/fares`, but also `/dispatch/console` (more specific than transit's `/dispatch`, so it wins), or a copy of `/arrivals` (which loses to the older transit route, silently). NIC's VirtualServerRoute couldn't step outside the delegated `/fares`. Gateway API has no per-path delegation in the standard channel. The usual answer is one listener (hostname) per team, or a policy engine that checks routes when they're created.
</details>

---

## 2. Lab Setup (5 Minutes)

```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-9/lab
./lab.sh reset            # removes Day 1's Gateway, routes and Ingress; restores apps and both controllers
source helpers.sh
```
If the cluster is gone (`./lab.sh check` says so), run `./lab.sh up` instead: it installs Gateway Fabric too. Today's requests use HTTPS: `g`/`gh`/`gc` go to NGF on 8102, `i`/`ih`/`ic` to NIC on 8104, `gs HOST PATH` reaches any host name on NGF's 8102, and `grpc gw|nic` runs `grpcurl` in a container. Comments at the top of each block say where it runs (`# host, lab/` = this directory, helpers loaded); `# file: lab/work/NAME.yaml` is a file you create.

---

## 3. Hands-on Guided Discovery Activities (65 Minutes)

### Activity 3.1: A Gateway That Chooses Its Tenants (10 min)
The platform team's Gateway: an HTTP listener only the transit team may use (for the redirect), and an HTTPS listener for transit and fares, with the security team's certificate from namespace `certs`. `kubernetes.io/metadata.name` is a label Kubernetes puts on every namespace (its own name), so the selector needs no labels of your own.
```yaml
# file: lab/work/day2-gateway.yaml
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
          - {key: kubernetes.io/metadata.name, operator: In, values: [transit]}
  - name: https
    protocol: HTTPS
    port: 443
    hostname: "*.copperline.test"
    tls:
      mode: Terminate
      certificateRefs:
      - {kind: Secret, name: copperline-tls, namespace: certs}
    allowedRoutes:
      namespaces:
        from: Selector
        selector:
          matchExpressions:
          - {key: kubernetes.io/metadata.name, operator: In, values: [transit, fares]}
```
And the transit team's first route, attached to the HTTPS listener only:
```yaml
# file: lab/work/day2-transit.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: transit
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: https}
  hostnames: ["transit.copperline.test"]
  rules:
  - backendRefs:
    - {name: web, port: 80}
  - matches:
    - path: {type: PathPrefix, value: /dispatch}
    backendRefs:
    - {name: dispatch, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/day2-gateway.yaml -f work/day2-transit.yaml
kubectl -n edge rollout status deploy/copperline-nginx
st gateway copperline -n edge
st httproute transit -n transit
gc /; echo "curl exit code: $?"
```
<details>
<summary>The Gateway is <code>Accepted=True</code> with reason <code>ListenersNotValid</code>, and HTTPS fails (curl exit 35, a TLS error). What is the listener's problem, and who has to fix it?</summary>

`[listener https]` shows `RefNotPermitted: Certificate ref to secret certs/copperline-tls not permitted by any ReferenceGrant`. A Gateway in `edge` may not read a Secret in `certs` until the owner of `certs` says so. NGF still opens port 443, but answers every handshake with a TLS alert (`ssl_reject_handshake on` in its default server), hence exit 35. The security team must fix it, in their namespace: the platform team can't grant itself access. The route reports `Accepted=False InvalidListener` only because the listener it asked for is invalid.
</details>

The security team's answer, in their namespace:
```yaml
# file: lab/work/day2-referencegrant.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: edge-gateway-reads-copperline-tls
  namespace: certs                     # lives with the Secret, written by its owner
spec:
  from:
  - {group: gateway.networking.k8s.io, kind: Gateway, namespace: edge}
  to:
  - {group: "", kind: Secret, name: copperline-tls}   # this one Secret, not every Secret in certs
```
```bash
# host, lab/
kubectl apply -f work/day2-referencegrant.yaml
st gateway copperline -n edge | grep -A1 'listener https'
st httproute transit -n transit
gh / | head -2
nconf | sed -n '/secrets/,/stream/p'
```
**Expected:** `HTTP/2 200`: NGF's listeners speak HTTP/2 without being asked. The data plane now holds `secrets/ssl_keypair_certs_copperline-tls.pem`, named after the namespace and Secret it came from.

Now NIC, given the same Secret where it lives:
```yaml
# file: lab/work/day2-nic-vs.yaml
apiVersion: k8s.nginx.org/v1
kind: VirtualServer
metadata:
  name: transit
  namespace: transit
spec:
  ingressClassName: nginx
  host: transit.copperline.test
  tls:
    secret: certs/copperline-tls
    redirect: {enable: true}
  upstreams:
  - {name: web, service: web, port: 80}
  routes:
  - path: /
    action: {pass: web}
```
```bash
# host, lab/
kubectl apply -f work/day2-nic-vs.yaml
kubectl -n transit get vs transit
kubectl -n transit describe vs transit | sed -n '/Events/,$p'
```
**Expected:** `Invalid`: `spec.tls.secret` must be a plain name in the VirtualServer's namespace. With NIC, the transit team needs its **own copy** of the key:
```bash
# host, lab/
kubectl -n transit create secret tls copperline-tls --cert=certs/copperline.crt --key=certs/copperline.key
sed -i 's#secret: certs/copperline-tls#secret: copperline-tls#' work/day2-nic-vs.yaml
kubectl apply -f work/day2-nic-vs.yaml; kubectl -n transit get vs transit
ic /
```

### Activity 3.2: HTTP to HTTPS (5 min)
NIC already redirects (`tls.redirect`). On NGF, the redirect is a route of its own on the HTTP listener:
```yaml
# file: lab/work/day2-redirect.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: to-https
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: http}   # the HTTP listener only
  hostnames: ["transit.copperline.test"]
  rules:
  - filters:
    - type: RequestRedirect
      requestRedirect:
        scheme: https
        statusCode: 301
```
```bash
# host, lab/
kubectl apply -f work/day2-redirect.yaml
ghttp transit.copperline.test '/x?y=1' | grep -iE '^(HTTP|location)'
ihttp transit.copperline.test '/x?y=1' | grep -iE '^(HTTP|location)'
```
Both send `https://transit.copperline.test/x?y=1`: the standard HTTPS port. In this lab HTTPS is on host port 8102, so a browser following it would fail. On NGF, add `port: 8102` under `requestRedirect` (any position, indented like `scheme`: YAML keys have no order), apply, and look again:
```bash
# host, lab/
kubectl apply -f work/day2-redirect.yaml
ghttp transit.copperline.test '/x?y=1' | grep -iE '^location'
```
<details>
<summary>Why couldn't you put the redirect rule in the <code>transit</code> route itself?</summary>

The `transit` route attaches to the HTTPS listener (`sectionName: https`). A redirect rule there would redirect HTTPS requests to HTTPS: a loop. Without a `sectionName`, a route attaches to **every** listener that allows it, so the same rules would serve plain HTTP too. Splitting by `sectionName` gives "HTTP only redirects, HTTPS serves". NIC hides that split behind `tls.redirect`. Its `redirect` has a `code` and a `basedOn`, but no port: NIC can't send this lab's clients to 8102.
</details>

### Activity 3.3: The Canary, Both Ways (12 min)
The Sprint 8 canary: testers by header or cookie to v2, everyone else 10% to v2. On NGF, a route of its own:
```yaml
# file: lab/work/day2-arrivals.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: arrivals
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: https}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:                                   # two matches in one rule: either one (OR)
    - path: {type: PathPrefix, value: /arrivals}
      headers:
      - {name: X-Canary, value: always}
    - path: {type: PathPrefix, value: /arrivals}
      headers:
      - {name: Cookie, type: RegularExpression, value: '(^|;\s*)canary=always(;|$)'}
    backendRefs:
    - {name: arrivals-v2, port: 80}
  - matches:
    - path: {type: PathPrefix, value: /arrivals}
    backendRefs:
    - {name: arrivals, port: 80, weight: 90}
    - {name: arrivals-v2, port: 80, weight: 10}
```
For NIC, replace `lab/work/day2-nic-vs.yaml` with the Sprint 8 shape:
```yaml
# file: lab/work/day2-nic-vs.yaml
apiVersion: k8s.nginx.org/v1
kind: VirtualServer
metadata:
  name: transit
  namespace: transit
spec:
  ingressClassName: nginx
  host: transit.copperline.test
  tls:
    secret: copperline-tls
    redirect: {enable: true}
  upstreams:
  - {name: web, service: web, port: 80}
  - {name: arrivals-v1, service: arrivals, port: 80}
  - {name: arrivals-v2, service: arrivals-v2, port: 80}
  routes:
  - path: /
    action: {pass: web}
  - path: /arrivals
    matches:
    - conditions: [{header: X-Canary, value: always}]
      action: {pass: arrivals-v2}
    - conditions: [{cookie: canary, value: always}]
      action: {pass: arrivals-v2}
    splits:
    - {weight: 90, action: {pass: arrivals-v1}}
    - {weight: 10, action: {pass: arrivals-v2}}
```
```bash
# host, lab/
kubectl apply -f work/day2-arrivals.yaml -f work/day2-nic-vs.yaml
st httproute arrivals -n transit; kubectl -n transit get vs transit
for via in gw nic; do
  echo "== $via"
  echo "X-Canary: always   $(who $via 5 /arrivals -H 'X-Canary: always' | awk '{c[$3]+=$1} END {for (k in c) printf "%s=%d ", k, c[k]}')"
  echo "X-Canary: ALWAYS   $(who $via 5 /arrivals -H 'X-Canary: ALWAYS' | awk '{c[$3]+=$1} END {for (k in c) printf "%s=%d ", k, c[k]}')"
  echo "cookie canary=always   $(who $via 5 /arrivals -b 'lang=en; canary=always' | awk '{c[$3]+=$1} END {for (k in c) printf "%s=%d ", k, c[k]}')"
  echo "cookie canary=Always   $(who $via 5 /arrivals -b 'canary=Always' | awk '{c[$3]+=$1} END {for (k in c) printf "%s=%d ", k, c[k]}')"
  echo "no header, 100 requests   $(who $via 100 /arrivals | awk '{c[$3]+=$1} END {for (k in c) printf "%s=%d ", k, c[k]}')"
done
```
<details>
<summary>Both send <code>always</code> to v2 and split the rest about 90/10. Where do they disagree, and which behavior would you rather have in production?</summary>

`ALWAYS` and `canary=Always`: NIC sends them to v2 (its `map`s compare case-insensitively), NGF doesn't (Gateway API exact header matches are case-sensitive, and the cookie regex is too unless you write `(?i)`). Neither is wrong, but a migration from NIC to NGF changes who lands on the canary if clients aren't consistent about case. Write the match for the values clients really send, or make the regex case-insensitive on purpose.
</details>

```bash
# host, lab/
nconf http.conf | grep -vE '^\s*$|proxy_set_header' | sed -n '/location \/arrivals\//,/^    }/p'
nconf matches.json | jq .
nconf http.conf | grep -A3 split_clients
iconf vs_transit_transit.conf | grep -E '^map|split_clients' 
```
<details>
<summary>NIC builds its header and cookie decisions from <code>map</code> blocks. How does NGF decide which rule a request matches?</summary>

With **njs**: `location /arrivals/` runs `js_content httpmatches.redirect`, which reads the rules in `matches.json` (header name, match type, value, target) and redirects internally to `/_ngf-internal-rule…` locations, one per backend group. The weights become a `split_clients $request_id` block, the same per-request (not sticky) split that NIC's `splits` produce. NGF only uses njs when a path has header, query or method conditions. A rule with just a path is a plain `location`.
</details>

### Activity 3.4: The Fares Team on a Shared Host (10 min)
The fares team adds `/fares` from their namespace, attached to the HTTPS listener (`fares` is allowed there):
```yaml
# file: lab/work/day2-fares.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: fares
  namespace: fares
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: https}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /fares}
    backendRefs:
    - {name: fares, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/day2-fares.yaml
st httproute fares -n fares; who gw 1 /fares
```
Now the fares team overreaches, from the same allowed namespace:
```yaml
# file: lab/work/day2-overreach.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: overreach
  namespace: fares
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: https}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /dispatch/console}   # more specific than transit's /dispatch
    - path: {type: PathPrefix, value: /arrivals}           # exactly the same as transit's /arrivals
    backendRefs:
    - {name: fares, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/day2-overreach.yaml
st httproute overreach -n fares; st httproute arrivals -n transit
for p in /dispatch /dispatch/console /arrivals; do echo "$p → $(who gw 1 $p -H 'X-Canary: no' | awk '{print $2}')"; done
```
<details>
<summary>Every route is <code>Accepted=True</code>. Who serves each path, and why?</summary>

`/dispatch` → dispatch, `/dispatch/console` → **fares**, `/arrivals` → arrivals. Gateway API merges all routes for a hostname and picks the **most specific** match, whatever namespace it came from. `/dispatch/console` is a longer prefix than `/dispatch`, so the fares team's rule wins. For `/arrivals` the matches are identical, and the **oldest** route (transit's) wins. The loser isn't told: no condition, no event. The platform team allowed the namespace, and that's all a listener can control.
</details>

Do the same with NIC. The VirtualServer delegates only `/fares`, and the fares team's VirtualServerRoute tries to add `/dispatch/console`:
```yaml
# file: lab/work/day2-nic-vsr.yaml
apiVersion: k8s.nginx.org/v1
kind: VirtualServerRoute
metadata:
  name: fares
  namespace: fares
spec:
  ingressClassName: nginx
  host: transit.copperline.test
  upstreams:
  - {name: fares, service: fares, port: 80}
  subroutes:
  - path: /fares
    action: {pass: fares}
  - path: /dispatch/console
    action: {pass: fares}
```
In `lab/work/day2-nic-vs.yaml`, delegate `/fares`: under `routes:`, before `- path: /arrivals`, add:
```yaml
# file: lab/work/day2-nic-vs.yaml, in spec.routes
  - path: /fares
    route: fares/fares
```
```bash
# host, lab/
kubectl apply -f work/day2-nic-vs.yaml -f work/day2-nic-vsr.yaml
kubectl -n fares get vsr fares; kubectl -n transit get vs transit -o jsonpath='{.status.message}{"\n"}'
for p in /fares /dispatch/console; do echo "$p → NIC: $(who nic 1 $p | awk '{print $2}')"; done
```
<details>
<summary>What did NIC do with the overreaching route, and who found out?</summary>

The VirtualServer reports `Warning`: `VirtualServerRoute fares/fares is invalid: spec.subroutes[1].path: Invalid value: "/dispatch/console": must start with '/fares'`. NIC ignores the **whole** VirtualServerRoute (even its valid `/fares`, which now falls through to `web`), and both the VirtualServer owner and the fares team can see why. NIC limits each team by path, at the cost of being a NIC-only resource. Gateway API limits teams by namespace and says nothing when one team takes another's path.
</details>

Remove the overreach, and make the NIC route valid again:
```bash
# host, lab/
kubectl delete -f work/day2-overreach.yaml
sed -i '/dispatch\/console/,+1d' work/day2-nic-vsr.yaml
kubectl apply -f work/day2-nic-vsr.yaml; kubectl -n fares get vsr fares
```

### Activity 3.5: A Team's Own Listener: ListenerSet (8 min)
The fares team also wants `fares.copperline.test`, with **their own** certificate, managed from their namespace, without asking the platform team to edit the Gateway every time. Their Secret, and a ListenerSet plus route:
```bash
# host, lab/
kubectl -n fares create secret tls fares-tls --cert=certs/fares.crt --key=certs/fares.key
```
```yaml
# file: lab/work/day2-listenerset.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: ListenerSet
metadata:
  name: fares
  namespace: fares
spec:
  parentRef: {group: gateway.networking.k8s.io, kind: Gateway, name: copperline, namespace: edge}
  listeners:
  - name: fares-https
    protocol: HTTPS
    port: 443
    hostname: fares.copperline.test
    tls:
      mode: Terminate
      certificateRefs:
      - {kind: Secret, name: fares-tls}     # same namespace as the ListenerSet: no ReferenceGrant needed
    allowedRoutes:
      namespaces: {from: Same}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: fares-site
  namespace: fares
spec:
  parentRefs:
  - {group: gateway.networking.k8s.io, kind: ListenerSet, name: fares}   # attaches to the ListenerSet, not the Gateway
  hostnames: ["fares.copperline.test"]
  rules:
  - backendRefs:
    - {name: fares, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/day2-listenerset.yaml
st listenerset fares -n fares
```
**Expected:** `NotAllowed`: a Gateway accepts no ListenerSets until its owner says which namespaces may add them. In `lab/work/day2-gateway.yaml`, add under `spec:` (before `listeners:`):
```yaml
# file: lab/work/day2-gateway.yaml, in spec (same indentation as listeners)
  allowedListeners:
    namespaces:
      from: Selector
      selector:
        matchExpressions:
        - {key: kubernetes.io/metadata.name, operator: In, values: [fares]}
```
```bash
# host, lab/
kubectl apply -f work/day2-gateway.yaml
st listenerset fares -n fares; st httproute fares-site -n fares
gs fares.copperline.test / | jq -r .app
for h in fares transit; do echo | openssl s_client -connect 127.0.0.1:8102 -servername $h.copperline.test 2>/dev/null | openssl x509 -noout -subject; done
kubectl -n edge get pods
```
<details>
<summary>The listener reports <code>OverlappingTLSConfig=True</code>, yet both certificates are served correctly and the data plane pod wasn't replaced. What does the condition warn about, and why no rollout?</summary>

`fares.copperline.test` is also covered by the Gateway's own `*.copperline.test` listener on the same port. NGF picks the most specific hostname (the fares listener) by SNI, so it works. The condition flags that two certificates could answer for that name, and that clients reusing an HTTP/2 connection across hostnames could end up on the other listener. No rollout, because port 443 already existed: only a new **port** changes the data plane's pod template (Day 1). This is the closest thing to per-team ownership that Gateway API has: a team owns a hostname, its certificate and its routes, and the platform team only decides who may create ListenerSets.
</details>

### Activity 3.6: A Backend in Another Namespace (5 min)
Day 1's broken route referenced `fares/fares` from a transit route. The fares team can allow that explicitly. Make a transit route that sends `/fares-preview` to the fares Service:
```yaml
# file: lab/work/day2-preview.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: fares-preview
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: https}
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /fares-preview}
    backendRefs:
    - {name: fares, namespace: fares, port: 80}
```
```bash
# host, lab/
kubectl apply -f work/day2-preview.yaml
st httproute fares-preview -n transit; gc /fares-preview
```
**Expected:** `RefNotPermitted`, `500`. The fares team's grant, in their namespace:
```yaml
# file: lab/work/day2-preview-grant.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: transit-routes-may-use-fares
  namespace: fares
spec:
  from:
  - {group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: transit}
  to:
  - {group: "", kind: Service, name: fares}
```
```bash
# host, lab/
kubectl apply -f work/day2-preview-grant.yaml
st httproute fares-preview -n transit; who gw 1 /fares-preview
```
NIC can only do this through a VirtualServerRoute that the fares team writes. A transit VirtualServer can't name a Service in another namespace.

### Activity 3.7: gRPC: the Vehicle Tracker (15 min)
The tracker serves `copperline.tracker.v1.Tracker` with two methods: `Locate` (one answer) and `Follow` (a stream of positions). It also has gRPC server reflection, which lets `grpcurl` discover the methods without the `.proto` file.
```yaml
# file: lab/work/day2-tracker.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata:
  name: tracker
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: https}
  hostnames: ["tracker.copperline.test"]
  rules:
  - backendRefs:
    - {name: tracker, port: 50051}
```
```bash
# host, lab/
kubectl apply -f work/day2-tracker.yaml
st grpcroute tracker -n transit
grpc gw list
grpc gw -d '{"vehicle":"bus-42"}' copperline.tracker.v1.Tracker/Locate
grpc gw -d '{"vehicle":"bus-7","updates":3}' copperline.tracker.v1.Tracker/Follow | jq -c '{vehicle, lat, pod}'
nconf http.conf | grep -vE '^\s*$|_set_header' | sed -n '/server_name tracker/,/^}/p'
```
**Expected:** `grpc_pass grpc://transit_tracker_50051` on one `location /`. The stream sends three positions, a second apart, from one pod.

Now a canary for the tracker: calls with metadata `x-canary: always` go to v2. Replace `lab/work/day2-tracker.yaml` with this version, which adds a header rule **before** the existing one:
```yaml
# file: lab/work/day2-tracker.yaml (whole file)
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata:
  name: tracker
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge, sectionName: https}
  hostnames: ["tracker.copperline.test"]
  rules:
  - matches:                               # new: the canary rule
    - headers:
      - {name: x-canary, value: always}
    backendRefs:
    - {name: tracker-v2, port: 50051}
  - backendRefs:                           # unchanged: everyone else
    - {name: tracker, port: 50051}
```
```bash
# host, lab/
kubectl apply -f work/day2-tracker.yaml
grpc gw -H 'x-canary: always' -d '{}' copperline.tracker.v1.Tracker/Locate | jq -r .version
grpc gw list
```
Both calls hang for 10 seconds and fail with `DeadlineExceeded`. Now the same calls with the service definition from `lab/tracker/tracker.proto` instead of reflection (`grpcp`):
```bash
# host, lab/
grpcp gw -d '{}' copperline.tracker.v1.Tracker/Locate | jq -r .version
grpcp gw -H 'x-canary: always' -d '{}' copperline.tracker.v1.Tracker/Locate | jq -r .version
grpcp gw -d '{"updates":2}' copperline.tracker.v1.Tracker/Follow | jq -r .version
nconf http.conf | grep -vE '^\s*$|_set_header' | sed -n '/server_name tracker/,/^}/p'
```
<details>
<summary><code>Locate</code> and <code>Follow</code> work (v1, and v2 with the header). Only reflection broke, and only after the header rule was added. What's different about the reflection call, and about the configuration now?</summary>

Reflection (`ServerReflectionInfo`) is a **bidirectional stream**: the client keeps sending requests on the same call. `Locate` sends one message, and `Follow` sends one and receives many. Once a header rule exists, NGF's `location /` no longer passes the call straight to `grpc_pass`. It runs the njs matcher (`js_content httpmatches.redirect`) and redirects internally to `/_ngf-internal-…` locations. Calls whose request body is a stream of messages hang at that redirect, and the client times out. Rules with only weights or only method matches don't go through njs, and reflection works. In NGF 2.9.2, **client-streaming and bidirectional RPCs don't work on GRPCRoute rules with header matches**. Keep header-routed gRPC to unary and server-streaming methods, or route streaming methods with a method match.
</details>

The same tracker and canary on NIC:
```yaml
# file: lab/work/day2-nic-tracker.yaml
apiVersion: k8s.nginx.org/v1
kind: VirtualServer
metadata:
  name: tracker
  namespace: transit
spec:
  ingressClassName: nginx
  host: tracker.copperline.test
  tls:
    secret: copperline-tls                  # NIC's copy, in this namespace (Activity 3.1)
  upstreams:
  - {name: v1, service: tracker, port: 50051, type: grpc}
  - {name: v2, service: tracker-v2, port: 50051, type: grpc}
  routes:
  - path: /
    matches:
    - conditions: [{header: x-canary, value: always}]
      action: {pass: v2}
    action: {pass: v1}
```
```bash
# host, lab/
kubectl apply -f work/day2-nic-tracker.yaml; kubectl -n transit get vs tracker
grpc nic list
grpc nic -d '{}' copperline.tracker.v1.Tracker/Locate | jq -r .version
grpc nic -H 'x-canary: ALWAYS' -d '{}' copperline.tracker.v1.Tracker/Locate | jq -r .version
iconf vs_transit_tracker.conf | grep -E '^map|grpc_pass|location'
```
NIC: reflection works with the header match (its decision is a `map` and an internal location chosen before the body is read), and `ALWAYS` goes to v2 (case-insensitive again). It works here because this lab turned HTTP/2 on for NIC (`nic-values.yaml`). Without that, the VirtualServer is `Warning` with "gRPC requires enabled HTTP/2", and TLS fails with "no application protocol".

---

## 4. Day 2 Concept Examination (10-Question Randomized Quiz)

```bash
# host, any directory (a second terminal)
cd /srv/nginx-journey && python3 -m http.server 8090
```
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=9&day=2**

## 5. Takeaways
* HTTPRoute covers the routing Copperline needed with standard fields: path, header and regex matches, weights, redirects, rewrites, header changes. There's no cookie match (use a `Cookie` regex), and exact header values are case-sensitive, unlike NIC's maps.
* Precedence is **most specific wins, across every route and namespace on a host**, then oldest. A losing route isn't told.
* Ownership is by namespace: `allowedRoutes` and `allowedListeners` on the Gateway, ReferenceGrants written by the owner of the target. No standard way to restrict paths per team; NIC's VS → VSR delegation could. ListenerSets give teams their own hostnames and certificates.
* Certificates can stay where the security team keeps them (ReferenceGrant). NIC needs a copy in each namespace.
* HTTP → HTTPS is a route on the HTTP listener. Gateway API can set the redirect port; NIC's `tls.redirect` can't.
* GRPCRoute matches services, methods and metadata, with HTTP/2 on by default. In NGF 2.9.2, header-matched gRPC rules break client-streaming and bidirectional calls (reflection included); NIC's map-based matching doesn't.
