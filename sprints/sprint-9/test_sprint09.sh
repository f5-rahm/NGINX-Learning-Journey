#!/usr/bin/env bash
# ==============================================================================
# Sprint 9 Lab Verification Test Suite: Copperline's Edge on NGINX Gateway Fabric
#
# Usage:   ./test_sprint09.sh            (from sprints/sprint-9, on the host)
# Targets: the kind cluster "s9" (kubeconfig lab/.kube/config) and the Gateway
#          edge/copperline served by NGINX Gateway Fabric on 127.0.0.1:8101 (HTTP)
#          and :8102 (HTTPS), started by lab/lab.sh up.
#
# Runtime: about 2 minutes. Test 3 creates and deletes a namespace "intruder";
#          test 8 restarts arrivals-v1 (a rolling restart); test 9 makes one
#          arrivals pod fail for a while, then repairs it. Test 10 runs grpcurl
#          in a container (image fullstorydev/grpcurl:v1.9.3).
# ==============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB="$SCRIPT_DIR/lab"
export KUBECONFIG="$LAB/.kube/config"
HOST=transit.copperline.test
HTTPS_PORT="${HTTPS_PORT:-8102}"
HTTP_PORT="${HTTP_PORT:-8101}"
CA="$LAB/certs/ca.crt"
K="kubectl --context kind-s9"
GRPCURL=fullstorydev/grpcurl:v1.9.3
PASSED=0
TOTAL=0
TMP=$(mktemp -d)
RUN=$(date +%s)
FAILPOD=""

RED='\033[0;31m'; GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'

