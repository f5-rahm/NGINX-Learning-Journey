# Sprint 10 &bull; Day 2: Survive: Failover, Connection Reuse and Failing Gracefully
**Day:** 2 of 3  
**Estimated Time:** 120 Minutes (35 concepts, 5 setup, 65 activities, 15 quiz)  
**Theme:** A BIG-IP pair is a product feature: device trust, config sync, traffic groups, connection mirroring, HA groups. NGINX has none of it built in. You assemble high availability from parts: **keepalived** moves an address between two NGINX nodes with VRRP, your tooling keeps their configurations equal, and nothing carries a connection across. Today you build Kestrel Outfitters' edge pair, measure what a failover costs, catch the failure keepalived doesn't see on its own, and then work on the other side of the edge: reused upstream connections, the race that turns a backend's idle timeout into 502s, and timeouts and error pages that fail fast and politely.

> **This day stands alone.** `./lab.sh up d2` starts everything. You need nothing from Day 1.

---

## 1. Concepts to Understand (35 Minutes)

### 1.1 What a BIG-IP Pair Does That NGINX Doesn't
| BIG-IP HA feature | NGINX open source | What you use instead |
| :--- | :--- | :--- |
| Device trust and device groups | None: two NGINX processes don't know about each other | Nothing to configure. Each node is standalone. |
| ConfigSync | None | Your deployment tooling pushes the same files to both nodes (git, Ansible, CI). NGINX Plus offers `nginx-sync.sh` (the extension). |
| Floating traffic group (virtual and self IPs) | None | **keepalived** (VRRP) moves a virtual IP between nodes |
| Failover detection (network and serial heartbeat, HA groups, gateway fail-safe) | None | keepalived's VRRP adverts, plus `track_script` / `track_interface` |
| Connection and persistence mirroring | **None.** Open connections die with the node. | Clients retry. NGINX Plus `zone_sync` shares some state (sticky sessions, limits, keyvals), but never connections. |

The edge pair is therefore two independent NGINX instances that share an address, not a cluster.

