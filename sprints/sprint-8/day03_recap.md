# NGINX Learning Journey, Sprint 8 Day 3: Zero Downtime Lives in the Pod Spec

On BIG-IP, a deployment is something the operator does to a pool: disable a member, let its connections drain, swap it, enable it. In Kubernetes nobody asks the load balancer. Pods are replaced on their own schedule, and F5 NGINX Ingress Controller finds out after the fact. Day 3 was about what that does to traffic, and about canaries, the other reason two versions of an app end up running side by side.

![The Sprint 8 reference solution: declared objects on the left, the controller in the middle, running pods on the right, tagged with the ten requirements](solution-map.png)

## A canary is a branch, and each branch is its own location

A VirtualServer route can hold weighted **splits** or ordered **matches** (on a header, cookie, query argument or a short list of variables). Matches work like an LTM policy with a first-match strategy: conditions within a rule must all hold, the first rule in the list wins, and anything left falls back to the route's own action or split. They also nest, so beta-cookie users can get their own 50/50 while everyone else gets 90/10.

The details that matter in production:
- **Splits are random per request.** The controller generates `split_clients $request_id`, so nothing about the user goes into the choice. The same user gets v1, then v2, then v1, and one page load can mix versions. A canary that sticks to a user needs a cookie or header in `matches`, and since anyone can set one, it's opt-in, not access control.
- **Matching is case-insensitive, and there are no regular expressions.** Each condition becomes an NGINX `map` on a quoted string, so `X-Canary: ALWAYS` is a canary too, and a leading `!` negates.
- **Each branch is a separate internal location** with its own proxy settings. The public location only dispatches. So an upstream's timeouts and retry rules apply only to the branches that use it. When I set a 5-second timeout on v1 only, one request in five ignored it, because it had gone to v2.
- **Weights must add up to 100.** If they don't, the VirtualServer is Invalid, and, as Day 2 showed, an Invalid VirtualServer takes down the whole host. A typo in a canary weight can take down `/`.

## 379 errors, then 1, then 0

The test: a rolling restart of three pods while three loops send slow POSTs. The app takes 3 seconds to start and exits the moment it gets SIGTERM.

With no protection: **379 of 864 requests answered `502`**. I expected the cause to be requests sent to pods that weren't listening yet, or had already exited. The controller's log said something else: **375 `no live upstreams`, 12 `Connection refused`, 3 `prematurely closed`.**

A refused connection is retried on another pod, even for a POST, because nothing was sent yet. That costs almost nothing. The damage came from the controller's default `max_fails=1 fail_timeout=10s`: each refused connection takes the pod out of rotation for 10 seconds. During a rolling restart, the pods that refused while starting and the pods that already exited soon covered every endpoint. From then on NGINX didn't try anything and answered `502` to every request, GET or POST, until a 10-second penalty expired. A dozen refusals became hundreds of errors.

Then the fixes, one at a time:
- **A readiness probe:** new pods get traffic only after `/healthz` answers. Down to **one `502`**, a POST cut off mid-request when its old pod exited. NGINX never resends a non-idempotent request it already sent, which is why a GET-only test would have called this rollout clean. A request or two also hung until the client gave up after 5 seconds. NGINX would have retried them, but only after its own 60-second timeout, and it logged them as `499` (client closed), not as errors.
- **A `preStop` sleep of 5 seconds:** **613 of 613 answered `200`.** Kubernetes marks the endpoint terminating and starts the `preStop` hook at the same moment, and sends SIGTERM only after the hook finishes. Those 5 seconds cover the endpoint update, the controller's 2-second batch window and the reload.

The `preStop` sleep is BIG-IP's "disable the member and wait", but it's a fixed wait, not a drain. Nothing watches the connection count. A request still running when SIGTERM arrives dies with the pod, so the app should still finish its in-flight requests on SIGTERM, all within `terminationGracePeriodSeconds`.

And the cost: open source NGINX reloads on every endpoint change. Each replaced pod is added, marked terminating and removed, so a rolling restart of three pods meant about nine reloads. One afternoon of these experiments came to **94**.

## A 500 isn't a failure, and a timeout isn't one try

**The half-broken pod:** one pod answered `500` to everything but its health check. Kubernetes kept it in the Service, and NGINX kept sending it about a third of v1's traffic. `max_fails` didn't help, because by default only connection errors and timeouts count as failures. Adding `http_500` to `next-upstream` makes NGINX retry the request elsewhere *and* count the failure. With a 30-second `fail-timeout`, the broken pod got exactly one of the next 60 requests. That's a passive circuit breaker, with the limits you'd expect: a POST that hits the broken pod still gets its 500, and every 30 seconds one real user request is spent finding out whether the pod has recovered.

**The 5-second timeout that took 15:** NGINX timed out on one pod, retried on the second, then the third, because the controller leaves `next-upstream` retries unlimited (`proxy_next_upstream_tries 0`). The worst case grows with the replica count. On BIG-IP you'd decide retries explicitly in an iRule. Here they're on by default, and you bound them with `next-upstream-tries` or `next-upstream-timeout`.

## The sprint lab

Copperline Transit's whole edge is in the diagram above: TLS with a redirect, a delegated path for the fares team with its own rate limit, the canary, basic auth that keeps credentials away from the app, the 5-second guarantee, a rollout with no errors, the half-broken pod, and no version in the `Server` header. Parts of it were a struggle, and I'll come back to this sprint once the journey is done. Ingress, whether F5 NGINX Ingress Controller or NGINX Gateway Fabric, is where I expect to spend much of the next year.

Quiz: 9 out of 10.

## What's next

Sprint 9: NGINX Gateway Fabric and the Gateway API, which Kubernetes is moving toward as the successor to Ingress. The NGINX Plus side quest for this sprint, where endpoint and weight changes stop costing reloads and active health checks replace the passive breaker, moves to that week as well.

#NGINX #F5 #Kubernetes #Ingress #BIGIP #ZeroDowntime #LearningInPublic #DevOps
