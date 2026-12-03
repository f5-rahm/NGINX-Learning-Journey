# NGINX Learning Journey, Sprint 8 Day 2: Applied Is Not Working

On Day 1, a standard Kubernetes Ingress said "this host and path go to that Service", and F5 NGINX Ingress Controller turned it into NGINX configuration. Day 2 was about everything an Ingress *can't* say, and about the migration many teams are facing this year: moving from the retired community Ingress-NGINX to F5's controller. The lesson of the day fits in one line: **`kubectl apply` succeeding tells you almost nothing.**

![Three ways to be wrong: what a VirtualServer mistake costs depending on which check catches it, and why an applied Ingress-NGINX manifest isn't a working one](three-ways-to-be-wrong.png)

## The Ingress object is tiny; annotations carry the rest

The Ingress schema has hosts, paths, a backend Service and TLS Secrets, and the API is feature-frozen. Rewrites, timeouts, rate limits, allow-lists: all of it goes into **annotations**, free-form strings the API server stores without reading. Each controller reads its own keys (`nginx.org/*` for F5's) and ignores the rest.

That's the trap in a migration. I applied a manifest written for Ingress-NGINX (regex path with a rewrite, an office-only allow-list, 2 requests per second, a 5-second timeout, a header added by a snippet) to F5's controller unchanged. The event said `Normal AddedOrUpdated`. **None of the five intentions happened**: the regex became a literal path, the allow-list and rate limit were gone, the timeout stayed at the 60-second default. No warning, because the controller can't warn about keys it doesn't know.

The translations look deceptively close (`use-regex` becomes `nginx.org/path-regex`, `whitelist-source-range` becomes an `accessControl` Policy), so a search-and-replace on the prefix migrates nothing. Two details bit even with the right names:
- **Rate limits.** Ingress-NGINX always rejected excess requests immediately. F5's `limit-req-burst` without `limit-req-no-delay` *queues* them instead, so my 16 quick requests all got through, just slower.
- **A rateLimit Policy can't be attached to an Ingress.** The controller warns, and then the whole host answers `500`. On an Ingress you use the `nginx.org/limit-req-*` annotations; Policies of that type belong on VirtualServers.

One thing F5's controller does refuse loudly: **snippets.** Raw NGINX configuration in an annotation is off by default, and an Ingress that uses one is rejected. That's deliberate: annotation injection was at the root of 2025's "IngressNightmare" vulnerabilities in Ingress-NGINX.

## F5 built a tool for exactly this

F5 publishes the **NGINX Ingress Migration Tool**: https://kubernetes.nginx.org/ingress-nginx-migration.html. Paste an Ingress-NGINX manifest into the page and it shows the F5 equivalent; a command-line version (`nic-migrate`, currently Beta) runs the same engine over a directory or a live cluster and can generate VirtualServers and Policies, or Ingresses with `nginx.org/*` annotations. It's based on Ingress-NGINX's final release (v1.15.1) and F5's controller 5.8.0.

I read its mapping rules against the traps I'd just found by hand, and it knows them: it keeps rate limits off Ingresses as Policies, sets `no-delay` to keep Ingress-NGINX's behavior, flags Lua-era directives like `more_set_headers` that would break the reload for every resource, and names what has no equivalent instead of dropping it. It's the right first step. It doesn't replace the last step, which is testing how the traffic behaves.

## Typed resources: VirtualServer, VirtualServerRoute, Policy

F5's own resources replace annotation strings with typed, validated fields: upstreams with their own load-balancing, timeouts and failure settings; routes that pass, proxy, redirect or return; reusable **Policies** (access control, rate and connection limits, auth, mTLS, CORS...). **VirtualServerRoute** delegates a path to another team in its own namespace, like handing a tenant part of a site.

## When NGINX's config is checked, and what a mistake costs

This was the biggest difference from BIG-IP. There are three outcomes, decided at two different moments:

1. **Refused at `apply`**: the API server checks the resource against its schema. `port: eighty` is refused, nothing is stored, the site keeps running. Like tmsh rejecting a command.
2. **Warning**: stored and applied, with something missing. A route pointing at a Policy that doesn't exist answers `500` (it fails closed), and the other routes keep working. A missing TLS Secret makes that host refuse the TLS handshake while HTTP keeps redirecting to it.
3. **Invalid**: stored, then rejected by the controller. A typo in one route's upstream name, and **the whole host's configuration is removed.** HTTPS fails at the handshake and HTTP gets the default server's 404.

On BIG-IP, and in plain NGINX, a bad change fails safe: the old configuration keeps running. Here, the API server *is* the source of truth and already holds the bad version, so there's no "last good config" for the controller to fall back to. That's what git is for. And `kubectl apply --dry-run=server` only catches the first kind of mistake. The real check is a staging controller and `STATE Valid`.

Delegation limits the damage, with a twist: when the fares team's VirtualServerRoute was ignored because of a bad subroute, its paths didn't fail. They **fell through to the parent's `/` route** and were answered by the wrong application.

## Where the private key ends up

A Kubernetes TLS Secret is base64, which is an encoding, not encryption. In this lab, etcd held the private key in plain text. The controller's service account can read Secrets in every namespace by default, and the controller writes the certificate and key as one PEM file inside its pod, which lives on the node's disk. In production that means a secrets manager or cert-manager as the source of truth, etcd encryption at rest with a KMS, tight RBAC on Secrets, and treating the controller's nodes as a key-holding tier, the way we've always treated the BIG-IP itself.

Quiz: 7 out of 10, and the misses lined up with the day. An `nginx.org` annotation name (close to the Ingress-NGINX one, but not the same), the response to a missing Policy (`500` on that route only), and `port: eighty` (refused by the API server, never stored).

## What's next

Day 3: traffic splitting and header-based routing on VirtualServers, and what it takes to roll out a new version under load without a single error. Plus the NGINX Plus side quest, where endpoint and weight changes stop costing reloads.

#NGINX #F5 #Kubernetes #Ingress #IngressNGINX #BIGIP #LearningInPublic #DevOps
