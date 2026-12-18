# NGINX Learning Journey, Sprint 9 Day 2: Routes, Teams and Certificates

Day 2 put routing through both controllers: F5 NGINX Ingress Controller (NIC) with its VirtualServer, and NGINX Gateway Fabric (NGF) with Gateway API's HTTPRoute and GRPCRoute. Two things stood out, and they are different enough to need an image each:

1. **What a request does:** the same canary, written for each controller, sends the same request to different backends.
2. **Who configures what:** Gateway API spreads one virtual server's worth of config across teams, and troubleshooting means walking from one team's object to another's.

Each part below works as a post of its own, with its own image.

---

## Post 1: One request, two answers

![One request, two answers: the same canary on NGF and NIC](one-request-two-answers.png)

Coming from BIG-IP, an HTTPRoute looked familiar fast: it's a routing iRule written as data. The `HTTP::host`, `HTTP::path` and `HTTP::header` tests in an `HTTP_REQUEST` event become `matches`. `pool` becomes `backendRefs`. `HTTP::redirect`, `HTTP::uri` and `HTTP::header insert` become the `RequestRedirect`, `URLRewrite` and `RequestHeaderModifier` filters. It's even closer to an LTM policy with the **best-match** strategy. What you lose is logic: no variables, no data groups, nothing past the request attributes the spec lists. NGF's SnippetsFilter and njs are the way out, the same trade as leaving a policy for an iRule, going the other way.

Then I built Sprint 8's canary on both controllers: testers send `X-Canary: always` to reach v2, and everyone else is split 90/10. Four things differ, and none of them shows up as an error.

**1. Who sets the order.** Inside an HTTPRoute rule, the conditions in one match are ANDed, and several matches are ORed, all to the same backends. That's a neat way to say "header OR cookie" without repeating the action. Across rules, Gateway API doesn't care what order you wrote them in: the **most specific** match wins, across every team's routes on that hostname. NIC is **first match**, in the order you wrote. NGF does this at config time: its control plane writes the rules out already sorted, and NGINX takes the first hit.

**2. Case.** Header *names* are case-insensitive on both. Header *values* aren't treated the same:
- NGF compares Exact values **case-sensitively**. In my lab, five requests with `X-Canary: ALWAYS` all went to v1, the stable version.
- NIC's `map` compares them case-insensitively, so the same five requests all went to v2, the canary. A cookie `canary=Always` did the same.

Same YAML intent, different traffic, and nothing reports it. On NGF a `RegularExpression` match starting with `(?i)` accepts both casings: I tested that in the data plane's njs.

**3. What gets generated.** I hadn't realized NGF uses njs at all. When a path has header, query or method conditions, NGF doesn't write a `map`. It runs a **fixed njs program** that ships in the NGF image, and feeds it two generated files:
- `http.conf` says *where* a request goes.
- `matches.json` says *which conditions* it must meet.

Your YAML becomes data for that program, never code. NIC does the same job with `map` blocks in one generated file, without njs. For troubleshooting on NGF, read both files.

**4. The body wait.** The njs step routes only after the **whole request body** has arrived. That's instant for a GET and harmless for unary gRPC. A gRPC stream that keeps sending is different: client streaming, bidirectional streaming, and **gRPC server reflection**, which tools like grpcurl use to discover an API. Put a header match on a GRPCRoute, and on NGF 2.9.2 those calls hang until the client gives up. That includes calls that don't even carry the header. NIC decides from headers alone, before any body is read, so nothing hangs.

The weighted split behaved identically: 100 requests gave 87/13 on both. Each uses `split_clients $request_id`, a fresh choice per request, not sticky.

**For a migration:** before moving a canary from NIC to NGF, test the header values your clients really send, in every casing, and every streaming gRPC method behind a header match.

#NGINX #F5 #Kubernetes #GatewayAPI #NGINXGatewayFabric #njs #gRPC #BIGIP #LearningInPublic

---

## Post 2: Walking the chain

![Walking the chain: one HTTPS route, three teams](walking-the-chain.png)

With NIC, one VirtualServer held a host's name, certificate, routes and upstreams: one object, one owner. Gateway API splits that across teams:
- The **platform team** owns the Gateway and its listeners.
- **App teams** own their routes.
- The **security team** can keep the certificate in its own namespace and grant access to it with a ReferenceGrant.

The objects find each other **by names that teams have to share**: Gateway name, `sectionName`, Secret name and namespace. That makes the names an interface between teams, and a choke point for both administration and troubleshooting.

The lab made it concrete. HTTPS answered every client with a TLS alert:
- The transit team's route said `InvalidListener`, yet nothing in the route was wrong.
- The platform team's listener said `RefNotPermitted`.
- The cause was a missing ReferenceGrant in the security team's namespace, and only the security team could fix it.

One object in a third namespace fixed a symptom two hops away.

So troubleshooting becomes **walking the chain**:
1. Read the route's status, per parent.
2. Follow `parentRefs` to the Gateway, and read *that listener's* conditions.
3. Follow each reference (certificates, backends) into its namespace.
4. Look there for the grant.

The same walk explains a `500` on a backend in another namespace. One catch: a condition holds one reason, so fixing the first problem may reveal the next.

What I like: these hand-offs used to be tickets and tribal knowledge. Here they're objects with status you can read, script and alert on. What it costs: you need conventions and tooling around them. What I've seen teams use to keep the chain short:
- **Certificates next to the Gateway:** cert-manager can issue straight into the Gateway's namespace, so there's no grant to manage.
- **A listener per team:** with a ListenerSet, a team owns its hostname and certificate end to end.
- **Labels, not names:** `allowedRoutes` selects on a team label, so onboarding a team means labelling a namespace.
- **Guard rails:** admission policy for hostnames and paths, and alerts on route and listener conditions.

Admission policy matters more than I expected. `allowedRoutes` decides which **namespaces** may attach routes, not which **paths** they may claim:
- On a shared hostname, another team's more specific path silently takes your traffic.
- An identical path goes to whichever route is older.
- Both routes report `Accepted`.

NIC's VirtualServerRoute delegated by path and marked an overreaching route `Invalid`. Gateway API leaves that rule to you.

NIC avoids the chain by copying instead. A VirtualServer's TLS Secret must be in its own namespace, so every team that terminates TLS holds its own copy of the key to protect and rotate. There are fewer hops to walk, and more secrets to manage.

For BIG-IP people, the attachment direction flips. On BIG-IP, the virtual server's owner attaches the client SSL profile and the policies. In Gateway API, the route attaches itself through `parentRefs`, and the listener owner and the certificate owner each have to opt in.

Smaller notes from the day:
- **HTTP to HTTPS is a route of its own,** attached only to the HTTP listener. Unlike NIC's one `tls.redirect` flag, Gateway API's redirect can set the port, which mattered in a lab where HTTPS isn't on 443.
- **Neither controller offers HTTP/3** in these versions. NGINX in both images is built with the HTTP/3 module, but neither the Gateway API spec nor NIC's own resources give you a way to turn it on. HTTP/3 stays in front of the cluster.

Quiz: 9/10. The miss was on a redirect detail, fittingly.

**What's next:** Day 3 covers policies. NGF's policy objects against NIC's Policy resource and annotations, timeouts and retries (in the Gateway API spec, but not supported by NGF), and the sprint's final lab.

#NGINX #F5 #Kubernetes #GatewayAPI #NGINXGatewayFabric #PlatformEngineering #BIGIP #LearningInPublic