record() {
    local ok="$1" msg="$2" detail="${3:-}"
    TOTAL=$((TOTAL + 1)); [ "$ok" = 1 ] && PASSED=$((PASSED + 1))
    if [ "$ok" = 1 ]; then
        echo -e "  ${GREEN}[PASS] Test $TOTAL: $msg${NC}"
    else
        echo -e "  ${RED}[FAIL] Test $TOTAL: $msg${NC}"
        [ -n "$detail" ] && echo -e "         ${YELLOW}$detail${NC}"
    fi
}
podctl() { $K -n transit exec "$1" -- python3 -c "import urllib.request as u; print(u.urlopen(u.Request('http://127.0.0.1:8080$2', method='$3')).read().decode().replace(chr(10),''))" 2>/dev/null; }
served() { podctl "$1" /_ctl/stats GET | python3 -c 'import json,sys; print(json.load(sys.stdin)["served"])' 2>/dev/null || echo "?"; }
cleanup() {
    [ -n "$FAILPOD" ] && podctl "$FAILPOD" "/_ctl/fail?on=0" POST >/dev/null
    $K delete namespace intruder --wait=false >/dev/null 2>&1
    jobs -p | xargs -r kill 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT

# req PATH [curl options]: "STATUS" over HTTPS; the body is in $TMP/body, headers in $TMP/hdr
req() {
    local p="$1"; shift
    curl -s --max-time 20 --resolve "$HOST:$HTTPS_PORT:127.0.0.1" --cacert "$CA" -o "$TMP/body" -D "$TMP/hdr" \
         -w '%{http_code}' "$@" "https://$HOST:$HTTPS_PORT$p"
}
field() { python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get(sys.argv[2], "-"))
except Exception: print("ERR")' "$TMP/body" "$1"; }
# hdr_in_body NAME: a request header the app received (names compared case-insensitively: HTTP/2 lowercases them)
hdr_in_body() { python3 -c 'import json,sys
try: print(next((v for k, v in json.load(open(sys.argv[1]))["headers"].items() if k.lower() == sys.argv[2].lower()), "-"))
except Exception: print("ERR")' "$TMP/body" "$1"; }
fingerprint_served() { echo | timeout 5 openssl s_client -connect 127.0.0.1:$HTTPS_PORT -servername "$1" 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }
fingerprint_file() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }
# cond KIND NAME NS TYPE: the status of condition TYPE (first parent/ancestor/top level that has it)
cond() { $K -n "$3" get "$1" "$2" -o json 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin).get("status",{}); t=sys.argv[1]
lists=[d.get("conditions",[])]+[p.get("conditions",[]) for p in d.get("parents",[])+d.get("ancestors",[])]
print(next((c["status"] for l in lists for c in l if c["type"]==t),"-"))' "$4" 2>/dev/null || echo "-"; }
# grpc [grpcurl options] METHOD: a call to tracker.copperline.test through the Gateway (uses lab/tracker/tracker.proto)
grpc() {
    local args=("$@") m=${args[-1]}; unset 'args[-1]'
    docker run --rm --network host -v "$CA:/c/ca.crt:ro" -v "$LAB/tracker:/p:ro" $GRPCURL -max-time 10 \
        -cacert /c/ca.crt -authority tracker.copperline.test -import-path /p -proto tracker.proto "${args[@]}" "127.0.0.1:$HTTPS_PORT" "$m" 2>&1
}

echo -e "${BOLD}${BLUE}Sprint 9: Copperline's Edge on NGINX Gateway Fabric${NC}"
echo -e "${BLUE}Setup check (lab/lab.sh check)${NC}"
if ! "$LAB/lab.sh" check >"$TMP/check" 2>&1 || ! grep -q 'Gateway Fabric control plane Ready' "$TMP/check"; then
    cat "$TMP/check"
    echo -e "${RED}${BOLD}The lab isn't ready, so nothing was tested.${NC} Start it with: cd $LAB && ./lab.sh up"
    exit 2
fi
docker image inspect $GRPCURL >/dev/null 2>&1 || docker pull -q $GRPCURL >/dev/null 2>&1 \
    || echo -e "  ${YELLOW}couldn't pull $GRPCURL: test 10 will fail${NC}"
echo -e "  ${GREEN}cluster, applications, NGINX Gateway Fabric and NGINX Ingress Controller ready${NC}"
echo -e "${BLUE}Requirements${NC}"

# --- 1. HTTPS with the security team's certificate, read where it lives; HTTP redirected ---------
ref=$($K -n edge get gateway copperline -o jsonpath='{range .spec.listeners[?(@.port==443)]}{range .tls.certificateRefs[*]}{.namespace}/{.name} {end}{end}' 2>/dev/null)
want=$(fingerprint_file "$LAB/certs/copperline.crt"); got=$(fingerprint_served $HOST)
c=$(req /t1-$RUN)
redir=$(curl -s -o /dev/null --max-time 5 -w '%{http_code} %{redirect_url}' -H "Host: $HOST" "http://127.0.0.1:$HTTP_PORT/t1-$RUN?x=1")
if [[ " $ref" == *" certs/copperline-tls "* ]] && [ -n "$got" ] && [ "$got" = "$want" ] && [ "$c" != 000 ] \
   && [ "${redir%% *}" = 301 ] && [ "${redir#* }" = "https://$HOST:$HTTPS_PORT/t1-$RUN?x=1" ]; then
    record 1 "HTTPS on the Gateway serves certs/copperline-tls (read in place); HTTP answers 301 to https://$HOST:$HTTPS_PORT/..."
else
    record 0 "$HOST should be served over HTTPS by Gateway edge/copperline with Secret copperline-tls from namespace certs (not a copy), and plain HTTP should get a 301 to the same URL on https://$HOST:$HTTPS_PORT" \
        "Gateway port-443 certificateRefs: ${ref:-none} | certificate served is copperline.crt: $([ -n "$got" ] && [ "$got" = "$want" ] && echo yes || echo "no${got:+ (a different one)}") | HTTPS status: $c | HTTP: $redir"
fi

# --- 2. The transit routes ----------------------------------------------------------------------
c1=$(req /t2-$RUN); a1=$(field app)
c2=$(req /arrivals/t2-$RUN -H 'X-Canary: no'); a2=$(field app)
c3=$(req /dispatch/t2-$RUN -u dispatcher:radio-check); a3=$(field app)
c4=$(req /arrivalsboard/t2-$RUN); a4=$(field app)
if [ "$c1 $a1" = "200 web" ] && [ "$c2 $a2" = "200 arrivals" ] && [ "$c3 $a3" = "200 dispatch" ] && [ "$c4 $a4" = "200 web" ]; then
    record 1 "/ → web, /arrivals → arrivals, /dispatch → dispatch (and /arrivalsboard is web's)"
else
    record 0 "On $HOST, / should go to web, /arrivals to the arrivals API and /dispatch to dispatch" \
        "/: $c1 $a1 | /arrivals: $c2 $a2 | /dispatch (signed in): $c3 $a3 | /arrivalsboard: $c4 $a4"
fi

# --- 3. /fares from the fares namespace; nobody else attaches -------------------------------------
c=$(req /fares/t3-$RUN); a=$(field app)
fr=$($K -n fares get httproute -o json 2>/dev/null | python3 -c 'import json,sys
n=0
for r in json.load(sys.stdin)["items"]:
    if "transit.copperline.test" in r["spec"].get("hostnames",[]) and any(m.get("path",{}).get("value","").startswith("/fares") for x in r["spec"].get("rules",[]) for m in x.get("matches",[])):
        if any(c["type"]=="Accepted" and c["status"]=="True" for p in r.get("status",{}).get("parents",[]) for c in p["conditions"]): n+=1
print(n)' 2>/dev/null || echo 0)
$K create namespace intruder >/dev/null 2>&1
cat <<EOF | $K apply -f - >/dev/null 2>&1
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: intruder, namespace: intruder}
spec:
  parentRefs: [{name: copperline, namespace: edge}]
  hostnames: ["$HOST"]
  rules:
  - matches: [{path: {type: PathPrefix, value: /intruder-$RUN}}]
    filters: [{type: RequestRedirect, requestRedirect: {hostname: intruder.example, statusCode: 302}}]
EOF
sleep 4
ia=$(cond httproute intruder intruder Accepted)
ic=$(req /intruder-$RUN/x); il=$(grep -i '^location:' "$TMP/hdr" | tr -d '\r' | cut -d' ' -f2)
$K delete namespace intruder --wait=false >/dev/null 2>&1
if [ "$c $a" = "200 fares" ] && [ "$fr" -ge 1 ] && [ "$ia" != True ] && [[ "$il" != *intruder.example* ]]; then
    record 1 "/fares is an HTTPRoute in namespace fares and reaches fares; a route from namespace intruder isn't accepted (Accepted=$ia)"
else
    record 0 "/fares should be an HTTPRoute in namespace fares reaching the fares service, and routes from any namespace other than transit and fares must not attach to the Gateway" \
        "/fares: $c $a | accepted fares-namespace routes for /fares on $HOST: $fr | route from namespace intruder: Accepted=$ia, its path answered $ic${il:+ → $il}"
fi

# --- 4. Fares rate limit --------------------------------------------------------------------------
sleep 3
start=$(date +%s%N)
for i in $(seq 30); do curl -s -o /dev/null --max-time 5 -w '%{http_code}\n' --resolve "$HOST:$HTTPS_PORT:127.0.0.1" --cacert "$CA" "https://$HOST:$HTTPS_PORT/fares/t4-$RUN"; done > "$TMP/t4"
ms=$(( ($(date +%s%N) - start) / 1000000 ))
f200=$(grep -c '^200$' "$TMP/t4"); f429=$(grep -c '^429$' "$TMP/t4"); fother=$((30 - f200 - f429))
for i in $(seq 30); do curl -s -o /dev/null --max-time 5 -w '%{http_code}\n' --resolve "$HOST:$HTTPS_PORT:127.0.0.1" --cacert "$CA" -H 'X-Canary: no' "https://$HOST:$HTTPS_PORT/arrivals/t4-$RUN"; done > "$TMP/t4a"
a429=$(grep -c '^429$' "$TMP/t4a")
sleep 3; after=$(req /fares/t4b-$RUN)
if [ "$f200" -ge 10 ] && [ "$f200" -le 20 ] && [ "$f429" -ge 8 ] && [ "$fother" = 0 ] && [ "$ms" -lt 1500 ] && [ "$a429" = 0 ] && [ "$after" = 200 ]; then
    record 1 "/fares: 30 quick requests → $f200 × 200 and $f429 × 429 in ${ms} ms (the burst isn't paced); /arrivals isn't limited; /fares recovers"
else
    record 0 "/fares should allow each client 5 requests/s plus a burst of 10 served without delay, and answer 429 beyond that; other paths aren't limited" \
        "30 quick /fares requests: $f200 × 200, $f429 × 429, $fother other, in ${ms} ms (a burst served without delay takes well under 1.5 s) | /arrivals 429s: $a429 | /fares 3 s later: $after"
fi

# --- 5. The canary ----------------------------------------------------------------------------------
hv2=0; cv2=0
for i in $(seq 10); do req /arrivals/t5-$RUN -H 'X-Canary: always' >/dev/null; [ "$(field version)" = v2 ] && hv2=$((hv2 + 1)); done
for i in $(seq 10); do req /arrivals/t5-$RUN -b 'lang=en; canary=always' >/dev/null; [ "$(field version)" = v2 ] && cv2=$((cv2 + 1)); done
v1=0; v2=0; other=0
for i in $(seq 200); do
    req /arrivals/t5-$RUN >/dev/null
    case "$(field app) $(field version)" in "arrivals v1") v1=$((v1 + 1));; "arrivals v2") v2=$((v2 + 1));; *) other=$((other + 1));; esac
