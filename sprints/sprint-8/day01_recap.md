# NGINX Learning Journey, Sprint 8 Day 1: What an Ingress Actually Is

Sprint 8 takes NGINX into Kubernetes, with **F5 NGINX Ingress Controller** 5.8. Until now I've configured NGINX by hand. In Kubernetes, nobody writes `nginx.conf`: you declare what you want, and a controller writes the configuration and rewrites it every time a pod comes or goes. Day 1 was about getting the picture straight before trusting it. Which pieces only describe something, which pieces run, and what does NGINX end up being told?

![What an Ingress actually is: declared objects, running components, and the config the controller writes](what-an-ingress-is.png)

## First, which "NGINX ingress"?

Two projects share the name, and many people treat them as one:
- **Ingress-NGINX** (`kubernetes/ingress-nginx`) is the community controller. It was **retired**: the repository was archived in March 2026, its last release was v1.15.1, and there are no more fixes, security fixes included.
- **F5 NGINX Ingress Controller** (`nginx/kubernetes-ingress`) is a separate product, maintained by F5. **5.8.0 came out on 18 November 2026**, and there's an LTS line. It runs on NGINX Open Source or NGINX Plus, uses `nginx.org/*` annotations, and adds its own resources (VirtualServer, Policy) that I'll use on Day 2.

To make it worse, both name their default IngressClass `nginx`. To tell them apart, look at the class's **controller** field (`nginx.org/ingress-controller` vs `k8s.io/ingress-nginx`) or at the image. The class name tells you nothing.

## An Ingress is a declaration, not a thing

This was the part I had to get straight, so it's what the image is about. A BIG-IP has objects that *are* the data path: a virtual server listens and a pool member gets traffic. In Kubernetes, most objects only *describe*:

- **The Ingress** says "this host and this path go to that Service". On its own it does nothing. It's the closest thing to an AS3 declaration that nobody has posted yet.
- **The IngressClass** says which controller acts on that Ingress.
- **The Service** is a label selector plus a virtual IP. For the ingress controller, it's only a **lookup key**: which list of pods to read.
- **The EndpointSlice** is the pool member list, the pod IPs and whether each pod is ready. Kubernetes keeps it current, and nobody types a pod IP anywhere.
- **The Deployment** says "keep three pods of this template running". A replaced pod comes back with a new name and a new IP.

The things that act on those objects are separate, and few:
- **The ingress controller pod** is one container running two processes: a Go controller that watches the API server, and the NGINX it starts. The controller fills in a template, writes the files into `conf.d/`, and reloads NGINX. In BIG-IP terms, it's as if CIS and the data plane shipped in the same box.
- **The kubelet** on each node runs the readiness probe and marks the pod ready or not in the EndpointSlice. The health monitor runs next to the member, not in the load balancer.
- **kube-proxy** on each node turns Services into iptables DNAT rules. The ClusterIP is a VIP that exists on every node and has no listener anywhere.

I had first pictured the controller applying the Ingress to a Service. It doesn't. The controller turns the Ingress into NGINX configuration **inside its own pod**. Two Services are involved, and neither is configured by the Ingress: the NodePort Service is the front door to the controller pod, created once at install, and the backend Service is only a pointer to the pods.

## NGINX skips the Service and talks to pods

Read the generated `upstream` block and the Service's ClusterIP appears nowhere. The `server` lines are the **pod IPs** from the EndpointSlice. NGINX bypasses kube-proxy completely, and that's the point: kube-proxy picks a pod at random per connection, with no L7, no retries and no idea of load. NGINX gets every pod as a real upstream server, so it can balance (`random two least_conn` is the controller's default), retry, and take a failing pod out with `max_fails`.

The price is on open source: **every pod change is a configuration change**. A new pod IP means a new file and a reload. Scaling arrivals from 3 to 5 pods cost 2 reloads, and scaling back to 3 cost 4, because each departing pod changes state more than once. The controller batches changes that arrive together (a 2-second window in 5.8), so it isn't one reload per pod, but it's never zero. NGINX Plus updates upstream servers through its API without reloading, which I'll measure in the side quest.

## Readiness is the health monitor, and it's optional

On BIG-IP, a pool without a monitor is a choice you can see. In Kubernetes, **a pod without a readiness probe is "ready" the moment its container starts**, even while the application inside is still starting. The lab's arrivals app takes 3 seconds to listen, and its pods showed `1/1 Ready` within a second. When I told an arrivals pod to fail its health endpoint, nothing changed, because nothing was asking. The web pods have a probe, and the same test took the failing pod out of rotation without restarting it, like a pool member marked down by its monitor. Day 3 measures what a missing probe costs during a rollout.

## The controller writes defaults out, mostly

The generated file shows values a hand-written `nginx.conf` leaves implicit: `max_fails=1 fail_timeout=10s` on every upstream server, `proxy_read_timeout 60s`, `client_max_body_size 1m` in every location, `server_tokens on`. A template prints every field it has. It's the `all-properties` view NGINX never offered, and Kubernetes does the same with its own objects (the API server fills in defaults you never wrote).

Two catches:
- **They're the controller's defaults.** Mostly they match NGINX's. Where they don't, you change them through the controller's ConfigMap or annotations, not in the file, because the next change rewrites it.
- **The file isn't the whole story.** The one default it doesn't write is upstream keepalive, and since nginx 1.29.7 that's on. After six requests, the controller held four idle connections to the pods. While building the sprint, exactly that behavior, combined with an app that closed connections without saying so, caused a steady stream of 502s. A file that looks exhaustive can still hide the default that matters.

## Two edges I didn't expect

- **`Prefix` isn't the prefix the spec describes.** Kubernetes defines `pathType: Prefix` by path elements: `/arrivals` should match `/arrivals/next` but not `/arrivalsboard`. The controller writes `location "/arrivals"`, a character prefix, so `/arrivalsboard` went to arrivals. If the boundary matters, end the path with `/`, or use VirtualServer's exact and regex matches.
- **The client address is gone by default.** The controller's NodePort Service uses `externalTrafficPolicy: Cluster`, which SNATs, so the app's `X-Real-IP` was `10.244.0.1`, a cluster address. `Local` kept the client's address, but then only the node running the controller answered, and the other nodes dropped traffic silently. On BIG-IP that's the SNAT automap decision. Here it's a field on a Service that someone else may own, and with `Local`, whatever sits in front must health-check each node.

Quiz: 8 out of 10, and both misses fit the theme of the day. I answered round robin for the controller's load-balancing method: that's NGINX's default, but the controller writes `random two least_conn`. The other miss was when a pod without a readiness probe counts as ready: as soon as its container starts, not when the app can answer.

## What's next

Day 2: the same traffic through F5's own resources, VirtualServer, VirtualServerRoute and Policy, plus TLS. It also covers the migration drill that matters this year: applying a manifest written for the retired Ingress-NGINX to F5's controller, and finding out what it silently ignores.

#NGINX #F5 #Kubernetes #Ingress #BIGIP #LearningInPublic #DevOps
