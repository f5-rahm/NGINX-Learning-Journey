# Sprint 10 &bull; Day 1: Observe: Logs, Traces and Metrics From the Edge
**Day:** 1 of 3  
**Estimated Time:** 120 Minutes (35 concepts, 5 setup, 65 activities, 15 quiz)  
**Theme:** On BIG-IP, the edge's own numbers are built in: `tmsh show ltm pool` counts every member's requests and status codes, AVR keeps latency history, and Telemetry Streaming pushes it all to whatever collects it. Open source NGINX counts seven things. Everything else you know about Kestrel Outfitters' traffic, you get by choosing it: an access log that carries the right timings, a trace header that ties the edge to the applications, an exporter, and a module you compile yourself. Today you build that view of the shop's edge from nothing, and find what each piece can't tell you.

> **This day stands alone.** You need nothing from earlier sprints or other days. `./lab.sh up d1` starts everything, and the lab README has the full picture.

---

## 1. Concepts to Understand (35 Minutes)

### 1.1 Three Signals, Three Questions
| Signal | The question it answers | Where it comes from at the edge |
| :--- | :--- | :--- |
| **Logs** | What happened to *this* request? | The access log, one line per request, with whatever variables you put in it |
| **Metrics** | How is the edge doing *overall*, right now and over time? | Counters NGINX keeps in shared memory, read by an exporter or a module, stored by Prometheus |
| **Traces** | Where did *this* request spend its time, across every service it touched? | A span per request from the edge, tied to the applications' spans by the `traceparent` header |

They answer different questions, and the useful skill is moving between them. A dashboard shows 5xx going up (metric). The access log shows which upstream server and which retry (log). The trace ID in that log line opens the request's path through the applications (trace). Today's lab connects all three.

### 1.2 What Open Source NGINX Counts
`stub_status` is the only built-in counter page. It has seven numbers:

| Counter | What it is |
| :--- | :--- |
| `accepts`, `handled` | Client connections accepted / handled since start. They differ only when `worker_connections` ran out. |
| `requests` | Client requests since start (a keepalive connection carries many) |
| `Active connections` | Open client connections now, = Reading + Writing + Waiting |
| `Reading` | Connections where NGINX is reading the request header |
| `Writing` | Connections with a request in progress: waiting on an upstream or sending a response |
| `Waiting` | Idle keepalive connections |

What's **missing** is most of what an operator asks first: no status codes, nothing per server block, location or upstream server, no latency, no cache hit ratio. The counters live in shared memory, so they survive a reload and reset on a restart. For anything more, open source has three places to go:
* **The access log** (1.3, 1.4): every request, with any variable you choose. Metrics can be computed from it after the fact.
* **A third-party module** such as VTS (1.6): per-server, per-upstream and per-cache counters, kept in shared memory like the Plus API's.
* **NGINX Plus** (the side quest): the same detail, built in, with an API.

### 1.3 The Timing Variables
Four clocks, all in seconds with millisecond resolution:

| Variable | Starts | Stops |
| :--- | :--- | :--- |
| `$request_time` | The first bytes of the request are read from the client | The last byte of the response is **written to the socket** (not acknowledged by the client) |
| `$upstream_connect_time` | NGINX starts connecting to the upstream | The connection is up (TLS included, for HTTPS upstreams) |
| `$upstream_header_time` | NGINX starts connecting to the upstream | The response header has arrived |
| `$upstream_response_time` | NGINX starts connecting to the upstream | The whole response has arrived |

What makes them confusing:
* **The request body is read before the upstream clock starts.** With `proxy_request_buffering on` (the default), NGINX reads the whole body from the client, then connects. A slow upload shows up in `$request_time` and **nowhere** in the upstream times. The application was fast, and the client was slow.
* **One value per attempt.** When NGINX tries another server (a refused connection, a timeout), the `$upstream_*` variables hold a list: `"502, 200"`, `"10.60.0.20:9004, 10.60.0.20:9001"`. Values for attempts to the same upstream group are separated by `, `. A **`:`** separates groups, after an internal redirect such as `error_page` to another location that proxies elsewhere.
* **`-` means "this attempt never got that far"**: no connection, so no connect time. A request NGINX answered itself (`return`, static files, a cache hit) has no upstream values at all, and the variables are empty.
* **A reused connection connects in 0.** NGINX 1.29.7 and later keep upstream connections alive by default, so most requests show `upstream_connect_time` 0.000. Connect time is only measured on new connections.
* `$upstream_response_time` can be a millisecond **larger** than `$request_time`: the two clocks are read at slightly different moments, and the difference is rounding, not a bug.

