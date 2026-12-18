# Sprint 9 &bull; Day 1: Gateway API and NGINX Gateway Fabric, Next to the Controller You Know
**Day:** 1 of 3  
**Estimated Time:** 95 Minutes (20 concepts, 10 setup, 55 activities, 10 quiz)  
**Theme:** In Sprint 8 you made F5 NGINX Ingress Controller (NIC) do everything Copperline needed. It took one standard object that says almost nothing (Ingress), a pile of `nginx.org/*` strings, and NIC's own VirtualServer resources. **Gateway API** is Kubernetes' answer to that: a standard, typed, role-split API for the same job. **NGINX Gateway Fabric** (NGF) is F5's implementation of it. Today you install NGF **next to** NIC in one cluster, on the same apps, and compare them: the objects, the architecture, the NGINX each one writes, and how each tells you something is wrong.

> **Two F5 controllers, one cluster.** Both run all sprint: NIC 5.8.0 (from Sprint 8, `nginx.org/*`, `k8s.nginx.org`) on host ports **8103/8104**, and NGF 2.9.2 (`gateway.networking.k8s.io` + `gateway.nginx.org`) on **8101/8102**. This sprint compares them with each other, not with BIG-IP.

---

## 1. Concepts to Understand (20 Minutes)

### 1.1 What Sprint 8 Ran Into
Every limit you hit in Sprint 8 came from the **Ingress** object:

| What Copperline needed | How NIC had to express it | The problem |
| :--- | :--- | :--- |
| Host, path, TLS | Ingress fields | Fine, but that's all Ingress can say |
| Regex paths, rewrites, rate limits, timeouts | `nginx.org/*` annotations | Strings: not validated by Kubernetes, different on every controller (the Ingress-NGINX migration drill) |
| Canaries, header matches, delegation, policies | `VirtualServer`, `VirtualServerRoute`, `Policy` (`k8s.nginx.org`) | Typed and validated, but they belong to NIC only. No other controller reads them. |
| Platform team owns the host and certificate, app teams own paths | VirtualServer → VirtualServerRoute delegation | Only in NIC's own resources. Ingress itself has no idea of ownership. |

**Gateway API** puts most of that into **standard, typed resources** that every implementation reads the same way, split by **who owns what**. Where it stops, each implementation adds its own typed extensions (for NGF: `gateway.nginx.org` policies and filters) through **defined attachment points**, not annotations.

### 1.2 The Resources, and Who Owns Each

| Resource | Owner (the "role") | What it says | Closest thing in NIC |
| :--- | :--- | :--- | :--- |
| **GatewayClass** | The infrastructure provider (whoever installs the controller) | "Gateways of this class are run by controller X", with a pointer to that controller's settings | IngressClass |
| **Gateway** | The cluster operator / platform team | Listeners: port, protocol, hostname, TLS certificate, and **which namespaces may attach routes** | NIC's Service and listen ports (Helm values) plus VirtualServer `host` and `tls` |
| **HTTPRoute**, **GRPCRoute** (and TLSRoute, TCPRoute, UDPRoute) | Application teams | Hostnames, matches (path, header, query, method), filters, weighted backends, and which Gateway listener(s) to attach to | VirtualServer `routes`, VirtualServerRoute, Ingress `rules` |
| **ReferenceGrant** | The owner of the thing being referenced | "Objects of kind K in namespace N may reference my Secrets / Services" | Nothing: NIC references across namespaces only through VS → VSR delegation |
| **ListenerSet** | A team that brings its own listener | Extra listeners merged into a shared Gateway, from the team's namespace | Nothing |

The direction of attachment is the reverse of NIC's: a **route points at its Gateway** (`parentRefs`), and the **Gateway decides whether to accept it** (`allowedRoutes`). In NIC, the VirtualServer points down at its VirtualServerRoutes.

### 1.3 CRDs, Channels and Versions
* **Gateway API isn't built into Kubernetes.** Its resources are CRDs that you install separately, **once per cluster**, and that every implementation in the cluster shares. NIC's CRDs come with NIC's Helm chart. Gateway API's don't come with NGF's.
* **Two channels:** *standard* (stable, versioned `v1`) and *experimental* (adds fields and kinds still being designed, such as HTTPRoute session persistence and the external-auth filter). A cluster has one or the other. This sprint uses **standard, v1.7.0**, the version NGF 2.9 is built for.
* **Support levels.** Each feature is *Core* (every implementation must support it), *Extended* (optional, portable when present), or *Implementation-specific*. An implementation that **doesn't support a field accepts the route, ignores that field, and says so in its status** (reason `UnsupportedField`). That is a different failure mode from NIC's annotations, which were ignored silently. Day 3 meets two such fields.

