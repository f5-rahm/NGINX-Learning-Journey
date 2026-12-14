# Sprint 9 &bull; Day 3 Side Quest (Optional): NGINX Plus on Both Controllers, and AI Inference Routing
**Day:** 3 of 3 (optional)  
**Estimated Time:** Part 1: 60 minutes. Part 2: 45 minutes (15 concepts, 25 activities, 5 quiz).  
**Theme:** Two parts that can be done in either order. **Part 1** runs NIC and NGF with NGINX Plus side by side and compares what Plus adds to each. It also covers Sprint 8's deferred side quest. **Part 2** uses open source NGF and the **Gateway API Inference Extension** to route requests for Copperline's trip-planning assistant to the model server that is best placed to answer them. A normal Service can't do that, and NIC has no equivalent.

---

# Part 1: NGINX Plus on NIC and NGF

> **Not available yet.** The lab's NGINX Plus license (`~/plus/license.jwt`, see [docs/nginx-plus-lab.md](../../docs/nginx-plus-lab.md)) has expired, and NGINX Plus 1.31 refuses to start with an expired license (`nginx: [emerg] license expired`). Part 1 is added to this guide and rehearsed once the license is renewed. Part 2 doesn't need NGINX Plus.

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
`404`, with no `X-Inference-Pod`: the EPP read the request body, found no pod serving that model or adapter, and the request never reached a model server.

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
