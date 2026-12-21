# Sprint 10 &bull; Day 3: Defend: A WAF in Front of the Shop
**Day:** 3 of 3  
**Estimated Time:** 120 Minutes (35 concepts, 5 setup, 65 activities, 15 quiz)  
**Theme:** On BIG-IP, a WAF is a module you provision: Advanced WAF (ASM) with a policy builder, learning suggestions, staging and a GUI for every violation. Open source NGINX has no WAF at all. Today you put the open source option in front of Kestrel Outfitters: **ModSecurity v3** with the **OWASP Core Rule Set** (CRS). You start in detection mode, read the audit log, switch to blocking, fix two real false positives the right way, see what a higher paranoia level costs, find the body-size setting that turns into a bypass, and measure what the WAF costs in latency. NGINX's own checks run first, and some attacks never get as far as the WAF.

> **This day stands alone.** `./lab.sh up d3` starts everything. You need nothing from Days 1 or 2.

---

## 1. Concepts to Understand (35 Minutes)

### 1.1 The Pieces
* **ModSecurity v3** (libmodsecurity) is a WAF **engine**: it parses requests, runs rules written in the SecRule language, and keeps per-transaction variables. It knows nothing about attacks on its own. It was a Trustwave project, and was handed to **OWASP** in 2024.
* **ModSecurity-nginx** is the **connector**: a dynamic module (`ngx_http_modsecurity_module.so`) that hands each request to libmodsecurity. Directives: `modsecurity on|off`, `modsecurity_rules_file`, `modsecurity_rules`, `modsecurity_transaction_id`.
* The **OWASP Core Rule Set** (CRS, 4.31 today) is the **rules**: generic attack detection (SQL injection, XSS, path traversal, remote command execution, scanners, protocol violations) that knows nothing about your application.
* F5 sold an "NGINX ModSecurity WAF" module for Plus until its **end of life in March 2024**. F5's WAF for NGINX today is **F5 WAF for NGINX** (formerly NGINX App Protect, the extension), built on the BIG-IP Advanced WAF engine. ModSecurity + CRS is the open source path, community-supported.

### 1.2 Anomaly Scoring
CRS doesn't block on the first rule that matches. Each matching rule **adds to a score** (critical 5, error 4, warning 3, notice 2) and passes. At the end of the request phase, rule **949110** compares the total with `tx.inbound_anomaly_score_threshold` (default **5**: one critical match blocks), and rule **980170** writes a summary. A response-side score (959100) works the same way for responses, when response inspection is on.

| Setting (crs-setup.conf) | Default | Effect |
| :--- | :--- | :--- |
| `tx.blocking_paranoia_level` | 1 | Which rules count toward blocking: PL1 (the fewest false positives) to PL4 (the strictest) |
| `tx.detection_paranoia_level` | = blocking level | Rules up to this level **run and log**, but only those up to the blocking level add to the blocking score |
| `tx.inbound_anomaly_score_threshold` | 5 | Total that blocks a request |

### 1.3 Detection First: `SecRuleEngine`
* `DetectionOnly`: every rule runs and logs, nothing is blocked. That's how a WAF is introduced: run it on real traffic, read what it would have blocked, fix the false positives, **then** block. BIG-IP's equivalent is **transparent** enforcement mode, with signatures in staging.
* `On`: blocking (default status 403). `Off`: the connector still runs, the engine does nothing.
* The **audit log** (`SecAuditLog`, JSON here) records the transactions that matter (`SecAuditEngine RelevantOnly`): each matched rule with its ID, message and the data it matched. It's the equivalent of BIG-IP's request log in the security event logs. Rule IDs tell you the family: 920 protocol, 930 file access/LFI, 932 command execution, 941 XSS, 942 SQL injection, 913 scanners.

### 1.4 False Positives, and Fixing Them Narrowly
Generic rules match legitimate input: a support question that mentions `C:\Program Files`, a review with `'` and `--`, an analytics beacon posting `text/plain`. The fix is an **exclusion**, as narrow as possible:

