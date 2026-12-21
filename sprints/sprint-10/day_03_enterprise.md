# Sprint 10 &bull; Day 3 (Optional) Enterprise Extension: F5 WAF for NGINX
**Day:** Optional, after Day 3  
**Estimated Time:** 35 Minutes (10 concepts, 5 setup, 20 hands-on)  
**Theme:** On Day 3 you wrote every exclusion by hand and had no way to hide a card number in a response. **F5 WAF for NGINX** (formerly NGINX App Protect WAF) is the BIG-IP Advanced WAF engine, packaged for NGINX Plus: F5's attack signatures, violations, a declarative JSON policy, DataGuard, and the familiar support-ID block page. Version 5 splits it into containers: a **compiler** turns your JSON policy into a bundle, a **config manager** loads it, an **enforcer** inspects the traffic, and NGINX Plus only connects them. You'll compile a policy, watch it block, find the block page's status code surprise, mask card numbers, and run it transparently.

> **Needs:** the Day 3 lab up (`./lab.sh up d3`), your NGINX Plus license at `~/plus/license.jwt`, and `docker login private-registry.nginx.com` done with it ([`docs/nginx-plus-lab.md`](../../docs/nginx-plus-lab.md)). The license must include F5 WAF for NGINX: a trial license from MyF5 does.

---

## 1. Concepts to Understand (10 Minutes)

### 1.1 The Pieces (WAF v5)
| Container | Job | Lab |
| :--- | :--- | :--- |
| **waf-compiler** | Compiles `policy.json` (and a logging profile `log.json`) into `.tgz` bundles, with the current attack signatures built in. Runs once per change, not in the data path. | `./lab.sh plus compile` |
| **waf-config-mgr** | Loads the bundles NGINX names and prepares them for the enforcer | `s10-waf-cfgmgr`, no network |
| **waf-enforcer** | Inspects every request NGINX sends it, and writes the security log | `s10-waf-enforcer`, 10.60.0.65:50000 |
| **NGINX Plus + WAF module** | `app_protect_*` directives: sends each request to the enforcer, acts on the verdict | `s10-pwaf`, http://localhost:8115 (`pr` helper) |

* Compiling ahead of time is the point: a reload with a precompiled bundle takes seconds, not the ~8 s ModSecurity needed to parse the CRS, and the policy is a build artifact you can test in CI.
* The lab borrows the **NIC WAF v5 data plane image** (`nginx-plus-ingress:5.8.2` from `nginx-ic-nap-v5`, NGINX Plus R37.3 + the WAF module) and runs it as plain NGINX with your own configuration, because it's in the registry your license already opens. The official standalone install builds your own NGINX Plus image with the `app-protect-module-plus` package, using the `nginx-repo.crt`/`nginx-repo.key` certificate pair from MyF5 for the package repository. The enforcer, config manager and compiler are the same images either way.