done
if [ "$hv2" = 10 ] && [ "$cv2" = 10 ] && [ "$other" = 0 ] && [ "$v2" -ge 6 ] && [ "$v2" -le 40 ]; then
    record 1 "Canary: X-Canary: always → v2 (10/10), cookie canary=always → v2 (10/10), everyone else $v1 × v1 / $v2 × v2 of 200"
else
    record 0 "/arrivals should send X-Canary: always and cookie canary=always to v2, and about 10% of other requests to v2 (the rest to v1)" \
        "header → v2: $hv2/10 | cookie → v2: $cv2/10 | 200 plain requests: v1 $v1, v2 $v2 (expected 6–40), other $other"
fi

# --- 6. Dispatch sign-in ------------------------------------------------------------------------------
n=$(req /dispatch/t6-$RUN)
w=$(req /dispatch/t6-$RUN -u dispatcher:wrong-password)
y=$(req /dispatch/t6-$RUN -u dispatcher:radio-check); ya=$(field app); auth=$(hdr_in_body Authorization)
if [ "$n" = 401 ] && [ "$w" = 401 ] && [ "$y $ya" = "200 dispatch" ] && [ "$auth" = "-" ]; then
    record 1 "/dispatch: 401 without or with a wrong password; dispatcher/radio-check gets in, and the app never sees the Authorization header"