### 1.4 Two Architectures

| | NIC | NGF |
| :--- | :--- | :--- |
| Pods | **One pod** with two processes: the Go controller and NGINX | **Control plane** (one Deployment in `nginx-gateway`) and a **data plane per Gateway** (an NGINX Deployment + Service in the Gateway's namespace) |
| Who creates the NGINX pods and Service | You, with Helm, once | NGF, **automatically, for every Gateway** you create. Its settings come from an `NginxProxy` resource that the GatewayClass points to (Helm fills it from the `nginx:` values). |
| How config gets to NGINX | The controller writes files and reloads NGINX in the same pod | The control plane sends files over **gRPC** (mutual TLS + a service-account token) to the **NGINX Agent** inside each data plane pod. The agent writes them and reloads NGINX. |
| Files | One file per Ingress/VirtualServer in `conf.d/` | **One `http.conf` for the whole Gateway**, plus `includes/` for policies |
| Who can read Secrets (TLS keys) | The NIC pod: the internet-facing NGINX's own service account can read Secrets cluster-wide | The **control plane** (not exposed to traffic). The data plane's service account has no access to Secrets; keys arrive over the agent connection. |
| What a controller outage means | The pod is the controller: no controller, no NGINX | Existing data plane pods keep serving with their last config. A data plane pod that **starts** while the control plane is down has no config. |
| Listener ports | Fixed at install (Helm) | Come from the Gateway. A new port changes the data plane's Service and container ports, so the **data plane pod is replaced**. |

### 1.5 Status: Conditions Instead of STATE
NIC summarized each VirtualServer in one word (`STATE`: Valid, Warning, Invalid) plus Events. Gateway API resources carry **conditions**: typed, each with a status, a machine-readable reason and a message, and **per parent** for routes.

| Object | Conditions to read |
| :--- | :--- |
| GatewayClass | `Accepted` (the controller claims it), `SupportedVersion` (the installed CRDs are a version it supports) |
| Gateway | `Accepted`, `Programmed`; then per listener: `Accepted`, `Programmed`, `ResolvedRefs` (certificates found and permitted), `Conflicted` |
| HTTPRoute / GRPCRoute | Per parent Gateway or ListenerSet: `Accepted` (did a listener take it?), `ResolvedRefs` (do its backends exist, and is it allowed to use them?) |
| NGF policies and filters | Per "ancestor" (the Gateway behind the target): `Accepted`, `Programmed` |

Two habits carry over from Sprint 8: **applied doesn't mean working**, and read the reason, not just `True`/`False`. Gateway API adds a third: a condition can only say what the **controller** knows. "Programmed" means the configuration was produced and sent, not that a pod is serving it.

### 1.6 Same NGINX, Different Translation
Both controllers turn Kubernetes objects into NGINX configuration, and much of it is the same: upstreams of **pod IPs** read from EndpointSlices (no ClusterIP, no kube-proxy), `random two least_conn` by default, and, with open source NGINX, **a reload for every endpoint change**. The differences are in the details, and the details are what you'll test today: how a path prefix becomes a `location`, what the `Server` header says, and which `Host` header the app sees.

<details>
<summary>A colleague asks: "If we move to Gateway API, do we stop needing anything NGINX-specific?" What do you tell them?</summary>

No. The routing basics become standard and portable: hosts, paths, headers, weights, redirects, rewrites, header changes, cross-namespace rules and TLS on listeners. But rate limits, sign-in, body sizes, upstream health and timeouts beyond the standard fields are still implementation-specific. On NGF they're `gateway.nginx.org` policies and filters, attached to Gateway API objects. That's still better than annotations: they're typed, validated, and report status. But they don't port to another implementation. Days 2 and 3 sort features into "standard", "NGF extension" and "neither".
</details>

---

## 2. Lab Setup (10 Minutes)

### Where commands run
Everything today runs in a **terminal on the lab host**, in `/srv/nginx-journey/sprints/sprint-9/lab`, unless a step says otherwise. Each code block starts with a comment saying where it runs:

| Comment at the top of a block | Where |
| :--- | :--- |
| `# host, lab/` | The lab host, in `/srv/nginx-journey/sprints/sprint-9/lab`, after `source helpers.sh` |
| `# file: lab/work/NAME.yaml` | A file you create with your editor. `lab/work/` is yours: git ignores it. |

`kubectl` and `helm` talk to the cluster's API server. Commands that must run **inside** a pod use `kubectl exec` and say which pod.

### Step 0: Tools and the Sprint 8 cluster
Sprint 9 uses the same `kind`, `kubectl` and `helm` as Sprint 8 (README one-time setup, step 5), plus `jq` and Docker:
```bash
# host, any directory
kind version; kubectl version --client; helm version --short; jq --version
kind get clusters
```
If `s8` is listed, Sprint 8's cluster is still running. It can stay: this sprint's cluster is `s9`, on its own ports. Two kind clusters need more Linux inotify instances than Ubuntu's default, and `./lab.sh up` raises the limit until the next reboot (it prints a line when it does). If you no longer need Sprint 8's cluster, free its memory with `cd /srv/nginx-journey/sprints/sprint-8/lab && ./lab.sh down`.

### Step 1: Start the lab, without Gateway Fabric
```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-9/lab
./lab.sh up --no-ngf
```
The first run takes about 2–3 minutes. It creates the kind cluster `s9` and writes its kubeconfig to **`lab/.kube/config`**: the lab never uses `~/.kube/config`. It then creates the lab certificates and deploys Copperline's apps. It installs **NIC** (as in Sprint 8, plus HTTP/2 for gRPC), and ends with `Lab ready` and `NGINX Gateway Fabric not installed`.

### Step 2: Load the helpers (every new terminal)
```bash
# host, lab/
source helpers.sh
s9help
```
`source helpers.sh` also sets `KUBECONFIG` to `lab/.kube/config` for that terminal, so plain `kubectl` reaches the `s9` cluster. Helpers that go through a controller take `gw` (Gateway Fabric) or `nic` as their first argument, or come in pairs: `ghttp`/`ihttp` (plain HTTP to 8101/8103), `g`/`i` (HTTPS to 8102/8104, from Day 2).

**What's in the cluster:**

| Namespace | Owner | Contents |
| :--- | :--- | :--- |
| `transit` | Transit team | `web` (2 pods, readiness probe), `arrivals` v1 (3 pods, no probe) and `arrivals-v2`, `dispatch`, the gRPC vehicle `tracker` v1 (2) and `tracker-v2` (1), a `client` pod with curl |
| `fares` | Fares team | `fares` (2 pods) |
| `edge` | Platform team | Empty: today's Gateway goes here |
| `certs` | Security team | Secret `copperline-tls` (the certificate for `*.copperline.test`, from Day 2) |
| `nginx-ingress` | | NIC 5.8.0, IngressClass `nginx` |
| `nginx-gateway` | | NGF's control plane, after Activity 3.2 |

| Host port | Goes to |
| :--- | :--- |
| 8101 / 8102 | NGF: the `edge/copperline` Gateway's listeners on ports 80 / 443 (NodePorts 30101/30102) |
| 8103 / 8104 | NIC: HTTP / HTTPS (NodePorts 30103/30104) |

---

## 3. Hands-on Guided Discovery Activities (55 Minutes)

### Activity 3.1: Install the Gateway API CRDs (5 min)
Gateway API's resource types don't exist in the cluster yet:
```bash
# host, lab/
kubectl api-resources --api-group=gateway.networking.k8s.io
```
Nothing. Install the **standard channel, v1.7.0**, from the Gateway API project's release:
```bash
# host, lab/
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
kubectl api-resources --api-group=gateway.networking.k8s.io
kubectl get crd -o custom-columns='CRD:.metadata.name,BUNDLE:.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version,CHANNEL:.metadata.annotations.gateway\.networking\.k8s\.io/channel' | grep -E 'CRD|gateway.networking'
```
Ten CRDs, all `v1.7.0` / `standard`, including `ListenerSet` and `TCPRoute`/`UDPRoute`, which reached the standard channel in 2026. `--server-side` is needed because the CRDs are too big for the annotation that a normal `kubectl apply` keeps. The file also installs a `ValidatingAdmissionPolicy` named `safe-upgrades`, which refuses to replace these CRDs with an older or experimental bundle by accident.

<details>
<summary>Compare <code>kubectl get crd | grep k8s.nginx.org</code>. Who installed NIC's CRDs, and why does that difference matter when two products share a cluster?</summary>

NIC's Helm chart installed its own CRDs (`virtualservers.k8s.nginx.org` and so on): they belong to NIC alone. Gateway API's CRDs are **shared**. Every implementation in the cluster (NGF, a service mesh, a cloud load balancer controller) reads the same `Gateway` and `HTTPRoute` types, so the cluster has **one** Gateway API version and one channel. Upgrading them is a cluster-wide decision, not a per-controller one. Each implementation reports whether it supports the installed version (the GatewayClass `SupportedVersion` condition, next activity).
</details>

### Activity 3.2: Install NGINX Gateway Fabric (7 min)
Look at the values file first:
```bash
# host, lab/
cat ngf-values.yaml
```
`nginxGateway:` configures the **control plane**. `nginx:` configures the **data plane** that NGF will create for each Gateway: a NodePort Service whose listener port 80 maps to NodePort 30101 and port 443 to 30102 (kind maps host 8101/8102 to those), pods pinned to the control-plane node. Install it:
```bash
# host, lab/
helm install ngf oci://ghcr.io/nginx/charts/nginx-gateway-fabric --version 2.9.2 \
  --namespace nginx-gateway --create-namespace -f ngf-values.yaml --wait
kubectl -n nginx-gateway get deploy,pods,svc,secrets
kubectl get gatewayclass,ingressclass
```
The install takes 20–40 seconds; `--wait` returns when the control plane is ready. What `nginx-gateway` now holds:
* **One control plane pod**, `ngf-nginx-gateway-fabric-…`.
* **A ClusterIP Service** of the same name: port 443 is where each data plane's agent will connect for its configuration (Activity 3.3), and 9113 serves metrics.
* **Secrets `server-tls` and `agent-tls`**: the certificates for that agent connection. A `cert-generator` job made them before the install and Helm then deleted the job, so you won't see it (its events stay for an hour: `kubectl -n nginx-gateway get events`). `sh.helm.release.v1.ngf.v1` is Helm's own record of the release.

There is **no NGINX from Gateway Fabric** yet: no data plane exists until a Gateway does. The cluster now has a GatewayClass `nginx` *and* an IngressClass `nginx`: different kinds, so the same name doesn't clash.

```bash
# host, lab/
kubectl get gatewayclass nginx -o jsonpath='{.spec}{"\n"}'
kubectl -n nginx-gateway get nginxproxy ngf-proxy-config -o yaml | sed -n '/^spec:/,/^status:/p'
st gatewayclass nginx
kubectl get crd -o name | grep gateway.nginx.org
```
The GatewayClass points (`parametersRef`) at an `NginxProxy` named `ngf-proxy-config`, which Helm filled from the `nginx:` values. That's where the data plane's Service type, NodePorts and node placement live. `st` prints status conditions, one per line: `Accepted`, `SupportedVersion` and `ResolvedRefs`, all `True`. The 14 `gateway.nginx.org` CRDs are NGF's extensions (Days 2 and 3).

<details>
<summary>Run <code>kubectl -n nginx-gateway get pods -o jsonpath='{.items[*].spec.containers[*].image}'</code> and <code>kubectl -n nginx-ingress get pods -o jsonpath='{.items[*].spec.containers[*].image}'</code>. Which of the two pods contains NGINX?</summary>

Only NIC's. `nginx/nginx-ingress:5.8.0` is one image that holds the controller **and** NGINX. `ghcr.io/nginx/nginx-gateway-fabric:2.9.2` is the control plane alone: a Go program that never handles traffic. NGF's NGINX image (`ghcr.io/nginx/nginx-gateway-fabric/nginx`) only appears when a Gateway exists.
</details>

### Activity 3.3: A Gateway, and the NGINX It Creates (10 min)
You are now the platform team. A **Gateway** declares where the edge listens: its ports, protocols and hostnames. It names a GatewayClass, so Gateway Fabric knows the Gateway is its own. It has no routes: application teams attach those later (Activity 3.4). Create this file with your editor. It declares one plain-HTTP listener, named `http`, on port 80, for any host under `copperline.test`:
```yaml
# file: lab/work/day1-gateway.yaml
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
```
Apply it and look **immediately**:
```bash
# host, lab/
kubectl apply -f work/day1-gateway.yaml; kubectl -n edge get gateway; kubectl -n edge get deploy,svc,pods
```
You created one object, and NGF created a Deployment and a Service named `copperline-nginx` (Gateway name + class name) in `edge`, built from the NginxProxy template in 3.2. The Service is a NodePort with **only the listener's port**, `80:30101`: port 443 is in the template, but no listener uses it yet. The Gateway's `ADDRESS` is that Service's ClusterIP. With `type: LoadBalancer` it would be the external IP instead.

<details>
<summary>Look at the <code>PROGRAMMED</code> column and at the pod's status in that same output. What does "Programmed" promise, and what doesn't it?</summary>

The Gateway says `PROGRAMMED True` at age 0 s, while its only NGINX pod is still `Init:0/1`. NGF sets `Programmed` when it has built the configuration and set up the data plane objects. It doesn't wait for a pod to be serving: the first data plane pod took about 25 seconds to become ready in rehearsal. A pipeline that waits for `Programmed` and then runs smoke tests can test too early. Wait for the data plane rollout as well: `kubectl -n edge rollout status deploy/copperline-nginx`.
</details>

```bash
# host, lab/
kubectl -n edge rollout status deploy/copperline-nginx
st gateway copperline -n edge
P=$(kubectl -n edge get pod -l gateway.networking.k8s.io/gateway-name=copperline -o jsonpath='{.items[0].metadata.name}'); echo $P
kubectl -n edge exec $P -c nginx -- ps -o pid,user,args
kubectl -n edge exec $P -c nginx -- sh -c 'grep -A3 "^command" /etc/nginx-agent/nginx-agent.conf'
nconf
```
Inside the data plane pod: an NGINX master and its workers, plus **`nginx-agent`**, which connects to `ngf-nginx-gateway-fabric.nginx-gateway.svc:443` (the control plane) and receives configuration from it. `nconf` lists what the agent wrote: `conf.d/http.conf` and `matches.json`, nothing in `includes/` or `secrets/` yet.

Now compare who may read Secrets: NGF's data plane, NGF's control plane, and NIC:
```bash
# host, lab/
for sa in edge:copperline-nginx nginx-gateway:ngf-nginx-gateway-fabric nginx-ingress:nic-nginx-ingress; do
  echo "$sa  get secrets in certs: $(kubectl auth can-i get secrets -n certs --as=system:serviceaccount:$sa)  list secrets everywhere: $(kubectl auth can-i list secrets -A --as=system:serviceaccount:$sa)"
done
```
<details>
<summary>What do the three answers mean for the TLS private keys of every team in the cluster?</summary>

`edge:copperline-nginx` (NGF's NGINX, the pod that faces the internet): **no / no**. NGF's control plane: yes / yes. NIC's service account: yes / yes. In NIC, the process that parses every client request runs in a pod whose token can read every Secret in the cluster. In NGF, that pod's token can't read any, and the control plane, which handles no traffic, holds that permission. It pushes only the certificates a Gateway needs, over mutual TLS. Both still write the key to a file inside the NGINX pod, because NGINX needs it on disk. The difference is how much a compromised NGINX pod could reach.
</details>

### Activity 3.4: The Same Routes, Both Ways (10 min)
The transit team writes one HTTPRoute for NGF and one Ingress for NIC, with the same intent: `/arrivals` to the arrivals API, everything else to `web`.
```yaml
# file: lab/work/day1-route.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: transit
  namespace: transit
spec:
  parentRefs:                        # attach to the edge Gateway (all its listeners)
  - name: copperline
    namespace: edge
  hostnames: ["transit.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /arrivals}
    backendRefs:
    - {name: arrivals, port: 80}
  - backendRefs:                     # no matches = every path
    - {name: web, port: 80}
```
```yaml
# file: lab/work/day1-ingress.yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: transit
  namespace: transit
spec:
  ingressClassName: nginx
  rules:
  - host: transit.copperline.test
    http:
      paths:
      - path: /arrivals
        pathType: Prefix
        backend:
          service: {name: arrivals, port: {number: 80}}
      - path: /
        pathType: Prefix
        backend:
          service: {name: web, port: {number: 80}}
```
```bash
# host, lab/
kubectl apply -f work/day1-route.yaml -f work/day1-ingress.yaml
ghttp transit.copperline.test /arrivals | head -1      # NGF, :8101
ihttp transit.copperline.test /arrivals | head -1      # NIC, :8103
st httproute transit -n transit
```
NIC answers `200`. NGF answers `404`, and the route says `Accepted=False NotAllowedByListeners`.

<details>
<summary>Nothing in the HTTPRoute is wrong. Why did the Gateway refuse it?</summary>

A listener's `allowedRoutes` defaults to **`from: Same`**: only routes in the Gateway's own namespace (`edge`) may attach. The route is in `transit`. That default is deliberate: the platform team who owns the Gateway must explicitly decide which namespaces may put routes on it. NIC has no such gate. An Ingress or VirtualServer from any namespace that names the class is configured.
</details>

For today, let every namespace attach. Edit `lab/work/day1-gateway.yaml`: inside the `http` listener, under `hostname`, add:
```yaml
# file: lab/work/day1-gateway.yaml, in the http listener (same indentation as hostname)
    allowedRoutes:
      namespaces:
        from: All
```
```bash
# host, lab/
kubectl apply -f work/day1-gateway.yaml
st httproute transit -n transit
kubectl -n edge get gateway copperline -o jsonpath='{.status.listeners[0].attachedRoutes}{"\n"}'
```
**Expected:** `Accepted=True`, and the listener reports 1 attached route. Day 2 replaces `from: All` with something safer. Now send the same paths through both controllers:
```bash
# host, lab/
for p in /arrivals /arrivals/next /arrivalsboard /; do
  echo "$p   NGF: $(hwho gw 1 transit.copperline.test $p | awk '{print $2}')   NIC: $(hwho nic 1 transit.copperline.test $p | awk '{print $2}')"
done
```
<details>
<summary>Predict before running it: where does <code>/arrivalsboard</code> go on each controller? Then explain the difference.</summary>

NGF: `web`. NIC: `arrivals`. Both were given the same `Prefix /arrivals`. The Kubernetes spec defines a prefix as matching **path elements** split by `/`, so `/arrivalsboard` doesn't start with the element `arrivals`. NGF follows that. NIC writes `location /arrivals`, which NGINX matches by characters (Sprint 8 Day 1 found the same thing). Moving from NIC to NGF changes behavior for paths like these, even with identical YAML intent.
</details>

### Activity 3.5: Read What Each One Wrote (8 min)
The HTTPRoute and the Ingress from 3.4 mean the same thing. Now read the NGINX configuration each controller generated from them: NGF's with `nconf`, NIC's with `iconf`:
```bash
# host, lab/
nconf http.conf | grep -vE '^\s*$|proxy_set_header' | sed -n '/server_name transit/,/^}/p'
nconf http.conf | sed -n '/^upstream transit_arrivals_80/,/^}/p'
iconf
iconf transit-transit.conf | grep -E 'location|proxy_pass|server [0-9]|upstream|random'
```
NGF puts everything for the Gateway in one `http.conf`. The prefix becomes **two** locations, `location /arrivals/` and `location = /arrivals`, which is how it gets element-wise matching from NGINX. NIC writes one file per Ingress, with `location /arrivals`. Both upstreams list the arrivals **pod IPs** with `random two least_conn`.

```bash
# host, lab/
ghttp transit.copperline.test /arrivals | grep -i '^server'
ihttp transit.copperline.test /arrivals | grep -i '^server'
echo "NGF: $(ghttp transit.copperline.test /arrivals | sed -n '/^{/,$p' | jq -c .headers)"
echo "NIC: $(ihttp transit.copperline.test /arrivals | sed -n '/^{/,$p' | jq -c .headers)"
curl -s -H 'Host: transit.copperline.test:8101' http://127.0.0.1:8101/arrivals | jq -r .headers.Host
curl -s -H 'Host: transit.copperline.test:8103' http://127.0.0.1:8103/arrivals | jq -r .headers.Host
```
<details>
<summary>Two differences show up: the <code>Server</code> header, and the <code>Host</code> the app receives when the client's Host header includes a port. What are they, and which one was a Sprint 8 requirement?</summary>

`Server`: NGF says `nginx` (it writes `server_tokens off` by default), NIC says `nginx/1.31.9` (`server_tokens on` until you change it). Hiding the version was requirement 10 in Sprint 8; on NGF it's already the default. `Host`: NGF forwards the client's Host header exactly as sent, port included (`transit.copperline.test:8101`). Gateway API requires the original Host, and NGF uses `$http_host`. NIC sends `$host`, which drops the port. An app that builds absolute URLs from `Host` sees different values behind each controller. Both send the same `X-Forwarded-*` set.
</details>

### Activity 3.6: When It's Wrong: Conditions vs Events (8 min)
Every route so far has been valid. Now break some on purpose and see how each controller tells you. Create this file with your editor. It has three mistakes for NGF, each marked with a comment, and makes the same "missing Service" mistake once for NIC:
```yaml
# file: lab/work/day1-broken.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: broken
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["board.copperline.test"]
  rules:
  - matches:
    - path: {type: PathPrefix, value: /ghost}
    backendRefs:
    - {name: ghost, port: 80}                       # no such Service
  - matches:
    - path: {type: PathPrefix, value: /fares}
    backendRefs:
    - {name: fares, namespace: fares, port: 80}     # another team's Service
  - backendRefs:
    - {name: web, port: 80}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: elsewhere
  namespace: transit
spec:
  parentRefs:
  - {name: copperline, namespace: edge}
  hostnames: ["transit.example.test"]               # not under the listener's *.copperline.test
  rules:
  - backendRefs:
    - {name: web, port: 80}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: broken
  namespace: transit
spec:
  ingressClassName: nginx
  rules:
  - host: board.copperline.test
    http:
      paths:
      - path: /ghost
        pathType: Prefix
        backend:
          service: {name: ghost, port: {number: 80}}
      - path: /
        pathType: Prefix
        backend:
          service: {name: web, port: {number: 80}}
```
```bash
# host, lab/
kubectl apply -f work/day1-broken.yaml
st httproute broken -n transit
st httproute elsewhere -n transit
kubectl -n transit describe ingress broken | sed -n '/Events/,$p'
for p in / /ghost /fares; do echo "$p   NGF: $(ghttp board.copperline.test $p | head -1)   NIC: $(ihttp board.copperline.test $p | head -1)"; done
ghttp transit.example.test / | head -1
```
* `elsewhere`: `Accepted=False NoMatchingListenerHostname`. No listener takes it, and `transit.example.test` gets the default `404`.
* `broken`: `Accepted=True`, but `ResolvedRefs=False RefNotPermitted` for the cross-namespace backend. On NGF both broken rules answer `500`, and `/` still works.
* NIC: only a `Normal AddedOrUpdated` event. `/ghost` answers `502`.

<details>
<summary>The <code>broken</code> route has two bad rules, but <code>ResolvedRefs</code> shows only one message. What does that mean when you're fixing it?</summary>

A condition has one reason and one message, so NGF reports one problem (here the `RefNotPermitted` on rule 1). The missing `ghost` Service on rule 0 isn't mentioned at all. Fix the reported problem and the condition shows the next one. Status tells you that something is wrong. To find everything, check each rule (`ghttp board.copperline.test /ghost` answers `500` too). The cross-namespace rule is fixed on Day 2 with a ReferenceGrant.
</details>

<details>
<summary>How would you have found the missing Service on NIC, if no one had sent a request to <code>/ghost</code>?</summary>

Not from the Ingress: NIC configured it, raised only a `Normal` event, and filled the upstream with nothing that answers (hence `502`). You'd have to look in the generated config (`iconf transit-broken.conf`) or the controller log. Gateway API's `ResolvedRefs` condition puts that on the route itself, where the team that wrote it can see it, and NGF answers `500` from an internal server rather than trying a non-existent upstream.
</details>

Clean up the broken objects:
```bash
# host, lab/
kubectl delete -f work/day1-broken.yaml
```

### Activity 3.7: Reloads, Listeners and an Absent Control Plane (12 min)
**Reloads on endpoint changes.** NGF has no reload counter in its metrics, so `reloads` counts the agent's `Config apply successful` lines in the data plane log. For NIC it reads the controller's metric as in Sprint 8.
```bash
# host, lab/
reloads
kubectl -n transit scale deploy arrivals-v1 --replicas=5; kubectl -n transit rollout status deploy arrivals-v1; sleep 5; reloads
kubectl -n transit scale deploy arrivals-v1 --replicas=3; sleep 10; reloads
```
Both counters go up on scale-out and on scale-in: with open source NGINX, **both controllers reload NGINX when endpoints change**. The exact counts depend on timing, because each controller reloads once per batch of endpoint updates it sees, and pods become ready or go away one by one or several at once. Two runs gave NGF +2/+2 and +2/+1, NIC `endpoints` +2/+4 and +2/+3. Neither gets to zero: every scale event costs reloads on both. NGINX Plus changes that: it updates upstream servers through its API without reloading (side quest). NIC's `other` counter didn't move: nothing but endpoints changed.

**A new listener port.** Add a second listener for an internal tool on port 8080, and watch the data plane while requests run:
```yaml
# file: lab/work/day1-gateway.yaml, appended to spec.listeners (after the http listener)
  - name: ops
    protocol: HTTP
    port: 8080
    hostname: "ops.copperline.test"
```
```bash
# host, lab/
kubectl -n edge get pods
( for i in $(seq 60); do curl -s -o /dev/null -m 2 -w '%{http_code}\n' -H 'Host: transit.copperline.test' http://127.0.0.1:8101/; sleep 0.25; done | sort | uniq -c ) &
sleep 1; kubectl apply -f work/day1-gateway.yaml; wait
kubectl -n edge get pods; kubectl -n edge get svc copperline-nginx
```
<details>
<summary>What happened to the data plane pod, and to the requests? Why would a NIC user never see this?</summary>

The pod was **replaced** (new name, age a few seconds). The Service gained `8080:3xxxx` (a random NodePort, because `ngf-values.yaml` only maps listener ports 80 and 443). In rehearsal 1 of 60 requests failed (`000`) during the swap. With one replica there's a moment with no ready pod behind the Service. A new port means new container ports in the pod template, and a changed pod template means a rollout. NIC's ports are fixed at install, so routes and hosts never touch its pod. On NGF, **adding or removing a listener port is a data plane rollout**: run at least two replicas (`nginx.replicas` in the NginxProxy) and do it like any other deployment. Adding a hostname on an existing port doesn't do this.
</details>

Remove the `ops` listener again (delete the five lines you added), and let that second rollout finish before going on:
```bash
# host, lab/
kubectl apply -f work/day1-gateway.yaml
kubectl -n edge rollout status deploy/copperline-nginx
```

**The control plane goes away.**
```bash
# host, lab/
kubectl -n nginx-gateway scale deploy ngf-nginx-gateway-fabric --replicas=0; sleep 5
ghttp transit.copperline.test /arrivals | head -1
kubectl -n edge delete pod -l gateway.networking.k8s.io/gateway-name=copperline; sleep 30
kubectl -n edge get pods; ghttp transit.copperline.test /arrivals | head -1
glogs 5
```
<details>
<summary>With the control plane gone, the old data plane pod still answered <code>200</code>, but its replacement doesn't. Why, and what would NIC have done?</summary>

A running data plane pod keeps the configuration the agent last wrote, so it serves without the control plane. A **new** pod starts with an empty NGINX configuration and waits for the control plane to send one: it stays `0/1` (not ready), nothing answers on port 80 (curl gets no response, so `ghttp` prints an empty line), and the agent logs gRPC `connection refused` errors: the control plane's Service has no pods behind it, so the connection is refused at once instead of timing out. NIC's controller and NGINX are the same pod, so a restarted NIC pod rebuilds its own configuration from the API server. With NGF, the control plane's availability matters most when data plane pods are being created: scaling, node failures, rollouts.
</details>

Bring the control plane back and time the recovery:
```bash
# host, lab/
kubectl -n nginx-gateway scale deploy ngf-nginx-gateway-fabric --replicas=1
until [ "$(ghttp transit.copperline.test /arrivals | head -1 | cut -d' ' -f2)" = 200 ]; do sleep 2; done; date
kubectl -n edge get pods
```
The `until` loop prints nothing until the data plane answers, so expect a silent wait. In rehearsal, the data plane became ready 35 to 50 seconds after the control plane came back. In a later run where the control plane had been down for about 3 minutes, it took **107 seconds**. The agent waits longer and longer between reconnection attempts, so the longer the outage, the longer recovery takes after the control plane returns.

---

## 4. Day 1 Concept Examination (10-Question Randomized Quiz)

```bash
# host, any directory (a second terminal)
cd /srv/nginx-journey && python3 -m http.server 8090
```
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=9&day=1**

## 5. Takeaways
* Gateway API splits ownership: GatewayClass (provider), Gateway (platform team: listeners, certificates, **who may attach**), routes (app teams). A route asks to attach; the listener's `allowedRoutes` decides, and the default is the Gateway's own namespace only.
* The Gateway API CRDs are shared by every implementation and installed separately; NGF 2.9 is built for v1.7.0, standard channel.
* NGF splits NIC's one pod in two: a control plane that reads the API (and Secrets) and a data plane per Gateway (NGINX + agent) that NGF creates for you. Listener port changes replace data plane pods. A data plane pod that starts without a control plane serves nothing.
* Status lives on the object, per parent: `Accepted`, `ResolvedRefs`, `Programmed`, with reasons. "Programmed" isn't "serving", and one condition shows one problem at a time.
* Same YAML intent, different NGINX: element-wise prefixes, `server_tokens off`, the original `Host` header. Both controllers reload open source NGINX on every endpoint change.