| Fix | Effect | How narrow |
| :--- | :--- | :--- |
| `ctl:ruleRemoveTargetById=930120;ARGS:question` | Rule 930120 skips one parameter | One rule, one field (on the paths your condition selects) |
| `ctl:ruleRemoveById=920420` | The rule doesn't run for this request | One rule, every field |
| `SecRuleRemoveById 930120` (at startup) | The rule never runs anywhere | One rule, the whole site |
| A lower paranoia level, a higher threshold, `modsecurity off` on a location | Less detection everywhere | Not narrow at all |

* **Where exclusions go:** a `ctl:` rule must run **before** the CRS rule it changes, in phase 1 or 2, so it goes in a file included **before** the CRS (`before-crs.conf`). `SecRuleRemoveById` and `SecRuleUpdateTargetById` change rules that are already loaded, so they go **after** (`after-crs.conf`).
* Every exclusion is a hole. Scope it with a condition (`REQUEST_FILENAME "@streq /support"`) and comment why it's there.
* CRS ships **application exclusion packages** (plugins) for WordPress, Drupal, Nextcloud and others, maintained by the CRS project.

### 1.5 Request Bodies and the Partial-Processing Bypass
* ModSecurity buffers the request body to inspect it. `SecRequestBodyNoFilesLimit` (128 KB here, CRS's recommended default) limits the body without file uploads. `SecRequestBodyLimit` limits it with uploads.
* `SecRequestBodyLimitAction`: **`Reject`** refuses a larger body. **`ProcessPartial`** inspects the first part and passes the rest **uninspected**. Combined with a missing `REQBODY_ERROR` rule, that's a well-known bypass: pad the body to past the limit and put the attack after it.
* **NGINX's limits come first.** `client_max_body_size` (default **1m**) refuses a larger body with **413** before ModSecurity sees it. NGINX also refuses malformed requests (a URI that climbs above the root, bad headers) with **400** before any module runs. Those requests never reach the audit log, and the access log is the only place they appear.

### 1.6 What the WAF Costs
Each request runs hundreds of rules (859 at PL1 today), with transformations and regular expressions, inside the NGINX worker, **synchronously**. On a fast backend it's measurable. Static content that needs no inspection is the first thing to exempt (`modsecurity off;` on that location). Each reload re-parses the whole rule set (about 8 s here), and **memory** grows with each worker. Response body inspection (`SecResponseBodyAccess On`) costs more.

### 1.7 BIG-IP Lens

| Need | BIG-IP Advanced WAF | ModSecurity + CRS |
| :--- | :--- | :--- |
| Rules | Attack signatures (F5-maintained, staged, updated) + violations | CRS (community) + your own SecRules |
| Observe before blocking | Transparent mode, signature staging | `SecRuleEngine DetectionOnly`, `detection_paranoia_level` |
| Decision | Per violation: alarm / block / learn | Anomaly score vs threshold |
| False positives | Learning suggestions, disable a signature on a parameter, in the GUI | Hand-written `ctl:` exclusions |
| Positive security (allowed URLs, parameters, types) | Policy builder learns it | You write it yourself (CRS is negative security only) |
| Data masking | DataGuard | Not available |
| Block page | Configurable response page with a **support ID** | NGINX's 403 (or your `error_page`) + `$request_id` in the audit log |
| Bot defense, L7 DoS, credential stuffing | Built in | Not available |

### 1.8 OWASP Top 10: Where the WAF Helps
A WAF is a filter in front of the application, not a fix inside it. It's strong against **injection** (A03: SQL, OS command, XSS) and catches some of **security misconfiguration** (A05) and **vulnerable components** (A06, via virtual patches: a rule for a known exploit until the application is fixed). It does little or nothing for **broken access control** (A01: requesting another customer's order with a valid session), **insecure design** (A04), or **identification and authentication failures** (A07). Native NGINX adds its own layers: `limit_req` against brute force (Sprint 5), `auth_jwt`/`auth_request` (Sprint 7), request size limits and header checks.