else
    record 0 "/dispatch should require Basic sign-in with lab/secrets/htpasswd (401 otherwise), and the dispatch app should never receive the credentials" \
        "no credentials: $n | wrong password: $w | dispatcher/radio-check: $y $ya | Authorization the app received: $auth"
fi

# --- 7. Five seconds at most for arrivals ----------------------------------------------------------------
t0=$(date +%s%N); s1=$(req "/arrivals/slow/t7-$RUN?ms=9000" -H 'X-Canary: no'); e1=$(( ($(date +%s%N) - t0) / 1000000 ))
t0=$(date +%s%N); s2=$(req "/arrivals/slow/t7-$RUN?ms=9000" -H 'X-Canary: always'); e2=$(( ($(date +%s%N) - t0) / 1000000 ))
if [ "$s1" = 504 ] && [ "$s2" = 504 ] && [ "$e1" -ge 4500 ] && [ "$e1" -le 7500 ] && [ "$e2" -ge 4500 ] && [ "$e2" -le 7500 ]; then
    record 1 "A 9-second arrivals answer: 504 after ${e1} ms (v1) and ${e2} ms (v2)"
else
    record 0 "NGINX should wait at most 5 seconds for either arrivals version, then answer 504 (the client must have its answer within about 5 s)" \
        "v1: $s1 after ${e1} ms | v2: $s2 after ${e2} ms (expected 504 after 4.5–7.5 s)"
fi
sleep 1

# --- 8. Zero-downtime restart of arrivals-v1 -----------------------------------------------------------
pre=$(req /arrivals/t8-$RUN -X POST -d 'trip=42' -H 'X-Canary: no')
if [ "$pre" != 200 ]; then
    record 0 "A rolling restart of arrivals-v1 under steady traffic (including POSTs) should not fail a single request" \
        "a POST to /arrivals answered $pre before the restart, so the restart wasn't tried"
else
    before=$($K -n transit get pods -l app=arrivals,version=v1 -o jsonpath='{.items[*].metadata.name}')
    # HTTP/1.1 on purpose: under HTTP/2, NGINX's own reloads (one per endpoint change) occasionally reset a
    # stream (curl exit 16) on both controllers. That isn't what this requirement is about: the pod lifecycle is.
    for w in 1 2 3; do
        ( while [ ! -e "$TMP/stop8" ]; do
            curl -s --http1.1 -o /dev/null --max-time 10 -w '%{http_code}\n' --resolve "$HOST:$HTTPS_PORT:127.0.0.1" --cacert "$CA" \
                 -X POST -d 'trip=42' -H 'X-Canary: no' "https://$HOST:$HTTPS_PORT/arrivals/slow/t8-$RUN?ms=200" || echo "000"
          done >> "$TMP/t8.$w" ) &
    done
    sleep 2
    $K -n transit rollout restart deploy/arrivals-v1 >/dev/null
    $K -n transit rollout status deploy/arrivals-v1 --timeout=180s >/dev/null 2>&1; rs=$?
    sleep 6; touch "$TMP/stop8"; wait
    after=$($K -n transit get pods -l app=arrivals,version=v1 -o jsonpath='{.items[*].metadata.name}')
    cat "$TMP"/t8.* > "$TMP/t8"
    total=$(wc -l < "$TMP/t8"); ok200=$(grep -c '^200$' "$TMP/t8"); bad=$(grep -v '^200$' "$TMP/t8" | sort | uniq -c | tr -s ' ' | tr '\n' ',')
    if [ "$rs" = 0 ] && [ "$before" != "$after" ] && [ "$total" -ge 30 ] && [ "$ok200" = "$total" ]; then
        record 1 "Rolling restart of arrivals-v1 under steady POSTs: $total/$total answered 200"
    else
        record 0 "A rolling restart of arrivals-v1 under steady traffic (including POSTs) should not fail a single request" \
            "rollout finished: $([ $rs = 0 ] && echo yes || echo no) | requests: $total, 200: $ok200, others:${bad:- none}"
    fi