### 1.2 VRRP With keepalived
* Both nodes run keepalived in the same **virtual router** (`virtual_router_id`). The node with the highest **priority** becomes **MASTER**, adds the virtual IP to its interface, and sends a **gratuitous ARP** so the network learns the new MAC address. The other node stays **BACKUP**.
* The MASTER sends an **advertisement** every `advert_int` seconds. A BACKUP that hears none for the **master down interval** takes over: 3 × `advert_int` + a skew of (256 − priority) / 256 s. With `advert_int 1` and priority 100, that's about **3.6 seconds**, plus the time for ARP to settle.
* **Preemption:** by default, a higher-priority node that comes back takes the address back. `nopreempt` keeps the current MASTER, and it requires `state BACKUP` on both nodes.
* **Unicast or multicast:** VRRP is normally multicast (224.0.0.18). `unicast_peer` sends adverts straight to the other node, for networks that filter multicast (today: Docker's bridge).
* **`auth_pass`** is a shared string in clear text. It keeps two pairs on one network apart, and it isn't security.
* **Split brain:** if the adverts stop arriving but both nodes are alive (a firewall rule, a broken link), **both** become MASTER and both claim the address. Watch for two holders.

### 1.3 Is NGINX Up, or Just the Box?
VRRP only knows whether **keepalived** on the peer is alive. If NGINX crashes, fails a reload, or hangs, keepalived keeps advertising and the virtual IP keeps attracting traffic to a dead edge. **`vrrp_script`** + **`track_script`** fix that: keepalived runs a check every `interval` seconds, and after `fall` failures the node enters **FAULT** (gives up the address) or, with `weight`, lowers its priority. `rise` successes bring it back. A good check asks NGINX itself for an answer (a local `/health` location), not just "is the process there".

### 1.4 Where VRRP Doesn't Work
VRRP needs a shared layer 2 segment where gratuitous ARP moves an address. **Public clouds don't give you that**: AWS, Azure and Google route addresses in their own network, so a gratuitous ARP changes nothing. There the "virtual IP" moves by an **API call** (reassign an elastic IP or a secondary private IP, often from a keepalived `notify` script), or both nodes sit **active/active** behind a cloud network load balancer that health-checks them. In Kubernetes, the Service and its load balancer do this job (1.9).

### 1.5 What a Failover Does to Connections
* **In-flight TCP connections die.** The new MASTER has no socket state for them. The client either gets a reset or waits until its own timeout. Downloads, uploads, long polls and WebSockets break, and the client must retry.
* **Idle keepalive connections from clients die too**, quietly. The client finds out on its next request.
* **Preempting back is a second failover.** When the original MASTER returns, every connection on the BACKUP is cut again. `nopreempt` trades "always on the preferred node" for "one disruption, not two".
* **Retries are only safe for idempotent requests.** Browsers and well-behaved clients retry a GET. A POST that may or may not have reached the application is the application's problem (idempotency keys).

### 1.6 Upstream Connection Reuse
* Since **nginx 1.29.7**, upstream connections are **kept alive by default**: `proxy_http_version` defaults to 1.1, and every `upstream` block keeps idle connections. Before 1.29.7 you needed `keepalive N;` in the upstream and `proxy_http_version 1.1; proxy_set_header Connection "";` in the location. `keepalive 0;` turns reuse off.
* The settings, per upstream and **per worker process**: `keepalive` (idle connections to keep), `keepalive_timeout` (how long an idle one is kept, default **60s**), `keepalive_requests` (requests per connection, default 1000), `keepalive_time` (a connection's total lifetime, default 1h).
* Without reuse, every request costs a TCP handshake (and a TLS handshake for HTTPS upstreams), and the edge, which closes the connection, keeps a socket in **TIME_WAIT** for each one (Sprint 4).
* **The idle-close race.** Both ends of an idle connection have a timer, and the backend's is often shorter than NGINX's 60 s (many application servers close idle connections after 2 to 5 s). If the backend closes a connection at the moment NGINX sends a request on it, the request hits a closed socket and NGINX gets no response: `upstream prematurely closed connection`.
  * **A POST isn't retried:** it may have reached the application, so NGINX returns **502**.
  * **A GET is retried**, but the attempt still counts as a failure (`max_fails`). With few servers, healthy servers get marked unavailable for `fail_timeout`, and requests fail with `no live upstreams`.
  * **The fix:** make NGINX give up first. The upstream's `keepalive_timeout` must be **shorter** than the backend's idle timeout.

### 1.7 Fail Fast, Fail Politely
* **`proxy_connect_timeout`** (default **60s**) is how long NGINX waits for a TCP connection. A server that **refuses** fails in under a millisecond. An address with **no host** on the local subnet fails in about 3 s (ARP gives up: `No route to host`). A host behind a firewall that **drops** packets, or a vanished cloud instance, takes the full 60 s. The client usually gives up first, and NGINX logs **499** (client closed the request).
* A short connect timeout (1–3 s on a LAN) turns a dead server into a quick retry on the next one (`proxy_next_upstream error timeout`, the default). `proxy_read_timeout` (also 60s) is different: it's the gap between two reads of the response, so a slow report endpoint may need more.
* **Hiding the application's errors:** by default NGINX passes the upstream's 500 page through, stack traces included. `proxy_intercept_errors on;` lets `error_page` replace upstream responses ≥ 300. `error_page 500 502 503 504 /sorry.json;` keeps the **original status**. `error_page ... =503 /sorry.json;` sets it.
* **`add_header` inheritance:** a location with its own `add_header` loses every `add_header` from the server level, so the error page drops your headers. Since nginx 1.29.3, `add_header_inherit merge;` keeps the inherited ones.

### 1.8 BIG-IP Lens

| Need | BIG-IP | NGINX |
| :--- | :--- | :--- |
| Floating address | Traffic group, floating self IP and virtual addresses | keepalived VRRP virtual IP |
| Failover trigger | Heartbeat, HA group scores, gateway fail-safe | VRRP advert timeout, `track_script` (FAULT) or `weight` (priority) |
| Failback | Auto-failback off by default per traffic group | Preemption on by default; `nopreempt` to turn it off |
| Keep connections across failover | Connection mirroring | Not possible |
| Server-side connection reuse | OneConnect profile, server-side TCP idle timeout | On by default since 1.29.7; upstream `keepalive*` settings |
| Connect timeout | TCP profile settings, monitor marks member down | `proxy_connect_timeout`, then the next server |
| Friendly error page | HTTP profile fallback, iRule `HTTP::respond` | `proxy_intercept_errors` + `error_page` |

### 1.9 How NIC and NGF Do This
In Kubernetes there's no VRRP and no virtual IP between controller pods. **Replicas** behind a Service of type `LoadBalancer` (or NodePort with an external load balancer) are the HA pair, with readiness probes, a PodDisruptionBudget and `preStop` hooks (Sprint 8 Day 3) handling the drain.
* **Upstream keepalive:** NIC sets it with the ConfigMap key `keepalive` or the VirtualServer upstream field `keepalive`, and NGF with an `UpstreamSettingsPolicy` (`keepAlive`: `connections`, `requests`, `time`, `timeout`) attached to a Service. The idle-close rule is the same: shorter than the application's idle timeout.
* **Timeouts:** NIC's VirtualServer upstreams have `connect-timeout`, `read-timeout` and `next-upstream`. NGF has no standard field for a connect timeout (Sprint 9 Day 3).
* **Error pages:** NIC's VirtualServer routes have `errorPages` (return a body or redirect for given codes). NGF has no Gateway API field for it, so you use a `SnippetsFilter`.

---

## 2. Lab Setup (5 Minutes)

### Where commands run
Everything runs on the **lab host**, in `/srv/nginx-journey/sprints/sprint-10/lab`, unless a step says otherwise. You'll want **two terminals** today: one to watch the virtual IP, one to break things.

| Comment at the top of a block | Where |
| :--- | :--- |
| `# host, lab/` | The lab host, in `/srv/nginx-journey/sprints/sprint-10/lab`, after `source helpers.sh` |
| `# terminal 2, lab/` | A second terminal on the lab host, same directory, after `source helpers.sh` |
| `# file: lab/work/d2/...` | A working file: edit it with your editor. `lab/work/` is yours: git ignores it. |

### Step 1: Start Day 2
```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-10/lab
./lab.sh up d2
source helpers.sh
```
The first run builds the image `s10-ha:local` (nginx 1.31.11 + keepalived 2.3), about 15 seconds. **Expected:** the check ends with `virtual IP 10.60.0.100 is on: lb1`, `http://10.60.0.100/ answers` and `Sprint 10 Day 2 is ready to go.`

| Address | What |
| :--- | :--- |
| **10.60.0.100** | **The virtual IP**: Kestrel's edge address. The host reaches it directly over Docker's bridge: `curl http://10.60.0.100/`. The `r` and `rh` helpers use it today. |
| `s10-lb1` 10.60.0.11 | Node 1: NGINX + keepalived, priority **150** |
| `s10-lb2` 10.60.0.12 | Node 2: NGINX + keepalived, priority **100** |
| `s10-apps` 10.60.0.20 | The shop: shop-1 :9001, shop-2 :9002. Control on http://127.0.0.1:8119 (`shop` helper) |

Each node is one container. **keepalived is its main process**, and NGINX runs beside it as a daemon (`d2/node.sh`), so NGINX can die while the node lives on. Both nodes load the **same** `work/d2/nginx.conf`, and `./lab.sh reload` reloads both. Each node has its own keepalived file, `work/d2/keepalived-lb1.conf` and `work/d2/keepalived-lb2.conf`, and `./lab.sh ka-reload` reloads keepalived on both. Read all three files now. Note that `X-Edge` (in the `:80` server) tells you which node answered, and that the access log includes `$hostname`.

---

## 3. Hands-on Guided Discovery Activities (65 Minutes)

### Activity 3.1: Meet the Pair (5 min)
```bash
# host, lab/
vip
node lb1 ip -4 -o addr show eth0
node lb2 ip -4 -o addr show eth0
rh / | grep -i x-edge
docker logs s10-lb2 2>&1 | grep STATE
```
`node lb1 CMD` runs a command inside node 1. **Expected:** lb1 has two addresses, `10.60.0.11/16` and `10.60.0.100/16 ... secondary proto keepalived`, and lb2 has only its own. `X-Edge: lb1`. lb2's log says `(KESTREL) Entering BACKUP STATE (init)`.

### Activity 3.2: Lose a Node (10 min)
In a second terminal, watch the virtual IP: `vipwatch` polls it 10 times a second and prints a line each time the answer changes:
```bash
# terminal 2, lab/
vipwatch 40
```
Back in the first terminal, within those 40 seconds, kill node 1 (the whole container, as if the server lost power), wait, and bring it back:
```bash
# host, lab/
docker stop -t 0 s10-lb1; sleep 10; docker start s10-lb1
```
**Expected** in terminal 2: `lb1`, then `NO ANSWER` for about 3 seconds, then `lb2`, then, about 4 seconds after lb1 starts again, `lb1`.

<details>
<summary>Where do the 3 seconds come from, and why did lb1 take the address back on its own?</summary>

* lb2 waited the **master down interval**: 3 × `advert_int` (1 s) + skew (256 − 100) / 256 ≈ 0.6 s, so about 3.6 s after lb1's last advert. Your `docker stop` landed somewhere inside lb1's one-second advert cycle, so the outage you measured is a bit shorter, plus the moment the host needs to accept the gratuitous ARP.
* **Preemption** is on by default: lb1 came back with priority 150 > 100, so it took the MASTER role again. On BIG-IP, a traffic group's auto-failback is off by default. keepalived does the opposite.
</details>

### Activity 3.3: NGINX Dies, the Node Doesn't (10 min)
Stop only NGINX on node 1. keepalived keeps running:
```bash
# host, lab/
node lb1 nginx -p /lab/ -c work/d2/nginx.conf -s stop
sleep 5; vip
r / | head -1
```
**Expected:** `virtual IP 10.60.0.100 is on: lb1`, and `<- 000`: nothing answers on the virtual IP. Connections are refused, and keepalived on lb1 is still advertising, so lb2 never takes over.

Make keepalived check NGINX itself. Replace **`work/d2/keepalived-lb1.conf`** with this whole file (two new blocks, marked `NEW`):
```
# file: lab/work/d2/keepalived-lb1.conf (whole file)
global_defs {
    router_id lb1
    enable_script_security
    script_user root
}

# NEW: is NGINX on this node answering? Runs every 2 s; 2 failures = FAULT, 2 successes = healthy
vrrp_script chk_nginx {
    script "/usr/bin/curl -sf -o /dev/null -m 1 http://127.0.0.1/health"
    interval 2
    timeout 1
    fall 2
    rise 2
}

vrrp_instance KESTREL {
    state BACKUP
    interface eth0
    virtual_router_id 60
    priority 150
    advert_int 1

    # Docker's bridge carries multicast poorly; send advertisements straight to the peer
    unicast_src_ip 10.60.0.11
    unicast_peer {
        10.60.0.12
    }

    authentication {
        auth_type PASS
        auth_pass kestrel
    }

    # NEW: a failing check puts this node in FAULT: it gives up the virtual IP
    track_script {
        chk_nginx
    }

    virtual_ipaddress {
        10.60.0.100/16 dev eth0
    }
}
```
Make the **same two additions** in `work/d2/keepalived-lb2.conf`: the `vrrp_script chk_nginx { ... }` block before `vrrp_instance KESTREL {`, and the `track_script { chk_nginx }` block before `virtual_ipaddress {`. Leave lb2's own `router_id lb2`, `priority 100`, `unicast_src_ip 10.60.0.12` and peer `10.60.0.11` as they are. The two nodes' checks must match, or the pair behaves differently depending on which one holds the address. Reload keepalived:
```bash
# host, lab/
./lab.sh ka-reload
sleep 6; vip; r / | head -1
docker logs s10-lb1 2>&1 | grep -E 'chk_nginx|STATE' | tail -3
```
**Expected:** the virtual IP is now on **lb2** and answers `<- 200`. lb1's log shows `VRRP_Script(chk_nginx) failed (exited with status 7)` and `(KESTREL) Entering FAULT STATE`. Exit status 7 is curl's "couldn't connect". Start NGINX on lb1 again:
```bash
# host, lab/
node lb1 nginx -p /lab/ -c work/d2/nginx.conf -e logs/d2-error-lb1.log
sleep 8; vip
```
**Expected:** after two successful checks, lb1 leaves FAULT, and, preempting, takes the address back: `virtual IP 10.60.0.100 is on: lb1`.

<details>
<summary>The check calls /health on 127.0.0.1. Name a failure this check still misses, and one it could cause.</summary>

* **Misses:** anything past NGINX. `/health` is answered by NGINX itself (`return 200`), so a node whose path to the shop is broken (a routing problem on that node, a full upstream connection table) stays MASTER while every proxied request fails. A check that proxies to the shop catches that, but then a shop-wide outage puts **both** nodes in FAULT and nobody holds the address at all. Most teams check the node's own ability to serve, and leave the backends to NGINX's health checks.
* **Causes:** a check that's too strict or too slow. With `timeout 1`, a node so loaded it answers `/health` in 1.5 s flaps between FAULT and MASTER, and each flap is a failover that cuts connections. `fall`/`rise` exist to dampen that.
</details>

### Activity 3.4: What a Failover Cuts (8 min)
Start a 15-second download through the virtual IP, and kill the node serving it after 5 seconds:
```bash
# host, lab/
vip
(curl -s -m 30 -o /dev/null -w 'got %{size_download} of 245760 bytes, curl exit %{exitcode}\n' http://10.60.0.100/download?s=15 &) ; sleep 5
docker stop -t 0 s10-lb1; sleep 12
```
**Expected:** `got 98161 of 245760 bytes, curl exit 18` (curl's "partial file"): the download died when the address moved. lb2 has never heard of that TCP connection. Now the other direction. The virtual IP is on lb2. Start another download, and bring lb1 back while it runs:
```bash
# host, lab/
(curl -s -m 30 -o /dev/null -w 'got %{size_download} of 245760 bytes, curl exit %{exitcode}\n' http://10.60.0.100/download?s=15 &) ; sleep 2
docker start s10-lb1; sleep 30; vip
```
**Expected:** the download stalls and ends with curl **exit 28** (timeout) after 30 s, having got only part of the file. lb1 came back, preempted, and took the address from under a working node.

Turn preemption off. In **both** keepalived files, in the `vrrp_instance KESTREL` block, add one line right after `advert_int 1`:
```
    # file: lab/work/d2/keepalived-lb1.conf and keepalived-lb2.conf (vrrp_instance KESTREL)
    nopreempt          # NEW: a returning node does not take the virtual IP back
```
```bash
# host, lab/
./lab.sh ka-reload; sleep 3; vip
docker stop -t 0 s10-lb1; sleep 6; vip
(curl -s -m 30 -o /dev/null -w 'got %{size_download} of 245760 bytes, curl exit %{exitcode}\n' http://10.60.0.100/download?s=15 &) ; sleep 2
docker start s10-lb1; sleep 20; vip
```
**Expected:** the address moves to lb2 when lb1 stops, the download completes (`got 245760 of 245760 bytes, curl exit 0`), and **the address stays on lb2** after lb1 returns. lb1's log says `Entering BACKUP STATE`.

<details>
<summary>BIG-IP would have kept the first download alive. What would it take on BIG-IP, and why can't NGINX do the same?</summary>

**Connection mirroring** on the virtual server: the active unit sends each connection's state to its peer, so the standby can continue the TCP connection (sequence numbers, the server-side flow) after failover. It costs CPU and a dedicated mirroring link, which is why it's usually reserved for long-lived connections. NGINX keeps connection state only inside each worker process, with no protocol to copy it anywhere, and keepalived moves only an address. Plus's `zone_sync` copies some **shared-memory state** (sticky sessions, rate limits, keyvals) between nodes, but never connections. At NGINX's edge, the client's retry is the failover strategy.
</details>

### Activity 3.5: The Upstream Pool (7 min)
Count TCP connections from the edge to the shop for 1,000 requests:
```bash
# host, lab/
shop reset; load 1000 / 10; shop stats
```
**Expected:** 1,000 × `[200]`, and `"connections"` is a handful (about 5) per shop copy, each carrying about 100 requests. That's reuse by default (1.6). Turn it off: in `work/d2/nginx.conf`, in `upstream shop`, add `keepalive 0;` after the `server 10.60.0.20:9002;` line, then:
```bash
# host, lab/
./lab.sh reload; shop reset; load 1000 / 10; shop stats
vip; node lb2 sh -c 'ss -tan state time-wait | wc -l'
```
Use the node `vip` names in the last line (lb2 if you followed 3.4). **Expected:** 500 connections per copy, one per request, and about 1,000 sockets in **TIME_WAIT** on the edge node. The edge closed each connection, so the edge pays TIME_WAIT. Remove the `keepalive 0;` line again and `./lab.sh reload`.

### Activity 3.6: The Idle-Close Race (12 min)
Make the shop behave like an application server with a 2-second idle timeout, at its worst: a connection left idle longer than 2 s is closed **just as the next request arrives on it**, with no answer:
```bash
# host, lab/
shop set idle=2 > /dev/null
for i in 1 2 3 4 5 6; do r /browse | head -1; sleep 3; done
r /orders -d 'item=tent&qty=1' | head -1
alog 4
grep -E 'prematurely|no live' logs/d2-error-lb*.log | tail -3 | cut -c1-150
```
**Expected:** some of the GETs (about half) answer `<- 502`, and the POST answers `<- 502`. The access log shows lines like `us="502, 502"` and `ua="10.60.0.20:9002, shop"`. In the error log: `upstream prematurely closed connection while reading response header from upstream` and `no live upstreams`. `shop stats` shows the `idle_drops`.

<details>
<summary>The shop is perfectly healthy. Why does a GET end in 502, and why does the second address in the log say "shop" instead of a server?</summary>

The edge keeps idle connections for 60 s (`keepalive_timeout`'s default) and the shop drops them after 2 s, so every request after a 3-second pause lands on a dead connection:
1. **The POST** fails and isn't retried: NGINX had already sent the request, and a POST isn't idempotent, so it can't know whether the order was placed. 502.
2. **A GET** is retried, but the failed attempt counts toward `max_fails` (1): that server is now unavailable for 10 s. The retry goes to the other server, and **its** cached connection is just as dead. Now both are marked down, and NGINX has nowhere to go: `no live upstreams`, and the upstream **group name** appears in `$upstream_addr` instead of a server.

The lab makes every idle connection hit the race. In production it happens when the timing lines up, a few times an hour at most, so it looks like random 502s that no one can reproduce. Each one does the same damage, and with two or three servers it can briefly mark all of them down.
</details>

Fix it on the edge's side: in `work/d2/nginx.conf`, in `upstream shop`, add after the `server 10.60.0.20:9002;` line:
```nginx
        # file: lab/work/d2/nginx.conf (upstream shop)
        keepalive_timeout 1s;   # shorter than the shop's 2 s idle timeout: we close first
```
```bash
# host, lab/
./lab.sh reload; sleep 11
for i in 1 2 3 4 5 6; do r /browse | head -1; sleep 3; r /orders -d 'item=tent' | head -1; done | sort | uniq -c
shop set idle=0 > /dev/null
```
The `sleep 11` lets the `fail_timeout` from the last step run out. **Expected:** `12 <- 200`.

<details>
<summary>Someone suggests <code>proxy_next_upstream error timeout non_idempotent</code> instead. Why is that the wrong fix?</summary>

It makes NGINX retry POSTs on another server after a failure. Here the request never reached the application, so a retry would be harmless, but NGINX can't tell this case apart from "the application received the order and died before answering". Retrying that places the order twice. The keepalive fix removes the race. `non_idempotent` only hides it, and duplicates orders when the failure is real.
</details>

### Activity 3.7: Fail Fast, Fail Politely (13 min)
**A server that drops packets.** Add a server in a network that silently drops traffic. 192.0.2.1 is a documentation address, routed nowhere. In `work/d2/nginx.conf`, in `upstream shop`, after the `server 10.60.0.20:9002;   # shop-2` line:
```nginx
        # file: lab/work/d2/nginx.conf (upstream shop)
        server 192.0.2.1:9001;    # shop-old: retired, its network now drops traffic
```
```bash
# host, lab/
./lab.sh reload
for i in 1 2 3; do time (r /browse | head -1); done
alog 1
```
**Expected:** two quick `<- 200`, and one `<- 000` after 15 s (the `r` helper's own timeout, `--max-time 15`). The log line has status **499** with `ua="192.0.2.1:9001"` and `rt=15.000`: the client gave up while NGINX was still waiting for the TCP handshake, which by default it would wait 60 s for.

Now fail fast. In the **`:80` server**, in `location /`, after `proxy_pass http://shop;`:
```nginx
            # file: lab/work/d2/nginx.conf (server listening on 80, location /)
            proxy_connect_timeout 2s;
```
```bash
# host, lab/
./lab.sh reload; sleep 1
for i in 1 2 3; do time (r /browse | head -1); done
alog 1
```
**Expected:** all three `<- 200`, one of them in about 2 s. Its log line: `ua="192.0.2.1:9001, 10.60.0.20:9001" us="504, 200" urt="2.001, 0.001"`. The error log says `upstream timed out (110: Connection timed out) while connecting to upstream`.

**An error page that doesn't leak.** Break every shop copy and look at what customers get:
```bash
# host, lab/
shop set copy=all fail=1 > /dev/null
r /browse
```
**Expected:** `<- 500` and the shop's own JSON: `"copy": "shop-2", "error": "internal error"`. Internal names leak to customers. In `work/d2/nginx.conf`, in the **`:80` server**:

1. In `location /`, after `proxy_connect_timeout 2s;`, add `proxy_intercept_errors on;`.
2. After the closing `}` of `location /`, add:
```nginx
        # file: lab/work/d2/nginx.conf (server listening on 80, after location /)
        error_page 500 502 503 504 /sorry.json;
        location = /sorry.json {
            internal;
            default_type application/json;
            add_header Retry-After 30 always;
            return 503 '{"error": "The shop is catching its breath. Please try again in 30 seconds."}\n';
        }
```
```bash
# host, lab/
./lab.sh reload; sleep 1
r /browse
rh /browse | grep -iE '^HTTP|retry-after|x-edge'
```
**Expected:** the friendly JSON body, a `Retry-After: 30` header, and the status line **`HTTP/1.1 500 Internal Server Error`**. There's also **no `X-Edge` header**.

<details>
<summary>The location says <code>return 503</code>, but the client got 500, and X-Edge disappeared. Explain both, and fix them.</summary>

* **The status:** `error_page` without `=` keeps the **original** status code (500) whatever the target location does. Use `error_page 500 502 503 504 =503 /sorry.json;` to send 503, which, with `Retry-After`, tells clients and crawlers "temporary, come back".
* **X-Edge:** `add_header` is inherited only by levels that have **no** `add_header` of their own. `location = /sorry.json` has one (`Retry-After`), so the server-level `add_header X-Edge` doesn't apply there. Either repeat `add_header X-Edge $hostname always;` in the location, or add `add_header_inherit merge;` to it (nginx 1.29.3 and later): it keeps the inherited headers and adds its own.

After both changes: `HTTP/1.1 503 Service Temporarily Unavailable`, `Retry-After: 30`, `X-Edge: lb2`.
</details>

Clean up: `shop set copy=all fail=0`.

---

## 4. Day 2 Concept Examination (10-Question Randomized Quiz)

```bash
# host, any directory (a second terminal)
cd /srv/nginx-journey && python3 -m http.server 8090
```
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=10&day=2**

Then the optional side quest, NGINX Plus active health checks and HA state sharing: [`day_02_enterprise.md`](day_02_enterprise.md).

When you're done: `./lab.sh down`.

## 5. Takeaways
* NGINX HA is assembled: keepalived moves a virtual IP with VRRP, your tooling keeps the configurations equal, and no connection survives a failover. There's no connection mirroring.
* VRRP takes over after 3 × `advert_int` + skew (about 3.6 s at 1 s adverts). Preemption is on by default, and returning nodes cut connections a second time: `nopreempt` (with `state BACKUP`) avoids that.
* keepalived only knows keepalived is alive. `vrrp_script` + `track_script` make it check NGINX. VRRP needs layer 2, so public clouds move addresses by API or use active/active behind a load balancer.
* Upstream keepalive is on by default since nginx 1.29.7. The upstream's `keepalive_timeout` must be **shorter** than the backend's idle timeout, or the idle-close race returns 502 to POSTs and marks healthy servers down.
* `proxy_connect_timeout` is 60 s by default. A packet-dropping server costs the client its patience (499). `proxy_intercept_errors` + `error_page ... =503` hides upstream errors with the right status, and `add_header_inherit merge` keeps server-level headers.