### 1.4 Writing Logs
* **`log_format name escape=json '...'`** escapes quotes, backslashes and control characters inside values, so the line stays valid JSON whatever a client sends. You still write the JSON structure (braces, quotes, commas) yourself. Numbers can go unquoted (`"status":$status`), but variables that can be `-` or a list (`$upstream_*`) must be quoted strings.
* **Buffering:** `access_log path format buffer=32k flush=10s` writes in batches. Each worker has its own buffer, so lines reach the file up to `flush` seconds late, and a crashed worker loses what it buffered. The default is no buffer: one `write()` per request.
* **Where a log applies:** `access_log` is inherited (http → server → location) and can be set several times at one level to write several logs. `access_log off;` at a level stops all of them there. `if=$var` logs only when the variable isn't empty or `0`. That's how you skip health checks or log only errors.
* **Shipping:** `access_log syslog:server=host:port,tag=edge json;` sends each line as a syslog message over UDP (or a Unix socket) to **one** destination per directive. There's no pool of log servers, no TCP and no retry. Agents that read files (Fluent Bit, the OpenTelemetry collector, Promtail) are the usual way to send logs on.

### 1.5 Tracing: One Header, One Span
A **trace** is one request's journey. Each service it passes through records a **span** with timings, and every span carries the same **trace ID**. The services pass the ID along in the W3C `traceparent` header:

`traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01`
* `00`: the format version.
* 32 hex digits: the **trace ID**, the same for every span of the request.
* 16 hex digits: the **parent span ID**, the span of the service that sent this request.
* `01` / `00`: the **sampled** flag. `01` means "record this trace". A service that gets `00` normally records nothing.

The official module (`ngx_otel_module`, shipped in the `nginx:*-otel` images and NGINX Plus) makes NGINX one participant:
* **One span per request**, named after the location that handled it. Retries to other upstream servers happen **inside** that span: there are no child spans for upstream attempts.
* **`otel_trace_context`** decides what happens to the header: `extract` (use the incoming trace ID, don't send one on), `inject` (send a new header, ignore the incoming one), **`propagate`** (both: join the caller's trace and pass it on), or `ignore` (the default).
* **`otel_trace on | off | $variable`** decides whether this request is recorded. A variable makes sampling a configuration decision: a percentage with `split_clients`, all requests with an error, or the caller's decision (`$otel_parent_sampled`).
* **Export** is OTLP over gRPC, in batches, from each worker, to an OpenTelemetry collector or any OTLP receiver (today: Jaeger directly). If the receiver is down, spans are dropped with an error-log line. Requests never wait for it.
* Variables for the log: `$otel_trace_id`, `$otel_span_id`, `$otel_parent_id`, `$otel_parent_sampled`. Putting the trace ID in the access log is what connects a log line to its trace.