### 1.9 How NIC and NGF Do This
* **NIC** has no ModSecurity integration. Its WAF is **F5 WAF for NGINX** (Plus only): the WAF modules are in the NIC image, and a **`Policy`** resource with a `waf` section (enable, an `apBundle` compiled policy, `securityLogs`) is attached to a VirtualServer or VirtualServerRoute. With WAF v5, policies are compiled bundles, as in the extension.
* **NGF** (since around 2.6, Plus only) has a **`WAFPolicy`** resource that targets a Gateway, an HTTPRoute or a GRPCRoute, names where the compiled policy comes from (NGINX Instance Manager, NGINX One Console, or an HTTP URL), and is turned on in the `NginxProxy` resource with the `nginx-plus-f5waf` data plane image. Check the current NGF documentation for its exact fields.
* In both, ModSecurity would take custom snippets (NIC `server-snippets`, NGF `SnippetsFilter`) and a custom image. It's possible, but not a supported path.

---

## 2. Lab Setup (5 Minutes)

### Where commands run
Everything runs on the **lab host**, in `/srv/nginx-journey/sprints/sprint-10/lab`, unless a step says otherwise.

| Comment at the top of a block | Where |
| :--- | :--- |
| `# host, lab/` | The lab host, in `/srv/nginx-journey/sprints/sprint-10/lab`, after `source helpers.sh` |
| `# file: lab/work/d3/...` | A working file: edit it with your editor. `lab/work/` is yours: git ignores it. |

### Step 1: Start Day 3
```bash
# host, any directory
cd /srv/nginx-journey/sprints/sprint-10/lab
./lab.sh up d3
source helpers.sh
```
The first run pulls `owasp/modsecurity-crs` (about 100 MB). Loading the rule set takes about 8 seconds. **Expected:** `ModSecurity: rules loaded inline/local/remote: 0/859/0`, `SecRuleEngine DetectionOnly`, and `Sprint 10 Day 3 is ready to go.`

| What | Where |
| :--- | :--- |
| The WAF edge | `s10-waf`, http://localhost:8110 (`r` and `rh` helpers). NGINX 1.30.9 + ModSecurity 3.0 + CRS 4.31, from the official `owasp/modsecurity-crs` image, but started with **your** configuration only: the image's templates are bypassed. |
| The shop | `s10-apps`, shop-1 on 10.60.0.20:9001 |
| NGINX config | `work/d3/nginx.conf` |
| ModSecurity config | `work/d3/modsec/main.conf` includes, in order: `engine.conf` (engine settings), `crs-setup.conf` (CRS settings), `before-crs.conf` (your exclusions that run first), the CRS rules (inside the image, `/opt/owasp-crs/rules/`), `after-crs.conf` (your exclusions that change loaded rules) |
| Logs | `logs/d3-access.log` (`alog`), `logs/d3-error.log` (`elog`), `logs/d3-audit.json` (`audit N`: the last N audit entries, one line per matched rule) |

`./lab.sh reload` tests and reloads NGINX, then waits the 8 seconds ModSecurity needs. Read `engine.conf` and `crs-setup.conf` now: they're short, and every setting has a comment.

---

## 3. Hands-on Guided Discovery Activities (65 Minutes)

