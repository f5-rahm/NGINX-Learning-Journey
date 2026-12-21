# NGINX Learning Journey, Sprint 9 Day 3: Everything's a CRD. Who Holds the Pen?

![Everything's a CRD. So who holds the pen? Seven rungs from standard Gateway API to the pod spec](who-holds-the-pen.png)

Day 2 made routing standard. Day 3 covered everything around it: body sizes, rate limits, sign-in, timeouts, upstream health. Gateway API defines **how** an implementation attaches that kind of behavior, but not the behavior itself. So on NGINX Gateway Fabric (NGF), most of Day 3 lived in NGF's own `gateway.nginx.org` resources.

One thing to clear up first: Gateway API isn't "native Kubernetes" either. HTTPRoute is a CRD, exactly like RateLimitPolicy. The real difference is **who defined the object** (the Gateway API project or F5), and **who gets to write it** in your cluster. Each Day 3 requirement landed on one rung of that ladder.

## What NGF gives you on top of the standard

NGF's extensions are typed, validated objects, not annotations. Each one turns into an NGINX directive you'd recognize, in its own include file:

- **ClientSettingsPolicy:** body size and client keepalive. It's **inherited**: the platform team puts a 3 MB default on the Gateway, and the fares team raises it to 8 MB on their route. NGF doesn't merge anything itself. It writes the Gateway's policy into the `server` block and the route's into each of the route's `location`s, and lets NGINX's own inheritance decide. A 6 MB upload got `413` on `/` and `200` on `/fares`.
- **RateLimitPolicy:** Sprint 5's `limit_req`, the same fields as NIC's `rateLimit` Policy. It writes `limit_req_zone` at the http level, plus `limit_req … burst nodelay` and a `429` status per location. 25 requests at once: 11 × `200`, 14 × `429`.
- **AuthenticationFilter:** Basic and API key in open source, JWT and OIDC with NGINX Plus. Basic becomes `auth_basic`, with the htpasswd Secret written into the data plane.
- **AccessPolicy:** allow and deny by IP. **ProxySettingsPolicy:** timeouts and buffering. **UpstreamSettingsPolicy:** load-balancing method, keepalive to the pods, and passive health. **ObservabilityPolicy:** tracing. **WAFPolicy:** F5 WAF for NGINX, with Plus.
- **SnippetsFilter / SnippetsPolicy:** raw NGINX where no field exists. They're off until the platform team switches them on with Helm.

What I liked most is the **status reporting, on both sides**. Each policy reports `Accepted` and `Programmed` for every Gateway it reaches. NGF also writes a condition on the **target**: the fares route showed `RateLimitPolicyAffected=True`. That matters because of the next point.

## The pen moved

**Attachment direction flips.** On NIC, a VirtualServer **names** its Policies in `policies:`. The route owner opts in, and the route's YAML shows what applies. On NGF, a policy **points at** the route with `targetRef`. The route's YAML never mentions it, and only its status does. On BIG-IP, the virtual server lists every profile, policy and iRule that applies to it. On NGF there's no single list: what applies to a route is its spec, plus every policy that targets it. Read both.

Filters work the other way round. An AuthenticationFilter is **named by the rule** (`ExtensionRef`), so the route owner opts in, as on NIC.

**UpstreamSettingsPolicy targets the Service, not a route.** NGF builds one upstream per Service and port on each Gateway, so whoever owns the Service sets passive health for **every** route that uses it. On NIC, each VirtualServer has its own upstreams and its own settings.

**The standard has a header `remove`.** Basic auth passes the password on to the app: Base64, not encryption, on both controllers. On NGF, a standard RequestHeaderModifier `remove: [Authorization]` on the same rule fixes it. NGINX checks the password in the access phase, then drops the header before proxying. NIC's field can only **set** a header, so there "remove" means setting it to an empty value. Same directive underneath, but the standard has the cleaner API.

## Where neither the standard nor NGF has a field

HTTPRoute has standard `timeouts` and `retry` fields. NGF 2.9 **accepts** the route, **ignores** the fields, and **says so**: `Accepted=True`, `UnsupportedField: … Forbidden: Timeouts`. That's the honest way to have a gap. But a 9-second request still got its `200`, so read the conditions, not only "applied".

So I used NGF's ProxySettingsPolicy with `read: 5s`, and Sprint 8's numbers came back on a different controller:
- **`proxy_read_timeout` is per try.** NGINX retries timeouts on the next pod by default (`proxy_next_upstream error timeout`), so three slow pods turn a 5-second timeout into a `504` after **15 seconds**.
- **A `500` isn't a failure.** One pod answering `500` to everything got about half the traffic, not a third. With `random two least_conn` (NGF's default), a pod that fails instantly has no open connections, so it wins most of the comparisons it's in. A fast-failing pod attracts traffic.

Both fixes are `proxy_next_upstream` directives, and **NGF has no typed field for them**. NIC does (`next-upstream`, `next-upstream-timeout`). On NGF they go into a SnippetsFilter: `http_500` in the retry list, plus `proxy_next_upstream_timeout 5s`. With those, the `504` came after **5 seconds** instead of 15. With an UpstreamSettingsPolicy benching a failed pod for 30 s, the broken pod was tried **once** in 60 requests.

The snippet gate is good design. A snippet is NGINX text that NGF copies in without understanding it. Anyone who can create one in their namespace changes NGINX for their routes, and one bad snippet stops the config from loading for **every** team on the Gateway. So it's off by default, and only whoever controls the control plane's Helm values can switch it on. It took about 20 seconds, restarted only the control plane, and the data plane pod stayed up. The cost: no validation, no portability, and no guarantee your directives don't clash with NGF's own.

## The bottom rung isn't a CRD

The last requirement was zero downtime during a rolling restart, and no controller can provide that. With no readiness probe and no `preStop`, and with that 30-second `failTimeout` in place, a restart under load gave **3,446 × `502` and 355 × `200`**. Each new pod refused one connection while it was starting, and got benched for 30 seconds. Meanwhile the old pods were leaving, until NGINX had no live upstream left and answered `502` instantly. Passive health made a broken rollout worse. The fix is the same as in Sprint 8, in the pod spec: a readiness probe and a `preStop` sleep.

One correction to my own expectations: I expected the second slow request to get an instant `502`, as in Sprint 8. It got another 15-second `504`. NGF writes no `max_fails` by default, so NGINX's 10-second `fail_timeout` applies. Tries 5 seconds apart never have all three pods benched at once: the first pod is back just as the last one fails. Sprint 8's 30 s `fail-timeout` is what made that `502` reliable.

## Sprint 9 in three lines

1. **Day 1:** NIC splits configuration by protocol. Gateway API splits it by **owner**, and its CRDs are shared cluster-wide rather than owned by one controller.
2. **Day 2:** the same canary YAML can send traffic to different places on each controller (case, precedence, njs). A team's config is now a chain of names other teams have to share.
3. **Day 3:** everything is a CRD. What matters is who defined it, who can write it, and where you'll see it: in the route's spec, or only in its status.

The NGINX underneath didn't change. Per-try timeouts, `500`s that aren't failures, and pod-spec downtime behaved the same under both controllers. What changed is who holds the pen.

Quiz: 8/10. Sprint lab: 4 of 12 requirements on the first run, 12/12 on the second. Next week: the side quest. NGINX Plus on both controllers side by side, then the Gateway API Inference Extension for routing AI inference requests.

#NGINX #F5 #Kubernetes #GatewayAPI #NGINXGatewayFabric #PlatformEngineering #BIGIP #LearningInPublic
