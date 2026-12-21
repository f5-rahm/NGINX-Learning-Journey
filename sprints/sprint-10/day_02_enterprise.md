# Sprint 10 &bull; Day 2 (Optional) Enterprise Extension: Active Health Checks and a Pair That Shares State
**Day:** Optional, after Day 2  
**Estimated Time:** 35 Minutes (10 concepts, 3 setup, 22 hands-on)  
**Theme:** On Day 2 NGINX only learned a server was broken when a customer's request failed on it, and the two edge nodes knew nothing about each other. NGINX Plus adds **active health checks**: probes NGINX sends on its own, judged by a `match` block, the closest thing to a BIG-IP monitor with a receive string. It also adds **`zone_sync`**, which lets the pair share runtime state, so a customer's cart stays on the same shop copy after a failover. You'll also see what Plus still leaves to you.

> **Needs:** the Day 2 lab up (`./lab.sh up d2`), and your NGINX Plus license at `~/plus/license.jwt` ([`docs/nginx-plus-lab.md`](../../docs/nginx-plus-lab.md)). The extension works whether or not you finished Day 2's keepalived changes.

---

## 1. Concepts to Understand (10 Minutes)

### 1.1 Active Health Checks
`health_check` in a `location` that proxies to an upstream with a `zone` makes every worker probe every server in the background:

| Parameter | Default | Meaning |
| :--- | :--- | :--- |
| `interval=` | 5s | Time between probes |
| `fails=` / `passes=` | 1 / 1 | Consecutive failures to mark a server `unhealthy`, successes to bring it back |
| `uri=` | `/` | What to request |
| `match=` | status 2xx/3xx | A `match` block: `status`, `header` and `body` conditions, **all** of which must hold |
| `mandatory` | off | A server added by a reload or the API starts `checking` and gets no traffic until it passes a first probe |
| `persistent` | off | With `mandatory`: keep a server's health state across a reload instead of re-checking from scratch |

* A `match` block with `body ~ "^OK"` is the receive string. A server whose `/healthz` answers 200 with `DEGRADED` is up for TCP and for a status check, and `unhealthy` for this one.
* Passive checks (`max_fails`) still run alongside. They judge real traffic, which the probes don't see.
* The probe results are per node: each NGINX instance probes for itself.

### 1.2 Sharing State Between Nodes: `zone_sync`
A `stream` server with `zone_sync` and a list of `zone_sync_server` peers connects the nodes over TCP and replicates shared-memory zones marked **`sync`**: `sticky learn` sessions, `limit_req` state (Sprint 5), `keyval` zones (Sprints 3 and 5). What it does **not** replicate:
* **Upstream state changed through the API** (`drain`, `down`, weights, servers added): each node's API changes only that node.
* **Health check results**: each node probes on its own.
* **Connections**: Day 2's mirroring answer still stands.
* **Configuration**: for that, Plus has the `nginx-sync` package (`nginx-sync.sh` pushes the configuration from a primary node to its peers over SSH, tests it, and reloads them). For VRRP, Plus has `nginx-ha-keepalived` (keepalived with an `nginx-ha-setup` wizard). Both are installed from the Plus package repository, which this lab doesn't use, so they're concepts only here.

### 1.3 Open Source vs Plus, for the Pair
| Need | Open source (Day 2) | Plus |
| :--- | :--- | :--- |
| Notice a broken server before customers do | No: passive only | `health_check` + `match` |
| A server that answers 200 but isn't healthy | Invisible | `match` on status, headers and body |
| New server gets traffic only after it's proven | No | `mandatory` (+ `persistent`) |
| Ease a recovered server back in | No | `slow_start=30s` on the `server` |
| Same cart after a failover | `hash $cookie_...` only (no learning) | `sticky learn ... sync` + `zone_sync` |
| Take a server out gently | Edit the config and reload | API `drain`: existing sessions stay, new ones go elsewhere |
| Keep both nodes' configs equal | Your tooling | `nginx-sync` package |

---

## 2. Lab Setup (3 Minutes)

```bash
# host, lab/
./lab.sh plus up
```
The first run builds `s10-ha-plus:local` (your `$PLUS_IMAGE` + keepalived), about 20 seconds. `plus up` **replaces** the open source nodes: `s10-lb1`/`s10-lb2` are removed, and `s10-plb1`/`s10-plb2` start with the same hostnames (`lb1`, `lb2`), addresses and keepalived files (`work/d2/keepalived-*.conf`), running NGINX Plus with `work/plus/d2.conf` (copied from `plus/d2.conf` the first time). **Expected:** `[ok] s10-plb1 running`, `[ok] s10-plb2 running`, `[ok] virtual IP on: lb1` (or lb2).