### 1.2 The Policy
A declarative JSON policy, the same model as BIG-IP's declarative WAF policy:
* `template`: `POLICY_TEMPLATE_NGINX_BASE` (the default: signature sets for high-accuracy attacks, the most common violations). A strict policy template adds more.
* `enforcementMode`: `blocking` or **`transparent`** (detect and log only: ModSecurity's `DetectionOnly`).
* Sections for everything Advanced WAF does: signature sets, violations, allowed file types, URLs, parameters, **`data-guard`**, response pages, bot defense, and per-signature or per-parameter overrides (the equivalent of Day 3's exclusions).

### 1.3 What You Get That ModSecurity Doesn't
| | ModSecurity + CRS (Day 3) | F5 WAF for NGINX |
| :--- | :--- | :--- |
| Rules | CRS, community, by version | F5 attack signatures, updated as a package (`signatures 2026.11.26` today), staging |
| Decision | Anomaly score | Per-violation block/alarm, per-signature |
| Hide sensitive responses | Not possible | **DataGuard**: masks card numbers, US SSNs, custom patterns in responses |
| Block page | NGINX's 403 | Response page with a **support ID**, the same as BIG-IP |
| Bot defense, threat campaigns | No | Yes |
| Logs | Audit log | Security log with full violation details (to file, syslog, or a SIEM), plus `$app_protect_*` variables for the access log |
| Inspection | Inside the NGINX worker | In the enforcer, next to NGINX (shared across workers) |
| Management | Files | Files + compiler, or central management in NGINX One Console or NGINX Instance Manager (and NGF's `WAFPolicy` can pull from both) |

---

## 2. Lab Setup (5 Minutes)

```bash
# host, lab/
./lab.sh plus up
```
The first run pulls the four images (about 1.6 GB in all, most of it the compiler) and compiles the starting policy (`plus/waf/policy.json` → `work/plus/waf/`). **Expected:**
```
compiling work/plus/waf/policy.json -> policy.tgz
   {'completed_successfully': True, 'policy_name': 'kestrel', 'error_message': None} signatures 2026.11.26
compiling work/plus/waf/log.json -> log.tgz
   {'completed_successfully': True, 'error_message': None}
  [ok] s10-pwaf running
  [ok] Plus API http://127.0.0.1:8085/api/
```

| File | What |
| :--- | :--- |
| `work/plus/d3.conf` | NGINX Plus: `load_module` the WAF module, `app_protect_enforcer_address`, and in the `:8115` server: `app_protect_enable on`, the policy bundle, the security log |
| `work/plus/waf/policy.json` | Your policy: the base template, `enforcementMode: blocking` |
| `work/plus/waf/log.json` | The logging profile: log illegal requests, messages up to 64 KB |
| `logs/plus-d3-access.log` | Access log with `support_id=`, `outcome=` and `reason=` from the WAF |
| `logs/plus-d3-security.log` | The security log (written by the enforcer) |

`./lab.sh plus compile` recompiles both JSON files, and `./lab.sh plus reload` reloads NGINX, which loads the new bundles. You need both after every policy change. The edge on :8110 (ModSecurity) keeps running alongside.

---

## 3. Hands-on (20 Minutes)

### 3.1 Blocked, With a 200 (6 min)
```bash
# host, lab/
pr '/search?q=tent' | head -2
pr "/search?q=1%27%20OR%20%271%27%3D%271"
tail -2 logs/plus-d3-access.log
```
**Expected:** the first request returns the shop's JSON. The second returns `<- 200` and the page **"The requested URL was rejected. Please consult with your administrator. Your support ID is: 3511…"**. The access log shows `outcome=REJECTED reason=SECURITY_WAF_VIOLATION` with the same `support_id`, and the first line shows `outcome=PASSED`.

<details>
<summary>The attack was blocked, and the status code is 200. Why does that matter, and what do you monitor instead?</summary>

The default response page, like BIG-IP's, is sent with HTTP **200**. Every dashboard, alert and SLO built on status codes (Day 1's 5xx and 4xx rates) counts blocked attacks as successful requests, and an attacker's script can't tell from the status code alone either. Monitor the WAF's own fields: `$app_protect_outcome` (`PASSED`/`REJECTED`) and `$app_protect_outcome_reason` in the access log, and the security log. The response page (and its status code) can be changed in the policy, but many teams keep 200 deliberately.
</details>

Look the support ID up in the security log, as a BIG-IP admin would in the event log:
```bash
# host, lab/
tail -1 logs/plus-d3-security.log | tr ',' '\n' | grep -E '^(support_id|request_status|outcome|attack_type|sig_names|violations)='
```
**Expected:** `support_id="…"` (the one on the page), `request_status="blocked"`, `outcome="REJECTED"`, `sig_names="SQL-INJ expressions like ""OR 1=1"" (8) (Parameter)"`, and `violations="Illegal meta character in value…"`. A customer who reads you the support ID leads you straight to this record.

Try Day 3's false positives too:
```bash
# host, lab/
pr /support -d 'question=The installer says it cannot write to C:\Program Files\Kestrel. What do I do?' | head -1
pr /beacon -H 'Content-Type: text/plain;charset=UTF-8' --data-binary '{"event":"view","item":"tent-2p"}' | head -1
pr /reviews --data-urlencode "comment=O'Brien's review: 5 stars -- best stove ever" | head -1
tail -3 logs/plus-d3-access.log | grep -o 'outcome=.*'
```
**Expected:** all three `outcome=PASSED`, with no exclusions written. `reason=SECURITY_WAF_FLAGGED` means a violation was **alarmed** but not blocked (here, curl is flagged as a non-browser client). The base template blocks only high-accuracy signatures, trading some detection for fewer false positives out of the box. ModSecurity at PL1 blocked two of these three.

### 3.2 DataGuard (7 min)
`/account` returns a customer record:
```bash
# host, lab/
pr /account | grep -E 'card|ssn'
```
**Expected:** `"card": "4111-1111-1111-1111"` and `"ssn": "123-45-6789"`, in clear. Turn on DataGuard: in **`work/plus/waf/policy.json`**, inside `"policy"`, after the `"enforcementMode": "blocking"` line, add a comma and the `data-guard` section. The whole file:
```json
{
  "policy": {
    "name": "kestrel",
    "template": { "name": "POLICY_TEMPLATE_NGINX_BASE" },
    "applicationLanguage": "utf-8",
    "enforcementMode": "blocking",
    "data-guard": {
      "enabled": true,
      "maskData": true,
      "creditCardNumbers": true,
      "usSocialSecurityNumbers": true,
      "enforcementMode": "ignore-urls-in-list",
      "enforcementUrls": []
    }
  }
}
```
```bash
# host, lab/
./lab.sh plus compile && ./lab.sh plus reload
sleep 3; pr /account | grep -E 'card|ssn'
tail -3 logs/plus-d3-error.log | cut -c1-160
```
**Expected:** compile in a few seconds, then `"card": "***************1111"` and `"ssn": "*******6789"`. The error log shows `APP_PROTECT received config_set response …, compilation status: successful`. `ignore-urls-in-list` with an empty list means "every URL". List URLs there that must return the data unmasked (an internal billing API, for example).

<details>
<summary>On Day 3 you turned response body inspection off in ModSecurity for performance. What would it take to do this with ModSecurity + CRS?</summary>

`SecResponseBodyAccess On`, a response body limit, and your own rules to find and rewrite card numbers, which the SecRule language doesn't do well: CRS's response-side rules (95x) **detect** data leakage (SQL errors, stack traces, some card patterns at higher paranoia) and can block the whole response, but they don't **mask** a field and pass the rest. DataGuard's masking, like BIG-IP's, has no open source equivalent in NGINX.
</details>

### 3.3 Transparent Mode (4 min)
In **`work/plus/waf/policy.json`**, change `"enforcementMode": "blocking"` (the policy's own, the first one, not the one inside `data-guard`) to `"enforcementMode": "transparent"`:
```bash
# host, lab/
./lab.sh plus compile && ./lab.sh plus reload
sleep 3; pr "/search?q=1%27%20OR%20%271%27%3D%271" | head -3
tail -1 logs/plus-d3-access.log | grep -o 'outcome=.*'
```
**Expected:** the shop's JSON (the attack reached the application), and `outcome=PASSED reason=SECURITY_WAF_VIOLATION_TRANSPARENT`: what blocking mode would have stopped, logged and passed. Set it back to `"blocking"`, compile and reload.

### 3.4 What It Costs (3 min)
```bash
# host, lab/
docker stats --no-stream s10-pwaf s10-waf-enforcer s10-waf-cfgmgr s10-waf --format '{{.Name}} {{.MemUsage}}'
```
**Expected:** `s10-pwaf` about 7 MB, `s10-waf-enforcer` about **256 MB**, `s10-waf-cfgmgr` about 35 MB, and Day 3's `s10-waf` about 65 MB. NGINX itself stays small, because the policy lives in the enforcer, shared by all workers. ModSecurity loads the rules into every worker. Throughput through the shop is the same for both here (about 400 requests/s): this lab's Python shop is the bottleneck, not either WAF.

---

## 4. Debrief

### What Plus + F5 WAF Changed
* A compiled, declarative policy with F5's signatures: fewer false positives out of the box, reloads without re-parsing rules, a policy you can build and test in CI.
* DataGuard masking, the support-ID block page, transparent mode, a security log a BIG-IP admin can read.
* A separate enforcer that holds the policy once, at the price of more memory overall.

### In BIG-IP Terms
* The JSON policy is the same declarative model Advanced WAF imports and exports. `POLICY_TEMPLATE_NGINX_BASE` is a template, and the signature package is the same idea as BIG-IP's ASU updates.
* `transparent` ≈ transparent enforcement. DataGuard, response pages, support IDs and violations work as they do on BIG-IP.
* What you don't get by default: the GUI policy builder and learning suggestions. NGINX One Console and NGINX Instance Manager manage and deploy policies centrally, and the compiler is the build step.

### Quiz
👉 **http://&lt;lab-host&gt;:8090/quiz.html?sprint=10&day=3&pool=enterprise**

Clean up: `./lab.sh plus down`, then `./lab.sh down`.