### Activity 3.1: Detection Only (10 min)
`attack NAME` sends a canned attack: `sqli`, `xss`, `traversal`, `scanner` (sqlmap's User-Agent), `rce`.
```bash
# host, lab/
for a in sqli xss traversal scanner rce; do echo "$a: $(attack $a | head -1)"; done
audit 4
```
**Expected:** `sqli`, `xss`, `scanner` and `rce` answer `<- 200`: nothing is blocked. `traversal` answers **`<- 400`**. The audit log has four entries, each with the rules that matched and its total score:
* sqli: `942100 SQL Injection Attack Detected via libinjection`, `949110 Inbound Anomaly Score Exceeded (Total Score: 5)`
* xss: five 941xxx rules, total score 25
* scanner: `913100 Found User-Agent associated with security scanner`
* rce: `930120 OS File Access Attempt`, `932160 Remote Command Execution: Unix Shell Code Found`, total score 10

<details>
<summary>The traversal attack isn't in the audit log at all. Who answered 400, and why does it matter?</summary>

NGINX did, before ModSecurity ran. The URI `/files/..%2f..%2f..%2fetc%2fpasswd` decodes to a path that climbs above the root, and NGINX's URI normalization refuses that with 400 Bad Request. `elog` shows nothing either, and the access log line is the only record. It matters in two ways: NGINX's own parsing is a security layer (malformed requests, oversized headers, bodies over `client_max_body_size`), and a dashboard built only on the WAF's logs misses every attack that NGINX stopped first.
</details>

### Activity 3.2: Blocking (5 min)
In **`work/d3/modsec/engine.conf`**, change `SecRuleEngine DetectionOnly` to `SecRuleEngine On`. In **`work/d3/nginx.conf`**, in the `:8110` server, after `modsecurity_rules_file /lab/work/d3/modsec/main.conf;`, add:
```nginx
        # file: lab/work/d3/nginx.conf (server listening on 8110)
        modsecurity_transaction_id "$request_id";   # the audit log uses the access log's request ID
```
```bash
# host, lab/
./lab.sh reload
attack sqli
alog 1
audit 1 | head -1
```
**Expected:** `<- 403` and NGINX's `403 Forbidden` page. The access log line ends with `id=` and a 32-character hex ID, and the audit entry's `id=` is **the same** ID. Use that to go from a customer's complaint (the access log) to the rule that blocked them (the audit log).

### Activity 3.3: Two False Positives (15 min)
Real customers, real requests:
```bash
# host, lab/
r /support -d 'question=The installer says it cannot write to C:\Program Files\Kestrel. What do I do?' | head -1
r /beacon -H 'Content-Type: text/plain;charset=UTF-8' --data-binary '{"event":"view","item":"tent-2p"}' | head -1
audit 2
```
**Expected:** both `<- 403`.
* `/support`: `930120 OS File Access Attempt [Matched Data: program files found within ARGS:question ...]`. A Windows path in a support question.
* `/beacon`: `920420 Request content type is not allowed by policy [|text/plain|]`. The storefront's analytics script uses the browser's `navigator.sendBeacon()`, which posts `text/plain`. CRS allows form, multipart, JSON and XML bodies by default.

<details>
<summary>Before you write a fix: list three ways to make both requests pass, from the widest to the narrowest. Which do you choose, and why?</summary>

1. **Widest:** lower the score's effect (raise the threshold, turn the engine off on those paths with `modsecurity off;` in a location). Every attack on `/support` gets through too.
2. **Middle:** remove the rule for the site (`SecRuleRemoveById 930120` in `after-crs.conf`). File-access detection is gone for every parameter of every URL.
3. **Narrowest:** on `/support` only, rule 930120 skips the `question` parameter, and everything else on `/support` is still checked by 930120. On `/beacon` only, rule 920420 doesn't run (it checks the content type, which is a property of the whole request, so there's no narrower target).

Choose the narrowest fix that works. Each exclusion is a hole an attacker can look for, and its size is your decision.
</details>

Add both exclusions at the end of **`work/d3/modsec/before-crs.conf`**:
```
# file: lab/work/d3/modsec/before-crs.conf (append)

# Support questions may name Windows paths: rule 930120 (OS file access) skips ARGS:question on /support only
SecRule REQUEST_FILENAME "@streq /support" \
    "id:10001,phase:1,pass,nolog,ctl:ruleRemoveTargetById=930120;ARGS:question"

# The storefront's analytics beacon (navigator.sendBeacon) posts text/plain: allow that content type on /beacon only
SecRule REQUEST_FILENAME "@streq /beacon" \
    "id:10002,phase:1,pass,nolog,ctl:ruleRemoveById=920420"
```
```bash
# host, lab/
./lab.sh reload
r /support -d 'question=The installer says it cannot write to C:\Program Files\Kestrel. What do I do?' | head -1
r /beacon -H 'Content-Type: text/plain;charset=UTF-8' --data-binary '{"event":"view","item":"tent-2p"}' | head -1
r /support -d 'name=C:\Program Files&question=hi' | head -1
r /reviews -H 'Content-Type: text/plain' --data-binary 'hello' | head -1
r /support -d 'question=;cat /etc/passwd' | head -1
```
**Expected:** `<- 200`, `<- 200`, then **`<- 403`** three times: the exclusion doesn't cover another parameter on `/support`, nor `text/plain` on another URL. The last one is the interesting one: `question` is no longer checked by 930120, but **932160** (command execution) still catches `;cat /etc/passwd` in it.