| | Open source (Day 2) | Plus (today) |
| :--- | :--- | :--- |
| Nodes | `s10-lb1`, `s10-lb2` (`s10-ha:local`) | `s10-plb1`, `s10-plb2` (`s10-ha-plus:local`) |
| NGINX config | `work/d2/nginx.conf` | `work/plus/d2.conf` |
| keepalived | `work/d2/keepalived-lb1.conf`, `-lb2.conf` | The same files |
| API | none | `127.0.0.1:8085` **inside each node**, `api write=on`: `papi PATH` (node lb1) or `PLUS_NODE=lb2 papi PATH` |

`./lab.sh plus reload` reloads both Plus nodes. `./lab.sh plus down` brings the open source nodes back.

---

## 3. Hands-on (22 Minutes)

### 3.1 A Health Check With a Receive String (7 min)
In `work/plus/d2.conf`, in the `http` block, before `upstream shop {`, add a `match` block:
```nginx
    # file: lab/work/plus/d2.conf (http block, before upstream shop)
    # What a healthy shop copy answers on /healthz
    match shop_ok {
        status 200;
        body ~ "^OK";
    }
```
and in the **`:80` server**, in `location /`, after `proxy_pass http://shop;`:
```nginx
            # file: lab/work/plus/d2.conf (server listening on 80, location /)
            health_check interval=2 fails=2 passes=2 uri=/healthz match=shop_ok;
```
```bash
# host, lab/
./lab.sh plus reload; sleep 5
shop set copy=shop-2 health=degraded > /dev/null
curl -s http://10.60.0.20:9002/healthz
sleep 5
papi /http/upstreams/shop | python3 -c 'import json, sys
for p in json.load(sys.stdin)["peers"]: print(p["server"], p["state"], p["health_checks"], "requests", p["requests"])'
```
**Expected:** shop-2's `/healthz` answers `DEGRADED` with status 200. In the API, `10.60.0.20:9002 unhealthy` with `'last_passed': False`, and the other two `up`. Now send traffic through the virtual IP and see where it goes:
```bash
# host, lab/
load 60 / 5 | tail -3
papi /http/upstreams/shop | python3 -c 'import json, sys
for p in json.load(sys.stdin)["peers"]: print(p["server"], p["state"], "requests", p["requests"])'
```
**Expected:** 60 × `[200]`. shop-2's `requests` didn't move (the probes don't count as requests in the API), and the other two shared the 60. `vip` tells you which node handled them: the other node's counters (`PLUS_NODE=lb2 papi ...`) didn't move, but its probes marked shop-2 unhealthy too.

<details>
<summary>On Day 2, what would open source have done with shop-2 answering "DEGRADED"?</summary>

Nothing: open source has no probes, and `/healthz` isn't customer traffic. If shop-2's real responses were still 200s, passive checks would never mark it, and customers would get whatever "degraded" means for this application. A 200 with a bad body is exactly what a status-only check (or a TCP check) can't see. On BIG-IP, an HTTP monitor with a receive string would catch it, and so does `match`.
</details>

Put shop-2 back: `shop set copy=shop-2 health=ok`. Within 4 s (two passes) it's `up` again.

### 3.2 Carts That Survive a Failover (9 min)
The shop sets a `kestrel_cart` cookie on `/cart`. Make NGINX learn which copy created each cart. In `work/plus/d2.conf`, in `upstream shop`, after the `server 10.60.0.20:9003;` line:
```nginx
        # file: lab/work/plus/d2.conf (upstream shop)
        # A customer's cart stays on the copy that created it: learn the cookie the shop sets
        sticky learn create=$upstream_cookie_kestrel_cart lookup=$cookie_kestrel_cart
                     zone=carts:1m;
```
```bash
# host, lab/
./lab.sh plus reload; sleep 1; vip
rm -f temp/jar; r /cart -c temp/jar | grep '"copy"'
for i in 1 2 3; do r /cart -b temp/jar | grep '"copy"'; done
```
`-c` saves the cookie, `-b` sends it. **Expected:** the same copy four times. Now fail over. Stop the node that `vip` named (here `s10-plb1` for lb1; use `s10-plb2` if lb2 holds it):
```bash
# host, lab/
docker stop -t 0 s10-plb1; sleep 6; vip
for i in 1 2 3; do r /cart -b temp/jar | grep '"copy"'; done
docker start s10-plb1
```
**Expected:** the other node now holds the address, and the cart goes to **different copies** (round robin). The other node never learned this cart. Share the sessions between the nodes. In `work/plus/d2.conf`, between the `mgmt { ... }` block and `http {`, add:
```nginx
# file: lab/work/plus/d2.conf (main context, before http)
# The two nodes share state over TCP port 9000: here, the sticky sessions
stream {
    server {
        listen 9000;
        zone_sync;
        zone_sync_server 10.60.0.11:9000;
        zone_sync_server 10.60.0.12:9000;
    }
}
```
and in the `sticky learn` line, change `zone=carts:1m;` to `zone=carts:1m sync;`. Reload:
```bash
# host, lab/
sleep 5; ./lab.sh plus reload
```
**Expected:** `nginx -t` passes, but at least one node prints `reload refused, the old configuration is still running: ... the "sync" flag of shared memory zone "carts" had previously a different state`. (A node you restarted since the last reload accepts it: its zone was created fresh.)

<details>
<summary>nginx -t said the file is fine. Why can the reload still fail, and what's running now?</summary>

`nginx -t` checks the file on its own. It can't know what the **running** master already has in shared memory. On reload, the master tries to reuse every existing zone with the same name, and some properties of a zone (its size for some zone types, its `sync` flag) can't change in place. The master logs `[emerg]`, keeps the **old** configuration, and the old workers keep serving. Nothing breaks, but nothing changes either, and only the error log says so. `lab.sh` reads the error log after every reload for this reason. In production, check the reload result, not just `nginx -t`.
</details>

A new zone name makes a new zone: change `zone=carts:1m sync;` to `zone=shared_carts:1m sync;`, then:
```bash
# host, lab/
./lab.sh plus reload; sleep 2; vip
rm -f temp/jar; r /cart -c temp/jar | grep '"copy"'
for i in 1 2; do r /cart -b temp/jar | grep '"copy"'; done
```
**Expected:** both nodes reloaded, and the same copy three times. Stop the node holding the address (from `vip`), then:
```bash
# host, lab/
sleep 6; vip
for i in 1 2 3; do r /cart -b temp/jar | grep '"copy"'; done
PLUS_NODE=lb2 papi /stream/zone_sync
```
Use the surviving node's name in `PLUS_NODE=`. **Expected:** the **same copy** as before the failover, three times. `zone_sync` shows `"shared_carts": {"records_total": 1, ...}`: the session reached the other node before you stopped the first one. Start the stopped node again (`docker start s10-plb1` or `s10-plb2`).

### 3.3 Drain a Server, on One Node (6 min)
Take shop-1 out of service gently, through the API of the node that holds the address (`vip`; here lb2):
```bash
# host, lab/
vip
docker exec s10-plb2 curl -s -X PATCH -d '{"drain":true}' http://127.0.0.1:8085/api/10/http/upstreams/shop/servers/0; echo
for i in 1 2; do r /cart -b temp/jar | grep '"copy"'; done
for i in 1 2 3 4; do r /cart | grep '"copy"'; done
PLUS_NODE=lb2 papi /http/upstreams/shop | python3 -c 'import json, sys
for p in json.load(sys.stdin)["peers"]: print(p["server"], p["state"])'
PLUS_NODE=lb1 papi /http/upstreams/shop | python3 -c 'import json, sys
for p in json.load(sys.stdin)["peers"]: print(p["server"], p["state"])'
```
Server `0` is `10.60.0.20:9001` (`papi /http/upstreams/shop/servers` lists the IDs). **Expected** (if your cart is on shop-1): the existing cart still goes to shop-1, the four new customers (no cookie) go to shop-2 and shop-3 only, the holder shows `10.60.0.20:9001 draining`, and **the other node shows it `up`**.

<details>
<summary>zone_sync shared the cart sessions. Why didn't it share the drain, and what happens if you fail over now?</summary>

`zone_sync` replicates zones marked `sync` (sticky sessions, limits, keyvals). The upstream's runtime state (drain, down, weights, servers added through the API) is local to each node. After a failover, the other node sends new customers to shop-1 again, and the maintenance window you thought you had is gone. Run every API change against **every** node, from automation that knows the node list, or make the change in the configuration and push it to both (`nginx-sync`). BIG-IP's config sync has no NGINX Plus equivalent that covers runtime API changes.
</details>

Undo it on the node you changed: `docker exec s10-plb2 curl -s -X PATCH -d '{"drain":false}' http://127.0.0.1:8085/api/10/http/upstreams/shop/servers/0`.

---

## 4. Debrief

### What Plus Changed
* Probes from NGINX itself, judged by status, headers **and body**, with `mandatory`/`persistent` for servers that must prove themselves first.
* `zone_sync`: the pair shares sticky sessions (and limits and keyvals), so a failover doesn't scatter carts.
* A gentle drain through the API. Each node has its own API, though, and API changes aren't synced.

### In BIG-IP Terms
* `health_check` + `match` ≈ an HTTP monitor with send and receive strings, run by each node independently.
* `sticky learn` ≈ cookie persistence learned from the server's cookie. `sync` + `zone_sync` ≈ persistence mirroring.
* API `drain` ≈ a pool member set to disabled (existing persistent sessions continue). On BIG-IP the change syncs to the peer. On NGINX Plus it doesn't.

### Quiz
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=10&day=2&pool=enterprise**

Clean up: `./lab.sh plus down` (brings the open source nodes back).