fi

# --- 9. A half-broken arrivals pod ---------------------------------------------------------------------
sleep 2
pre=$(req /arrivals/t9-$RUN -H 'X-Canary: no')
FAILPOD=$($K -n transit get pods -l app=arrivals,version=v1 -o json 2>/dev/null | python3 -c 'import json,sys
for p in json.load(sys.stdin)["items"]:
    ready = any(c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions", []))
    if ready and not p["metadata"].get("deletionTimestamp"):
        print(p["metadata"]["name"]); break' 2>/dev/null)
if [ "$pre" != 200 ] || [ -z "$FAILPOD" ]; then
    record 0 "When one arrivals pod answers 500 to everything, clients should still get 200, and that pod should be left alone for at least 30 s" \
        "/arrivals answered $pre before the test, so it wasn't tried"
    FAILPOD=""
else
    s0=$(served "$FAILPOD")
    podctl "$FAILPOD" "/_ctl/fail?on=1" POST >/dev/null
    for i in $(seq 30); do curl -s -o /dev/null --max-time 10 -w '%{http_code}\n' --resolve "$HOST:$HTTPS_PORT:127.0.0.1" --cacert "$CA" -H 'X-Canary: no' "https://$HOST:$HTTPS_PORT/arrivals/t9-$RUN"; done > "$TMP/t9"
    sleep 15
    for i in $(seq 30); do curl -s -o /dev/null --max-time 10 -w '%{http_code}\n' --resolve "$HOST:$HTTPS_PORT:127.0.0.1" --cacert "$CA" -H 'X-Canary: no' "https://$HOST:$HTTPS_PORT/arrivals/t9-$RUN"; done >> "$TMP/t9"
    s1=$(served "$FAILPOD")
    podctl "$FAILPOD" "/_ctl/fail?on=0" POST >/dev/null; fp=$FAILPOD; FAILPOD=""
    ok200=$(grep -c '^200$' "$TMP/t9"); e500=$(grep -c '^500$' "$TMP/t9"); hits=$(( s1 - s0 ))
    if [ "$ok200" = 60 ] && [ "$hits" -le 1 ]; then
        record 1 "One arrivals pod answering 500: 60/60 clients got 200, and it was sent $hits request(s) in 15+ s"
    else
        record 0 "When one arrivals pod answers 500 to everything (its readiness probe still passes), clients should still get 200, and that pod should be left alone for at least 30 s" \
            "60 requests: $ok200 × 200, $e500 × 500 | the failing pod ($fp) received $hits requests in 15+ s (expected at most 1: the first, which failed over)"
    fi
fi

# --- 10. The vehicle tracker over gRPC, and its canary ----------------------------------------------------
g1=0; g2=0; gerr=""
for i in 1 2 3 4; do
    out=$(grpc -d '{"vehicle":"bus-42"}' copperline.tracker.v1.Tracker/Locate)
    v=$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])' 2>/dev/null)
    [ "$v" = v1 ] && g1=$((g1 + 1)) || gerr=$(echo "$out" | tail -1)
done
for i in 1 2 3 4; do
    out=$(grpc -H 'x-canary: always' -d '{"vehicle":"bus-42"}' copperline.tracker.v1.Tracker/Locate)
    v=$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])' 2>/dev/null)
    [ "$v" = v2 ] && g2=$((g2 + 1)) || gerr=$(echo "$out" | tail -1)
done
if [ "$g1" = 4 ] && [ "$g2" = 4 ]; then
    record 1 "tracker.copperline.test (gRPC over HTTPS): Locate → v1 (4/4); with x-canary: always → v2 (4/4)"
