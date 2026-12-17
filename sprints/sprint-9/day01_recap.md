# NGINX Learning Journey, Sprint 9 Day 1: NIC vs Gateway Fabric, Where the Responsibilities Went

Sprint 8 put F5 NGINX Ingress Controller (NIC) in front of Copperline Transit's apps. Sprint 9 adds **NGINX Gateway Fabric** (NGF), F5's implementation of the Kubernetes **Gateway API**, to the same cluster, and sends the same traffic through both. Day 1 was about the model. Gateway API was meant to fix Ingress's problems: almost everything interesting lived in vendor annotations. It does fix a lot. It also moves responsibilities to new places, and every move has a price. That's what the image is about.

![NIC vs NGF: what moved, what it cost, what's still open](nic-vs-ngf.png)

## A quick history

Gateway API began as "Ingress v2", proposed in SIG Network at KubeCon 2019. It was renamed Services API and then Gateway API, and reached v1.0 in October 2023. More than 170 people from many vendors contributed. The vendors wrote one API together instead of each extending Ingress with its own annotations, and still kept their own CRDs for anything advanced. The retirement of the community ingress-nginx controller in 2025–26 turned "you can move" into "you should plan to move". That's ingress-nginx, not F5's NIC, which is alive and shipping (5.8 this November).

## The objects don't map one to one, because they divide the job differently

My first reaction to `kubectl get crd` was that comparing the two is hard: the objects are all different. That's because they divide the work along different lines:

- **NIC divides by protocol.** One VirtualServer holds everything about an HTTP host: hostname, TLS certificate, routes, upstreams, policy references. TransportServer does the same for TCP/UDP.
- **Gateway API divides by who owns each piece.** The platform team owns the **Gateway**: listeners, certificates, and which namespaces may attach routes. Application teams own the **routes**. Only then does it divide by protocol (HTTPRoute, GRPCRoute, TLSRoute, TCPRoute, UDPRoute).

So one VirtualServer becomes part of a Gateway plus an HTTPRoute, and sometimes a ReferenceGrant. The attachment also runs the other way: in NIC the VirtualServer delegates down to its VirtualServerRoutes, while in Gateway API the route asks to attach and the Gateway accepts or refuses it. For a BIG-IP person, the Gateway feels like the virtual server and its listener, owned by the network team, and the routes feel like the policy rules that app teams are finally allowed to write themselves.

## Shared CRDs vs owned CRDs

NIC's Helm chart installs NIC's five CRDs, and only NIC reads them. Upgrade NIC and you upgrade them: one product, one decision. Gateway API's ten CRDs are installed **once per cluster** and shared by every implementation in it: NGF, a service mesh, a cloud load balancer controller. There's one version and one channel for everyone, so upgrading them is a cluster-wide change that each implementation must support. The GatewayClass even reports it, with a `SupportedVersion` condition. Sharing the CRDs is what makes routes portable between implementations, and the price is that upgrades need coordinating.

Vendor features didn't go away, they moved one level down. NGF adds 14 CRDs of its own (`gateway.nginx.org`) for things Gateway API doesn't standardize, such as rate limits, authentication and upstream settings. It's the old Ingress-plus-annotations pattern again. The difference is that these are typed objects that report their status, not free text a controller can ignore without telling you.

## Same YAML intent, different traffic

I gave both controllers the same `Prefix /arrivals`. The Kubernetes spec defines a prefix by **path elements** split on `/`, so `/arrivalsboard` doesn't match the element `arrivals`. NGF follows the spec: it writes `location /arrivals/` plus `location = /arrivals`, and `/arrivalsboard` falls through to the default route. NIC writes `location /arrivals`, which NGINX matches **by characters**, so `/arrivalsboard` goes to the arrivals API. Sprint 8 found the same thing. No condition or event reports the difference, because each controller is correct by its own rules. A NIC-to-NGF migration with "identical" config can quietly move traffic. Test the paths that share a prefix before you cut over.

## Where the TLS keys are, and what that costs

This one changed how I think about the two designs:
- **NIC** runs its controller and NGINX in **one pod**. The process that parses every internet request shares a pod with a service-account token that can read **every Secret in the cluster**. That's the blast radius that made IngressNightmare (CVE-2025-1974) so serious in the community ingress-nginx.
- **NGF** splits them. The NGINX data plane's token can read **no** Secrets. The control plane handles no traffic, holds that permission, and pushes each Gateway only its own certificates, over mutual TLS. That makes the control plane the new crown jewel to protect.

NIC users close part of that gap with hardening: snippets kept off (the default), a read-only root filesystem (not the default), NetworkPolicy, one controller per tenant. One trap: restricting the namespaces NIC watches for Secrets doesn't remove the chart's cluster-wide Secret permission.

The split has an availability price, and I measured it. With the control plane scaled to zero, the running NGINX pod kept serving its last configuration. A **new** data plane pod started during that outage served nothing at all: it waits for a control plane that isn't there. After the control plane came back, the new pod took **107 seconds** to become ready, because the agent had been backing off between retries for three minutes. A restarted NIC pod rebuilds its own configuration. With NGF, a node failure during a control plane outage takes away capacity that doesn't come back by itself. In BIG-IP terms, NIC is like CIS and TMM in one box. NGF is CIS plus a separate data plane, and now the control plane needs HA too.

## When a reference is wrong

I created a route to a Service that doesn't exist:
- **NIC** accepted it with a `Normal` event, wrote a placeholder upstream that refuses connections, and answered `502` once someone asked. The only early signs were in the generated config and a warning in the controller log.
- **NGF** set `ResolvedRefs=False` on the route itself, where the team that wrote it can see it, and answered `500` without trying an upstream.

One catch: a condition carries **one** message. With two broken rules in the same route, NGF reported only the first problem. Status tells you something is wrong, not everything that is.

## Small things with a real cost

- **A new listener port replaces the NGINX pod.** Listener ports become the data plane's container ports, so adding one is a rollout. With one replica, a request failed during the swap in rehearsal. NIC's ports are fixed at install and routes never touch its pod.
- **Open source NGINX still reloads on endpoint changes, on both.** Scaling 3→5→3 cost a few reloads on each controller. The counts vary with how updates get batched, but they never reach zero. NGINX Plus updates upstreams without reloading, which is part of the side quest.
- **`Programmed: True` doesn't mean serving.** The Gateway said `Programmed` at 0 seconds, while its NGINX pod was still initializing. A pipeline that waits for `Programmed` and then runs smoke tests will test too early.

## What's still open

Gateway API is stable, but by the project's own words, stable "does not mean complete":
- **Timeouts and retries** are in the spec but optional to implement. NGF doesn't support them and points you to its own policies (Day 3).
- **Rate limits, authentication and upstream tuning** live in vendor policy CRDs.
- **Policy attachment** is still a pattern rather than an object, so it's hard to see from a route which policies apply to it.
- **Shared hostnames:** `allowedRoutes` chooses namespaces, not paths, and there's nothing like NIC's VirtualServerRoute path delegation (Day 2).

Quiz: 6/10 on the first attempt and 9/10 on the retake. One miss was a question I read too fast. Two were on Gateway logging and the spec details, and one was on routing. I'll take that as a sign that Gateway API's vocabulary needs more than one day to settle in.

## What's next

Day 2: routing in depth. Matches, filters, weights and redirects. Cross-namespace certificates with ReferenceGrant, compared with NIC's VirtualServerRoute delegation. A second team attaching its own routes, and gRPC with GRPCRoute.

Further reading: [Gateway API v1.0 GA](https://kubernetes.io/blog/2023/10/31/Gateway-API-GA/) · [The story of Gateway API](https://opensource.googleblog.com/2023/11/the-story-of-gateway-api.html) · [Ingress NGINX retirement](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/)

#NGINX #F5 #Kubernetes #GatewayAPI #NGINXGatewayFabric #BIGIP #LearningInPublic #DevOps
