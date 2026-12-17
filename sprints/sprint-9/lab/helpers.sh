# Sprint 9 helpers. Load them in each new terminal:
#   cd /srv/nginx-journey/sprints/sprint-9/lab && source helpers.sh
# Every request helper runs on the HOST and says which controller and port it goes to. `s9help` lists them.
# Loading them also points kubectl at the lab's cluster (KUBECONFIG=lab/.kube/config).

S9_LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export KUBECONFIG="$S9_LAB/.kube/config"
S9_HOST=transit.copperline.test
S9_CA="$S9_LAB/certs/ca.crt"
S9_GRPCURL_IMAGE=fullstorydev/grpcurl:v1.9.3

# --- Gateway Fabric: the edge/copperline Gateway (host 8101 = listener 80, 8102 = listener 443) ---
# g PATH [curl options]: HTTPS to https://transit.copperline.test:8102, prints the body
g()   { local p=$1; shift; curl -s --resolve $S9_HOST:8102:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8102$p"; }
# gh PATH [curl options]: the same, status line and headers only
gh()  { local p=$1; shift; curl -s -o /dev/null -D - --resolve $S9_HOST:8102:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8102$p"; }
# gc PATH [curl options]: the same, status code only
gc()  { local p=$1; shift; curl -s -o /dev/null -w '%{http_code}\n' --resolve $S9_HOST:8102:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8102$p"; }
# ghttp HOST PATH [curl options]: plain HTTP to 127.0.0.1:8101 with any Host header (status, headers, body; CRs stripped so head -1 prints cleanly)
ghttp() { local h=$1 p=$2; shift 2; curl -s -i -H "Host: $h" "$@" "http://127.0.0.1:8101$p" | tr -d '\r'; echo; }
# gs HOST PATH [curl options]: HTTPS to any HOST on :8102 (SNI and Host = HOST), body
gs()  { local h=$1 p=$2; shift 2; curl -s --resolve "$h:8102:127.0.0.1" --cacert "$S9_CA" "$@" "https://$h:8102$p"; }

# --- NGINX Ingress Controller (host 8103 HTTP, 8104 HTTPS) ---
i()   { local p=$1; shift; curl -s --resolve $S9_HOST:8104:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8104$p"; }
ih()  { local p=$1; shift; curl -s -o /dev/null -D - --resolve $S9_HOST:8104:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8104$p"; }
ic()  { local p=$1; shift; curl -s -o /dev/null -w '%{http_code}\n' --resolve $S9_HOST:8104:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8104$p"; }
ihttp() { local h=$1 p=$2; shift 2; curl -s -i -H "Host: $h" "$@" "http://127.0.0.1:8103$p" | tr -d '\r'; echo; }

# _s9port gw|nic|gwplus|nicplus [http]: the host port for that controller (HTTPS unless "http")
_s9port() {
  case "$1:${2:-https}" in
    gw:http) echo 8101;; gw:https) echo 8102;; nic:http) echo 8103;; nic:https) echo 8104;;
    nicplus:http) echo 8105;; nicplus:https) echo 8106;; gwplus:http) echo 8107;; gwplus:https) echo 8108;;
    *) echo "use gw, nic, gwplus or nicplus" >&2; return 1;;
  esac
}
# who gw|nic|gwplus|nicplus N PATH [curl options]: N HTTPS requests through one controller; which app/version/pod answered
who() {
  local via=$1 n=$2 p=$3 port; shift 3; port=$(_s9port "$via") || return 1
  for _ in $(seq "$n"); do curl -s --resolve $S9_HOST:$port:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:$port$p" \
    | jq -r '"\(.app) \(.version) \(.pod)"' 2>/dev/null || echo "(not JSON)"; done | sort | uniq -c
}
# hwho gw|nic N HOST PATH [curl options]: the same over plain HTTP with any Host header
hwho() {
  local via=$1 n=$2 h=$3 p=$4 port; shift 4; port=$(_s9port "$via" http) || return 1
  for _ in $(seq "$n"); do curl -s -H "Host: $h" "$@" "http://127.0.0.1:$port$p" | jq -r '"\(.app) \(.version) \(.pod)"' 2>/dev/null || echo "(not JSON)"; done | sort | uniq -c
}
# load gw|nic SECONDS WORKERS PATH [curl options]: steady HTTPS requests from WORKERS loops; counts status codes
#   (curl-exit-N = no HTTP answer at all, e.g. 28 = timed out)
load() {
  local via=$1 dur=$2 w=$3 p=$4 port; shift 4; port=$(_s9port "$via") || return 1
  local end=$(( $(date +%s) + dur ))
  for _ in $(seq "$w"); do
    ( while [ "$(date +%s)" -lt $end ]; do
        c=$(curl -s -o /dev/null -m 10 -w '%{http_code}' --resolve $S9_HOST:$port:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:$port$p"); e=$?
        [ $e = 0 ] && echo "$c" || echo "$c curl-exit-$e"
      done ) &
  done | sort | uniq -c
}
# burst gw|nic N PATH: N requests at once; status counts
burst() {
  local via=$1 n=$2 p=$3 port; port=$(_s9port "$via") || return 1
  ( for _ in $(seq "$n"); do curl -s -o /dev/null -w '%{http_code}\n' --resolve $S9_HOST:$port:127.0.0.1 --cacert "$S9_CA" "https://$S9_HOST:$port$p" & done; wait ) | sort | uniq -c
}
# timed gw|nic PATH [curl options]: status code and total time of one HTTPS request
timed() {
  local via=$1 p=$2 port; shift 2; port=$(_s9port "$via") || return 1
  curl -s -o /dev/null -w '%{http_code} after %{time_total} s\n' --resolve $S9_HOST:$port:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:$port$p"
}

# --- gRPC: grpcurl in a container on the host network ---
# grpc gw|nic [grpcurl options] METHOD: call tracker.copperline.test over HTTPS (8102 Gateway Fabric / 8104 NIC),
#   e.g. grpc gw -d '{"vehicle":"bus-42"}' copperline.tracker.v1.Tracker/Locate ; grpc gw list
#   Uses server reflection unless you add -proto (helpers add -import-path for lab/tracker: grpcp).
grpc() {
  local via=$1 port; shift; port=$(_s9port "$via") || return 1
  local args=("$@") last=${args[-1]}; unset 'args[-1]'
  docker run --rm --network host -v "$S9_CA:/c/ca.crt:ro" -v "$S9_LAB/tracker:/p:ro" $S9_GRPCURL_IMAGE \
    -max-time 10 -cacert /c/ca.crt -authority tracker.copperline.test "${args[@]}" "127.0.0.1:$port" $last
}
# grpcp gw|nic [grpcurl options] METHOD: the same, from lab/tracker/tracker.proto instead of server reflection
grpcp() { local via=$1; shift; grpc "$via" -import-path /p -proto tracker.proto "$@"; }

# --- Inside the cluster ---
incluster() { kubectl -n transit exec client -- curl -s "$@"; }
_s9pod() { kubectl -n "${2:-transit}" get pod -l "app=$1${3:+,version=$3}" -o jsonpath='{.items[0].metadata.name}'; }
_s9ctl() { kubectl -n "$1" exec "$2" -- python3 -c "import urllib.request as u; print(u.urlopen(u.Request('http://127.0.0.1:8080$3', method='$4')).read().decode().replace(chr(10),''))"; }
# pod-fail APP on|off [VERSION]: one pod of APP (in transit) answers 500 to everything but /healthz
pod-fail()    { local p; p=$(_s9pod "$1" transit "${3:-}"); _s9ctl transit "$p" "/_ctl/fail?on=$([ "$2" = on ] && echo 1 || echo 0)" POST; }
# pod-unready APP on|off [VERSION]: one pod of APP answers 503 on /healthz
pod-unready() { local p; p=$(_s9pod "$1" transit "${3:-}"); _s9ctl transit "$p" "/_ctl/unready?on=$([ "$2" = on ] && echo 1 || echo 0)" POST; }
# pod-stats APP [VERSION]: requests served by that same pod, and its switches
pod-stats()   { local p; p=$(_s9pod "$1" transit "${2:-}"); _s9ctl transit "$p" "/_ctl/stats" GET; }

# --- Status, config, reloads, logs ---
# st KIND NAME [-n NS]: the status conditions of any Gateway API or NGF object, one line each
st() {
  kubectl get "$@" -o json | jq -r '
    def c: "\(.type)=\(.status) \(.reason): \(.message)";
    if .status.parents then .status.parents[] | "[parent \(.parentRef.kind // "Gateway") \(.parentRef.namespace // "")/\(.parentRef.name) \(.parentRef.sectionName // "")]", (.conditions[] | "  " + c)
    elif .status.ancestors then .status.ancestors[] | "[ancestor \(.ancestorRef.kind) \(.ancestorRef.namespace // "")/\(.ancestorRef.name)]", (.conditions[] | "  " + c)
    elif .status.listeners then (.status.conditions[] | c), (.status.listeners[] | "[listener \(.name)] attachedRoutes=\(.attachedRoutes // 0)", (.conditions[] | "  " + c))
    elif .status.controllers then .status.controllers[] | (.conditions[] | c)
    elif .status.conditions then .status.conditions[] | c
    elif .status.state then "\(.status.state) \(.status.reason // ""): \(.status.message // "")"
    else "(no status yet)" end'
}
nconf()   { "$S9_LAB/lab.sh" conf "$@"; }    # nconf: list files; nconf http.conf; nconf includes/X; nconf -T
iconf()   { "$S9_LAB/lab.sh" iconf "$@"; }   # NGINX Ingress Controller: iconf; iconf FILE; iconf -T
reloads() { "$S9_LAB/lab.sh" reloads; }
glogs()   { "$S9_LAB/lab.sh" logs gw "${1:-50}"; }    # Gateway Fabric data plane: NGINX + agent
ngflogs() { "$S9_LAB/lab.sh" logs ngf "${1:-50}"; }   # Gateway Fabric control plane
niclogs() { "$S9_LAB/lab.sh" logs nic "${1:-50}"; }   # NGINX Ingress Controller

# --- Side quest Part 1: the controllers with NGINX Plus (after ./lab.sh plus up) ---
# gp PATH / gpc PATH: HTTPS to Gateway Fabric with NGINX Plus (Gateway edge/copperline-plus), host 8108: body / status code
gp()  { local p=$1; shift; curl -s --resolve $S9_HOST:8108:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8108$p"; }
gpc() { local p=$1; shift; curl -s -o /dev/null -w '%{http_code}\n' --resolve $S9_HOST:8108:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8108$p"; }
# ip PATH / ipc PATH: HTTPS to NGINX Ingress Controller with NGINX Plus (IngressClass nginx-plus), host 8106
ip()  { local p=$1; shift; curl -s --resolve $S9_HOST:8106:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8106$p"; }
ipc() { local p=$1; shift; curl -s -o /dev/null -w '%{http_code}\n' --resolve $S9_HOST:8106:127.0.0.1 --cacert "$S9_CA" "$@" "https://$S9_HOST:8106$p"; }
# token SUB TIER [ROLES]: a lab JWT (HS256, lab/secrets/jwt.key, 1 h); decode TOKEN: its header and claims
token()  { python3 "$S9_LAB/tools.py" token "$@"; }
decode() { python3 "$S9_LAB/tools.py" decode "$1"; }
# papi gw|nic /PATH: the read-only Plus API (after ./lab.sh plus api), e.g. papi gw /http/upstreams
papi() { local port=8109; [ "$1" = nic ] && port=8085; curl -s "http://127.0.0.1:$port/api/9$2"; }
preloads() { "$S9_LAB/lab.sh" plus reloads; }

# --- Side quest Part 2: Ask Copperline (Inference Extension) on the edge Gateway's HTTP listener (8101) ---
# ask MODEL "PROMPT": a completion request to assist.copperline.test (or $ASK_HOST); prints the pod that answered and the text
ask() {
  local h b pod
  h=$(mktemp); b=$(curl -s -D "$h" -H "Host: ${ASK_HOST:-assist.copperline.test}" -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg m "$1" --arg p "$2" '{model:$m, prompt:$p, max_tokens:20}')" http://127.0.0.1:8101/v1/completions)
  pod=$(grep -i '^x-inference-pod' "$h" | awk '{print $2}' | tr -d '\r'); [ -n "$pod" ] || pod="(no X-Inference-Pod)"
  echo "$b" | jq -r --arg pod "$pod" '"\($pod)  [\(.model // "?")] \(.choices[0].text // .error.message // .)"' 2>/dev/null || { head -1 "$h"; echo "$b"; }
  rm -f "$h"
}

s9help() {
  cat <<'EOF'
Gateway Fabric, Gateway edge/copperline (host 8101 HTTP / 8102 HTTPS), host transit.copperline.test:
  g PATH [opts]  body          gh PATH  status + headers          gc PATH  status code
  ghttp HOST PATH  plain HTTP to :8101, any Host        gs HOST PATH  HTTPS to :8102 for any host name
NGINX Ingress Controller (host 8103 HTTP / 8104 HTTPS):
  i PATH  ih PATH  ic PATH  ihttp HOST PATH
Both (first argument gw or nic; gwplus or nicplus for side quest Part 1):
  who gw|nic N PATH      hwho gw|nic N HOST PATH      load gw|nic SECS WORKERS PATH      burst gw|nic N PATH
  timed gw|nic PATH      grpc gw|nic [opts] METHOD|list      grpcp gw|nic [opts] METHOD (uses tracker.proto)
Cluster:  incluster URL   pod-fail APP on|off   pod-unready APP on|off   pod-stats APP
Status and config:  st KIND NAME -n NS    nconf [FILE|-T]   iconf [FILE|-T]   reloads   glogs   ngflogs   niclogs
Side quest Part 1 (gwplus 8107/8108, nicplus 8105/8106 also work with who/load/burst/timed):
  gp PATH  gpc PATH  ip PATH  ipc PATH   token SUB TIER [ROLES]  decode TOKEN   papi gw|nic /PATH   preloads
Side quest Part 2:  ask MODEL "PROMPT"
EOF
}
echo "Sprint 9 helpers loaded (s9help lists them). KUBECONFIG=$KUBECONFIG, context: $(kubectl config current-context 2>/dev/null || echo none)"