### 1.6 Metrics for Open Source: Exporter, Module, Host
* **nginx-prometheus-exporter** (F5's, open source) reads `stub_status` and serves it as Prometheus metrics: the seven numbers above, plus `nginx_up`. It adds no detail that `stub_status` doesn't have.
* **VTS** (`nginx-module-vts`, third party) counts per server name, per upstream server, per cache zone (with every cache status, `STALE` and `UPDATING` included) and per filter key you define. It serves an HTML page, JSON and Prometheus format itself. Community Grafana dashboards exist for its Prometheus metrics.
* **Dynamic modules must match the binary.** A module is compiled against **one exact nginx version**, and with `--with-compat` it doesn't need the rest of the packaged build's `configure` options. Every nginx upgrade means rebuilding every third-party module, and F5 supports none of them. That's the operational cost of VTS, and the reason Plus has these counters built in.
* **node_exporter** reports the host: CPU, memory, file descriptors, and the kernel's TCP counters (listen queue overflows, sockets in TIME_WAIT: Sprint 4 Day 3). **Network counters belong to a network namespace.** A container has its own, so node_exporter reports the namespace it runs in, not "the host's network". Today's node_exporter shares the edge container's namespace on purpose.
* **Prometheus pulls.** It scrapes each target's `/metrics` on an interval (5 s today) and stores the time series. Grafana queries Prometheus and draws.

### 1.7 BIG-IP Lens

| Need | BIG-IP | NGINX open source | NGINX Plus |
| :--- | :--- | :--- | :--- |
| Per-member requests and status codes | Built in: pool member statistics | Access log, or VTS | Built in: API and dashboard |
| Latency history | AVR | Prometheus over the access log or VTS | API counters (with a response time histogram per server since R37) and Prometheus |
| Request logging | Request Logging profile, HSL pools, iRules `HSL::open` / `HSL::send` | `log_format` + `access_log`, local file or one syslog destination | Same |
| Push to a collector | Telemetry Streaming | No push: Prometheus pulls; OTLP for traces only | NGINX Agent to NGINX One Console (side quest) |
| A trace header | An iRule (`HTTP::header insert`) | The OTel module: spans and `traceparent` | Same module |
| Device health | SNMP, `tmsh show sys` | node_exporter on the host | NGINX One Console (side quest) |

### 1.8 How NIC and NGF Do This
* **F5 NGINX Ingress Controller** serves Prometheus metrics on port 9113 when started with `-enable-prometheus-metrics`: NGINX's own counters plus the controller's (reloads, last reload status, resources). `-enable-latency-metrics` adds upstream latency. Tracing is ConfigMap keys: `otel-exporter-endpoint`, `otel-service-name`, `otel-trace-in-http`. Access log formats are ConfigMap keys too (`log-format`, with `log-format-escaping`).
* **F5 NGINX Gateway Fabric**: the control plane serves `nginx_gateway_fabric_*` metrics on 9113. Each data plane pod's NGINX metrics come through its NGINX Agent, and NGF can create a Prometheus `ServiceMonitor` per Gateway. Tracing is two resources: the exporter endpoint goes in the **`NginxProxy`** resource, and an **`ObservabilityPolicy`** attached to an HTTPRoute or GRPCRoute turns tracing on for it, with a sampling ratio or the parent's decision. That's the same `otel_trace $variable` choice you make by hand in Activity 3.5.

---

## 2. Lab Setup (5 Minutes)

### Where commands run
Everything runs in a **terminal on the lab host**, in `/srv/nginx-journey/sprints/sprint-10/lab`, unless a step says otherwise. Each code block starts with a comment saying where it runs:

| Comment at the top of a block | Where |
| :--- | :--- |
| `# host, lab/` | The lab host, in `/srv/nginx-journey/sprints/sprint-10/lab`, after `source helpers.sh` |
| `# file: lab/work/d1/nginx.conf` | The edge's configuration: edit it with your editor, then `./lab.sh reload`. `lab/work/` is yours: git ignores it. |

### Step 1: Start Day 1
```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-10/lab
./lab.sh up d1
```
The first run pulls images (about 2 GB, Grafana is most of it) and downloads two Grafana dashboards. After that, `up d1` takes about 15 seconds. It ends with `Sprint 10 Day 1 is ready to go.` and one `[..]` line saying the VTS module isn't built yet. That's Activity 3.7. `up` also copies the day's starting configuration to `work/d1/nginx.conf`. A later `up d1` keeps your edits, and `./lab.sh fresh d1` puts the starting file back.

> **Memory:** the Day 1 stack uses about 400 MB (Grafana is about 260 MB of it). If Sprint 8's or Sprint 9's kind cluster is still running and you're short of memory, `cd ../../sprint-9/lab && ./lab.sh down` frees about 2.5 GB.

### Step 2: Load the helpers (every new terminal)
```bash
# host, lab/
source helpers.sh
```

| Address | What |
| :--- | :--- |
| http://localhost:8110 | **The edge** (`s10-edge`, `nginx:1.31.11-otel`): your `work/d1/nginx.conf` |
| :8080 on 10.60.0.10 | The edge's **internal status port** (not published on the host: reach it from the lab network or with `docker exec s10-edge curl`) |
| `s10-apps` 10.60.0.20 | **The shop**: shop-1 :9001, shop-2 :9002, shop-3 :9003. Control on http://127.0.0.1:8119 (`shop` helper) |
| http://127.0.0.1:8112 | **Jaeger** UI (traces arrive on 10.60.0.30:4317) |
| http://127.0.0.1:8113 | **Prometheus** |
| http://127.0.0.1:8111 | **Grafana** (no login: the lab gives anonymous users admin rights) |
| 10.60.0.33:9113 | nginx-prometheus-exporter (`s10-exporter`), reading the edge's `stub_status` |
| node_exporter | `s10-node`, inside the edge's network namespace, so 10.60.0.10:9100 |

The UIs listen on 127.0.0.1 only. From a workstation, forward the ports first, for example `ssh -L 8111:127.0.0.1:8111 -L 8112:127.0.0.1:8112 -L 8113:127.0.0.1:8113 <lab-host>`.

The edge's starting configuration (`work/d1/nginx.conf`) has the shop's upstream (with a retired fourth server nobody removed), Sprint 4's catalog cache on `/catalog/`, the default `combined` access log, and `stub_status` on :8080.

---

## 3. Hands-on Guided Discovery Activities (65 Minutes)

### Activity 3.1: Seven Numbers (6 min)
Send some traffic and read what the edge counts:
```bash
# host, lab/
load 200 /browse
docker exec s10-edge curl -s http://127.0.0.1:8080/stub_status
curl -s http://10.60.0.33:9113/metrics | grep '^nginx'
prom nginx_http_requests_total
```
`load` sends requests with `oha` and prints a summary. **Expected:** in the summary's status code distribution, almost all are `[200]`. The status page has the seven counters, and the exporter turns them into `nginx_connections_*`, `nginx_http_requests_total` and `nginx_up`, nine lines in all with its build info. The `docker exec` runs `curl` **inside the edge container**, because :8080 isn't published. The host can reach the exporter directly: it's on the lab's Docker network, which the host routes to.

Now break one copy of the shop and look again:
```bash
# host, lab/
shop set copy=shop-2 fail=1
load 200 /browse
prom nginx_http_requests_total
shop set copy=shop-2 fail=0
```
**Expected:** about a third of the responses are `[500]`.

<details>
<summary>From the metrics alone, how many requests failed, and which server failed them?</summary>

You can't tell. `nginx_http_requests_total` went up by 200 whatever the status. `stub_status` has no status codes, nothing per upstream server, no latency. The `oha` summary knows because the client counted, and the access log knows. The edge's metrics don't. That's the gap the rest of today fills.
</details>

### Activity 3.2: An Access Log That Answers Questions (10 min)
In `work/d1/nginx.conf`, inside the `http` block, right after the line `access_log logs/d1-access.log combined;`, add a JSON format and a second log that uses it:
```nginx
    # file: lab/work/d1/nginx.conf (http block, after the combined access_log)
    log_format json escape=json
        '{"time":"$time_iso8601","request":"$request","status":$status,'
        '"request_time":$request_time,'
        '"upstream_addr":"$upstream_addr","upstream_status":"$upstream_status",'
        '"upstream_connect_time":"$upstream_connect_time",'
        '"upstream_header_time":"$upstream_header_time",'
        '"upstream_response_time":"$upstream_response_time",'
        '"bytes_in":$request_length,"bytes_out":$bytes_sent,'
        '"connection":$connection,"connection_requests":$connection_requests}';
    access_log logs/d1-access.json json;
```
```bash
# host, lab/
./lab.sh reload
r '/browse?delay=300' > /dev/null
jlog 1
```
`?delay=300` makes the shop take 300 ms. `jlog` pretty-prints the last line of `logs/d1-access.json`. **Expected:** `request_time` about 0.30 and `upstream_header_time` / `upstream_response_time` about 0.30: the time was spent upstream. `upstream_connect_time` is most likely `0.000`, because the connection to that shop copy was already open (1.3).

Now a customer on a slow phone connection uploads a 400 KB photo with a review:
```bash
# host, lab/
head -c 300000 /dev/urandom | base64 -w0 > temp/photo.txt
r /reviews/upload --data-binary @temp/photo.txt --limit-rate 100k | head -3
jlog 1
```
`--limit-rate 100k` makes curl upload at 100 KB/s. **Expected:** `request_time` close to 4 seconds, `upstream_response_time` 0.001, `bytes_in` about 400 KB.

<details>
<summary>The application was fast, the request took 4 seconds. Where did the time go, and why doesn't the upstream clock show it?</summary>

Reading the body from the client. With `proxy_request_buffering on` (the default), NGINX reads the **whole** request body first (in memory, or in a temporary file once it's bigger than `client_body_buffer_size`), and only then connects to the upstream. The upstream clocks start at that connect, so the slow client is invisible in them. This protects the application: it never holds a connection open for a slow client. The difference `request_time - upstream_response_time` is the client's share. A dashboard of upstream times alone would say everything is fast.
</details>

### Activity 3.3: Retries, in One Log Line (8 min)
The `shop` upstream still lists shop-4 (`10.60.0.20:9004`), which nobody runs anymore. Send requests in two bursts, 11 seconds apart:
```bash
# host, lab/
for i in $(seq 10); do r /browse > /dev/null; done; sleep 11
for i in $(seq 10); do r /browse > /dev/null; done
grep -c '502, ' logs/d1-access.json
grep '502, ' logs/d1-access.json | tail -1 | python3 -m json.tool
```
**Expected:** 2, one per burst, and every request answered 200. The line shows `"status": 200`, `"upstream_addr": "10.60.0.20:9004, 10.60.0.20:900N"`, `"upstream_status": "502, 200"` and `"upstream_connect_time": "-, 0.000"`. The error log has the cause:
```bash
# host, lab/
grep 9004 logs/d1-error.log | tail -1
```
**Expected:** `connect() failed (111: Connection refused) while connecting to upstream`.

<details>
<summary>Twenty requests, four servers in round robin. Why only one retry per burst, and why does the client never see the failure?</summary>

* **One per burst:** after one failed attempt, shop-4 is marked unavailable for `fail_timeout` (default 10 s; `max_fails` defaults to 1). Round robin skips it until then, so each 10-second window costs exactly one failed attempt. That's why the bursts are 11 seconds apart.
* **Invisible:** a refused connection is an `error`, which `proxy_next_upstream` (default `error timeout`) retries on the next server. The client gets the second server's 200 and nothing else. The `upstream_*` lists are the only place the attempt shows up: `502` is the status NGINX recorded for the failed attempt, and `-` is the connect time it never got.

A metric that counts only final statuses would show nothing wrong here. The log shows a misconfiguration costing a refused connection every 10 seconds, on every worker.
</details>

Take the retired server out: in `work/d1/nginx.conf`, in `upstream shop`, delete the line `server 10.60.0.20:9004;   # shop-4 (retired)`, then `./lab.sh reload`.

### Activity 3.4: Logs That Arrive Late (4 min)
In `work/d1/nginx.conf`, change the JSON log line to add a buffer:
```nginx
    # file: lab/work/d1/nginx.conf (http block)
    access_log logs/d1-access.json json buffer=32k flush=10s;
```
```bash
# host, lab/
./lab.sh reload; sleep 1
n=$(wc -l < logs/d1-access.json); r /browse > /dev/null
echo "new lines now: $(( $(wc -l < logs/d1-access.json) - n ))"; sleep 11
echo "new lines after 11 s: $(( $(wc -l < logs/d1-access.json) - n ))"
```
**Expected:** `new lines now: 0`, then `new lines after 11 s: 1`.

<details>
<summary>The buffer saves a write() per request. What does it cost during an incident?</summary>

Time and lines. Whoever tails the log during an outage sees requests up to 10 seconds late. Each worker buffers separately, so lines from different workers arrive out of order. A worker that crashes or is killed (`SIGKILL`) loses its buffer. A reload or a normal stop flushes it. At Kestrel's request rate, the saved writes don't matter, so take the buffer off again: change the line back to `access_log logs/d1-access.json json;` and `./lab.sh reload`.
</details>

### Activity 3.5: One Trace, Edge to Application (12 min)
Four changes to `work/d1/nginx.conf`:

1. At the very top of the file, before `worker_processes 2;`, load the module (it's in the image, not the lab's `modules/` directory):
```nginx
# file: lab/work/d1/nginx.conf (main context, first line)
load_module /etc/nginx/modules/ngx_otel_module.so;
```
2. In the `http` block, before the comment `# :8110, the public edge`, add the exporter and a service name:
```nginx
    # file: lab/work/d1/nginx.conf (http block)
    otel_exporter {
        endpoint 10.60.0.30:4317;
    }
    otel_service_name kestrel-edge;
```
3. In the **`:8110` server** (not the `:8080` status server), right after `listen 8110;`:
```nginx
        # file: lab/work/d1/nginx.conf (server listening on 8110)
        otel_trace on;
        otel_trace_context propagate;
```
4. In the `log_format json`, change the last line, `'"connection":$connection,"connection_requests":$connection_requests}';`, to two lines that add the trace ID:
```nginx
        # file: lab/work/d1/nginx.conf (log_format json, last two lines)
        '"connection":$connection,"connection_requests":$connection_requests,'
        '"trace_id":"$otel_trace_id"}';
```
```bash
# host, lab/
./lab.sh reload; sleep 1
r /browse | grep -E 'copy|traceparent'
jlog 1 | grep trace_id
```
**Expected:** the shop received a `traceparent: 00-<32 hex>-<16 hex>-01`, and the log line's `trace_id` is the same 32 hex digits. Now be a mobile app that started the trace itself:
```bash
# host, lab/
r /browse -H 'traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01' | grep traceparent
sleep 6; trace 4bf92f3577b34da6a3ce929d0e0e4736
```
**Expected:** the shop received the **same trace ID** with a **different span ID**, and `trace` (Jaeger's API) shows one span: service `kestrel-edge`, name `"/"`, parent `00f067aa0ba902b7`, with `http.*` attributes. Open the Jaeger UI (http://127.0.0.1:8112), pick service `kestrel-edge`, and find the trace there too.

<details>
<summary>The span is named "/" and there's only one. What does the edge's span tell you, and what doesn't it?</summary>

The span is named after the **location** that handled the request (`location /`), as `http.route`. It covers the request from start to last byte: the client upload, the retries, the upstream time, everything. Upstream attempts aren't separate child spans, so for "which server, how many tries" you go back to the access log line with the same `trace_id`. The span ID NGINX put in the outgoing `traceparent` is its own span's ID, so the shop's span (if the shop recorded one) would be its child: the edge appears in the middle of the app's trace.
</details>

**Sampling.** Recording every request is expensive at scale. In the `http` block, after `otel_service_name kestrel-edge;`, add a 10% decision:
```nginx
    # file: lab/work/d1/nginx.conf (http block)
    split_clients "$otel_trace_id" $sampled {
        10%  on;
        *    off;
    }
```
and in the `:8110` server change `otel_trace on;` to `otel_trace $sampled;`. Then:
```bash
# host, lab/
./lab.sh reload; sleep 1
shop set trace=1 > /dev/null; since=$(date +%s)
load 200 /browse > /dev/null
shop set trace=0 > /dev/null
docker logs --since "$since" s10-apps 2>&1 | grep -o 'traceparent=[^ ]*' | grep -c -- '-01$'
r /browse -H 'traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4799-00f067aa0ba902b7-01' | grep traceparent
```
`shop set trace=1` makes the shop print each request's `traceparent` to its container log. **Expected:** about 20 of the 200 arrived with the sampled flag `-01`. But the mobile app's request, sent with `-01`, now usually reaches the shop with **`-00`**.

<details>
<summary>What just happened to the mobile app's trace, and how do you keep a 10% ratio for new traces without breaking it?</summary>

The edge made its own 10% decision and overruled the caller's. The trace ID passes on, but the flag now says "don't record", so the shop drops its spans, and the app team's trace ends at the edge 90% of the time. The rule is **parent-based sampling**: if a caller already decided, follow it, and only decide for traces that start here. In the `http` block, after the `split_clients` block:
```nginx
    map $otel_parent_id $trace_it {
        ""       $sampled;               # no incoming traceparent: our 10%
        default  $otel_parent_sampled;   # the caller decided: follow it
    }
```
and `otel_trace $trace_it;` in the `:8110` server. That's what NGF's `ObservabilityPolicy` offers as its `parent` strategy. Try it if you have time: the `-01` request then keeps `-01`.
</details>

### Activity 3.6: Dashboards From an Exporter (8 min)
Open **Grafana** (http://127.0.0.1:8111) → Dashboards → folder **Kestrel** → **NGINX** (the exporter's own dashboard). Generate traffic and watch it:
```bash
# host, lab/
load 20000 /browse 20
```
**Expected:** the request rate climbs on the dashboard, and the connections panels show active and waiting connections. Now open **Node Exporter Full** from the same folder, or ask Prometheus directly:
```bash
# host, lab/
prom node_sockstat_TCP_inuse
prom node_sockstat_TCP_tw
prom node_netstat_TcpExt_ListenOverflows
prom 'node_filefd_allocated'
```
**Expected:** a handful of TCP sockets in use (under 20), a few hundred or fewer in TIME_WAIT right after the load, `ListenOverflows` 0, and thousands of allocated file descriptors.

<details>
<summary>The lab host runs two kind clusters and dozens of containers, with far more than 20 TCP sockets open. Why does node_exporter report so few, and why is the file descriptor number so much bigger?</summary>

`s10-node` runs inside the **edge's network namespace** (`--network container:s10-edge`). The socket and TCP counters (`/proc/net/sockstat`, `/proc/net/netstat`) are per namespace, so it reports the edge's sockets: its listeners, its client and upstream connections. That's what you want for Sprint 4's "is the accept queue overflowing" question: the edge's listen queue lives in that namespace. File descriptors (`/proc/sys/fs/file-nr`) and CPU and memory are **not** namespaced, so those are the whole host's. A node_exporter in its own container, with neither `--network host` nor a shared namespace, would show its own sockets only and miss both the host and the edge.
</details>

### Activity 3.7: Build a Module, Then See Per-Server Numbers (17 min)
The exporter can't tell you which server failed or how the cache behaves. VTS can, but it isn't in any nginx image: you compile it. Look at the build first:
```bash
# host, lab/
cat vts/Dockerfile
docker exec s10-edge nginx -V 2>&1 | head -2
```
The Dockerfile downloads the nginx **1.31.11** source (the version the edge runs, from `nginx -V`) and the VTS source, runs `./configure --with-compat --add-dynamic-module=...` and `make modules`, and copies out a single `.so`. Build it:
```bash
# host, lab/
./lab.sh vts
```
**Expected:** about 35 seconds the first time, ending with `modules/ngx_http_vhost_traffic_status_module.so` (about 670 KB). Load and enable it in `work/d1/nginx.conf`:

1. Main context, after the `ngx_otel_module` line. The path is relative to the lab prefix, `/lab/`:
```nginx
# file: lab/work/d1/nginx.conf (main context)
load_module modules/ngx_http_vhost_traffic_status_module.so;
```
2. In the `http` block, after the `access_log logs/d1-access.json json;` line:
```nginx
    # file: lab/work/d1/nginx.conf (http block)
    vhost_traffic_status_zone;
```
3. In the **`:8080` status server** (not `:8110`), after the `location = /stub_status { ... }` block:
```nginx
        # file: lab/work/d1/nginx.conf (server listening on 8080)
        location /status {
            vhost_traffic_status_display;
            vhost_traffic_status_display_format html;
        }
```
```bash
# host, lab/
./lab.sh reload
docker exec s10-edge curl -s http://127.0.0.1:8080/status/format/json | head -c 300; echo
```
**Expected:** a JSON document starting with `{"hostName":"edge","moduleVersion":"v0.2.7"`. Prometheus already scrapes `/status/format/prometheus` on :8080 (job `vts` in `d1/prometheus.yml`), and the target turns UP within 5 seconds: check at http://127.0.0.1:8113/targets.

**Import a community dashboard.** In Grafana: Dashboards → New → **Import** → type **14824** → Load → pick the **Prometheus** data source → Import. That's "Nginx VTS Stats", built for VTS's own Prometheus metrics. Then make something to see:
```bash
# host, lab/
for i in 1 2 3; do rh '/catalog/tent?delay=1500' | grep X-Cache; done; sleep 6
for i in 1 2; do rh '/catalog/tent?delay=1500' | grep X-Cache; done
shop set copy=shop-2 fail=1; load 300 /browse; shop set copy=shop-2 fail=0
sleep 6
prom 'nginx_vts_server_cache_total{host="*"} > 0'
prom 'nginx_vts_upstream_requests_total{code="5xx"}'
```
**Expected:** `X-Cache` goes MISS (1.5 s), HIT, HIT, then after the 5-second TTL, **STALE** and **UPDATING**, both instant. `prom` shows the cache counters by status (`miss`, `hit`, `stale`, `updating`) and 5xx counted **per backend**: about 100 on `10.60.0.20:9002`, 0 on the others. The VTS dashboard shows the same, plus per-upstream response times. VTS's own HTML page is at `/status` on :8080 (`docker exec s10-edge curl -s http://127.0.0.1:8080/status | head`).

<details>
<summary>STALE then UPDATING: what did each of those two requests get, and which counter would tell you that stale serving is hiding a broken origin?</summary>

* **STALE:** the first request after the entry expired. It got the expired copy at once, and, because of `proxy_cache_background_update on`, it started a background refresh.
* **UPDATING:** a request that arrived while that refresh was still running (the origin takes 1.5 s). It also got the expired copy.

Both are fast, so the client sees nothing wrong. If the origin breaks, `proxy_cache_use_stale error timeout` keeps serving stale answers with no end, and only a rising **stale** count against a flat **miss/expired** count shows it. `stub_status` and the exporter can't show this at all. That's what you'd alert on.
</details>

<details>
<summary>Next month nginx 1.31.12 comes out and you update the edge image. What happens to this module?</summary>

`nginx -t` fails with `module "/lab/modules/ngx_http_vhost_traffic_status_module.so" version 1031011 instead of 1031012`, and the reload is refused (a restart would fail outright). A dynamic module is tied to the exact version it was compiled against. The upgrade process must rebuild every third-party module first (`./lab.sh vts` with the new `NGINX_VERSION`), in CI, before the new image ships. No vendor supports VTS: if it misbehaves, it's yours.
</details>

---

## 4. Day 1 Concept Examination (10-Question Randomized Quiz)

```bash
# host, any directory (a second terminal)
cd /srv/nginx-journey && python3 -m http.server 8090
```
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=10&day=1**

Then the optional side quest, NGINX Plus monitoring and NGINX One Console: [`day_01_enterprise.md`](day_01_enterprise.md).

When you're done: `./lab.sh down` (Day 2 starts with its own `./lab.sh up d2`, which also removes Day 1's containers).

## 5. Takeaways
* Open source NGINX counts seven things (`stub_status`). Status codes, per-server numbers, latency and cache behavior come from the access log, a third-party module, or NGINX Plus.
* `$request_time` includes reading the client's body. The upstream clocks start at the connect. Retries turn the `$upstream_*` variables into lists (`502, 200`), and the client never sees the failed attempt.
* `escape=json` keeps JSON logs valid, but you write the structure. `buffer=`/`flush=` trades write calls for late, out-of-order and losable lines.
* The OTel module gives one span per request, named after the location, joins or starts the W3C trace (`otel_trace_context propagate`), and samples by variable. A local percentage overrules callers unless you follow `$otel_parent_sampled`.
* A dynamic module is compiled against one exact nginx version (`--with-compat`) and has to be rebuilt for every upgrade. VTS gives per-server, per-upstream and per-cache-status counters, `STALE`/`UPDATING` included.
* Kernel network counters belong to a network namespace: monitor the edge's namespace, not the host's.