else
    record 0 "tracker.copperline.test should serve copperline.tracker.v1.Tracker over HTTPS on the Gateway: from the tracker service (v1), and from tracker-v2 for calls with the metadata x-canary: always" \
        "plain calls answered by v1: $g1/4 | x-canary: always answered by v2: $g2/4${gerr:+ | last error: $gerr}"
fi

# --- 11. The fares team's own host -----------------------------------------------------------------------
FH=fares.copperline.test
ls=$($K -n fares get listenerset -o json 2>/dev/null | python3 -c 'import json,sys
n=0
for s in json.load(sys.stdin)["items"]:
    if any(l.get("hostname")=="fares.copperline.test" for l in s["spec"].get("listeners",[])) and \
       any(c["type"]=="Programmed" and c["status"]=="True" for c in s.get("status",{}).get("conditions",[])): n+=1
print(n)' 2>/dev/null || echo 0)
gwl=$($K -n edge get gateway copperline -o jsonpath='{.spec.listeners[*].hostname}' 2>/dev/null)
fs=$($K -n fares get secret fares-tls -o jsonpath='{.type}' 2>/dev/null)
fwant=$(fingerprint_file "$LAB/certs/fares.crt"); fgot=$(fingerprint_served $FH)
fc=$(curl -s --max-time 10 --resolve "$FH:$HTTPS_PORT:127.0.0.1" --cacert "$CA" -o "$TMP/body" -w '%{http_code}' "https://$FH:$HTTPS_PORT/t11-$RUN"); fa=$(field app)
if [ "$ls" -ge 1 ] && [[ " $gwl " != *" $FH "* ]] && [ "$fs" = kubernetes.io/tls ] && [ -n "$fgot" ] && [ "$fgot" = "$fwant" ] && [ "$fc $fa" = "200 fares" ]; then
    record 1 "$FH: a listener owned by namespace fares, serving lab/certs/fares.crt from Secret fares/fares-tls, reaching fares"
else
    record 0 "$FH should be served over HTTPS with lab/certs/fares.crt (Secret fares-tls in namespace fares), reaching fares; its listener, certificate and route all live in namespace fares, not in the edge Gateway" \
        "programmed listeners for $FH in namespace fares: $ls | Gateway's own listener hostnames: ${gwl:-none} | Secret fares/fares-tls: ${fs:-missing} | certificate served is fares.crt: $([ -n "$fgot" ] && [ "$fgot" = "$fwant" ] && echo yes || echo no) | GET: $fc $fa"
fi

# --- 12. Request body limits -------------------------------------------------------------------------------
head -c $((2 * 1024 * 1024)) /dev/zero > "$TMP/2m"; head -c $((6 * 1024 * 1024)) /dev/zero > "$TMP/6m"
b1=$(req /t12-$RUN -X POST --data-binary @"$TMP/2m")
b2=$(req /arrivals/t12-$RUN -X POST --data-binary @"$TMP/2m" -H 'X-Canary: no')
b3=$(req /fares/t12-$RUN -X POST --data-binary @"$TMP/2m")
b4=$(req /fares/t12-$RUN -X POST --data-binary @"$TMP/6m")
b5=$(req /t12-$RUN -X POST -d 'small=1')
if [ "$b1" = 413 ] && [ "$b2" = 413 ] && [ "$b3" = 200 ] && [ "$b4" = 413 ] && [ "$b5" = 200 ]; then
    record 1 "Request bodies: 2 MB to / and /arrivals → 413; /fares takes 2 MB (200), not 6 MB (413)"
else
    record 0 "Request bodies on $HOST may be at most 1 MB (413 beyond), except /fares, which accepts up to 5 MB" \
        "2 MB to /: $b1 | 2 MB to /arrivals: $b2 | 2 MB to /fares: $b3 | 6 MB to /fares: $b4 | small POST to /: $b5"
fi

echo
echo -e "${BOLD}Requirements: $PASSED / $TOTAL passed${NC}"
if [ "$PASSED" = "$TOTAL" ]; then
    echo -e "${GREEN}${BOLD}Sprint 9 complete: Copperline's edge runs on NGINX Gateway Fabric, three teams and all.${NC}"
elif [ "$PASSED" = 0 ]; then
    echo -e "${GREEN}${BOLD}Sprint 9 start is ready to go${NC}: the lab is up and every requirement is waiting for you."
fi
[ "$PASSED" = "$TOTAL" ]