### Activity 3.4: Paranoia Level 2 (10 min)
In **`work/d3/modsec/crs-setup.conf`**, in rule 900000, change `tx.blocking_paranoia_level=1` to `tx.blocking_paranoia_level=2`:
```bash
# host, lab/
./lab.sh reload
for c in "O'Brien's review: 5 stars -- best stove ever" "<b>Five stars</b>" "select the right size from the drop down" "Great tent; would buy again & again"; do
  echo "$(r /reviews --data-urlencode "comment=$c" | head -1)  $c"
done
audit 3
```
**Expected:** the first three answer `<- 403`, and only the last one passes. The audit log shows 942xxx (SQL injection) rules at PL2: `942300`/`942440` for `' --`, `941320` + `942131` for `<b>Five`, `942260` for `select ... from`. Product reviews are free text, and free text looks like SQL.

<details>
<summary>You want PL2's extra detection on the record without blocking reviews. Which single setting does that?</summary>

`tx.detection_paranoia_level=2` with `tx.blocking_paranoia_level=1`: rules up to PL2 run and are logged, and only PL1 rules count toward the blocking score. Change rule 900000 to `setvar:tx.blocking_paranoia_level=1,setvar:tx.detection_paranoia_level=2`, reload, and send `<b>Five stars</b>` again: `<- 200`, and the audit log still lists 941320 and 942131. It's the CRS equivalent of BIG-IP's signature **staging**: you see what a stricter policy would do, on real traffic, before it does it. Then you raise the blocking level with exclusions for the fields that need them.
</details>

Set the paranoia level back to 1 (`tx.blocking_paranoia_level=1`, and remove `detection_paranoia_level` if you added it), and `./lab.sh reload`.

### Activity 3.5: Large Bodies (10 min)
Make three review bodies, each with a SQL injection **at the end**:
```bash
# host, lab/
python3 -c "print('comment=' + 'a'*60000 + '&x=1%27%20OR%20%271%27%3D%271', end='')" > temp/review-60k.txt
python3 -c "print('comment=' + 'a'*140000 + '&x=1%27%20OR%20%271%27%3D%271', end='')" > temp/review-140k.txt
python3 -c "print('comment=' + 'a'*2000000, end='')" > temp/review-2m.txt
for f in 60k 140k 2m; do echo "$f: $(r /reviews --data-binary @temp/review-$f.txt | head -1)"; done
audit 1 | head -2; elog 1 | cut -c1-120
```
**Expected:** `60k: <- 403` (inspected, the injection found), `140k: <- 400` (the audit log: `200002 Failed to parse request body.`, because it's over `SecRequestBodyNoFilesLimit`), `2m: <- 413`, and the error log: `client intended to send too large body: 2000008 bytes`. NGINX's `client_max_body_size` (1m) stopped it before ModSecurity.

Now make the mistake many tuning guides suggest for "large forms get 400". In **`work/d3/modsec/engine.conf`**, change `SecRequestBodyLimitAction Reject` to `SecRequestBodyLimitAction ProcessPartial`, and comment out the `REQBODY_ERROR` rule (both of its lines, with `#`):
```bash
# host, lab/
./lab.sh reload
for f in 60k 140k; do echo "$f: $(r /reviews --data-binary @temp/review-$f.txt | head -1)"; done
```
**Expected:** `60k: <- 403`, **`140k: <- 200`**. The injection after the first 128 KB went to the shop uninspected.

<details>
<summary>Customers with long reviews get 400. What's the safe way to let them through?</summary>

Raise `SecRequestBodyNoFilesLimit` to the largest body the form legitimately needs (keep `Reject` and the `REQBODY_ERROR` rule), and keep NGINX's `client_max_body_size` as the outer limit, per location if only one form needs it. Then everything that reaches the application has been inspected whole, and anything larger is refused instead of half-checked. The cost is memory: ModSecurity buffers each body it inspects.
</details>

Undo it: `SecRequestBodyLimitAction Reject`, uncomment the `REQBODY_ERROR` rule, `./lab.sh reload`.

### Activity 3.6: What the WAF Costs (10 min)
Serve something that needs no inspection: the image's own static page. In **`work/d3/nginx.conf`**, in the `:8110` server, after the `location / { ... }` block:
```nginx
        # file: lab/work/d3/nginx.conf (server listening on 8110)
        location /static/ {
            alias /usr/share/nginx/html/;
        }
```
```bash
# host, lab/
./lab.sh reload
load 5000 '/static/index.html?q=tent' 20 | grep -E 'Average|Requests/sec'
```
Note the numbers. Then turn the WAF off for static files only: in `location /static/`, after the `alias` line, add `modsecurity off;`:
```bash
# host, lab/
./lab.sh reload
load 5000 '/static/index.html?q=tent' 20 | grep -E 'Average|Requests/sec'
load 5000 '/static/index.html?q=1%27%20OR%20%271%27%3D%271' 20 | grep -E '\[2|\[4'
```
**Expected** (your numbers will vary, the ratio won't): with the WAF, an average of about **45 ms** and about **430 requests/s**. Without it, under **1 ms** and about **23,000 requests/s**: some 50 times faster. And the SQL injection on the static path now gets `[200] 5000 responses`.

<details>
<summary>Static files ran ~50× faster without the WAF. Would the shop's pages see the same gain? And what did <code>modsecurity off</code> just cost?</summary>

* **Not 50×:** a static file costs NGINX almost nothing, so the WAF is almost all of its latency. A real application page that takes 50 ms to render sees the WAF's few milliseconds per request (this lab has a single worker on a small box, with 20 concurrent clients queued behind it) as a smaller share. The rule of thumb: the WAF costs CPU per request, and it matters most where everything else is cheap, which is exactly where you can exempt it.
* **The cost:** nothing on `/static/` is inspected, so a request for a static path with an attack in the query string passes. Here it hits a file, so it's harmless. But if `/static/` is ever proxied to an application, the exemption goes with it. Exempt by what the location serves, and make sure it stays that way.
</details>

### Activity 3.7: Read Back the Day (5 min)
```bash
# host, lab/
grep -c . logs/d3-audit.json
docker stats --no-stream s10-waf --format '{{.MemUsage}}'
cat work/d3/modsec/before-crs.conf | grep -v '^#' | grep .
```
**Expected:** a couple of dozen audit entries, about **65 MB** for the WAF container with one worker (each extra worker loads its own copy of the rules), and your two exclusions. That's your WAF change record: every exclusion with the reason above it, in a file that belongs in version control.

---

## 4. Day 3 Concept Examination (10-Question Randomized Quiz)

```bash
# host, any directory (a second terminal)
cd /srv/nginx-journey && python3 -m http.server 8090
```
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=10&day=3**

Then the optional side quest, F5 WAF for NGINX: [`day_03_enterprise.md`](day_03_enterprise.md).

When you're done: `./lab.sh down`.

## 5. Takeaways
* Open source NGINX has no WAF. ModSecurity v3 (the engine) + its NGINX connector + the OWASP Core Rule Set (the rules) is the open source path. F5's NGINX ModSecurity module reached end of life in 2024, and F5's WAF for NGINX is F5 WAF for NGINX.
* CRS scores: each match adds to an anomaly score, and rule 949110 blocks at the threshold (5 = one critical match). Start with `DetectionOnly`, read the audit log, then block.
* Fix false positives with the narrowest exclusion (`ctl:ruleRemoveTargetById` on one parameter of one path), in a file loaded **before** the CRS for `ctl:` rules. Use `detection_paranoia_level` to see a stricter level before it blocks.
* `ProcessPartial` without a `REQBODY_ERROR` rule is a bypass. NGINX's own 400s and 413s happen before the WAF, so they never show in its logs.
* The WAF costs CPU per request (859 rules at PL1), and memory and reload time per worker. Exempt only locations that need no inspection.
