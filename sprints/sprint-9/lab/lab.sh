#!/usr/bin/env bash
# Sprint 9 lab: Copperline Transit on Kubernetes (kind) with NGINX Gateway Fabric AND F5 NGINX Ingress Controller,
# side by side. Run from anywhere; paths are relative to this script. ./lab.sh help for the commands.
set -uo pipefail
LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER=s9
CTX=kind-s9
# The lab's own kubeconfig, whatever the shell's HOME or KUBECONFIG says (helpers.sh exports the same path).
export KUBECONFIG="$LAB/.kube/config"
NODE_IMAGE="kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"
GWAPI_VERSION=v1.7.0
GWAPI_CRDS="https://github.com/kubernetes-sigs/gateway-api/releases/download/$GWAPI_VERSION/standard-install.yaml"
NGF_CHART=oci://ghcr.io/nginx/charts/nginx-gateway-fabric
NGF_VERSION=2.9.2
NIC_CHART=oci://ghcr.io/nginx/charts/nginx-ingress
NIC_CHART_VERSION=2.9.0
INF_CRDS="https://github.com/nginx/nginx-gateway-fabric/config/crd/inference-extension/?ref=v$NGF_VERSION"
ROUTER_CHART=oci://ghcr.io/llm-d/charts/llm-d-router-gateway
ROUTER_VERSION=v0.11.0
K="kubectl --context $CTX"
PLUS_LICENSE="${PLUS_LICENSE:-${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}/plus/license.jwt}"

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32mOK\033[0m   %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
die()  { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

need_tools() {
  local missing=""
  for t in kind kubectl helm docker openssl curl jq; do command -v $t >/dev/null || missing="$missing $t"; done
  [ -z "$missing" ] || die "Missing:$missing. kind, kubectl and helm come from the README's one-time setup (step 5)."
}
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; }
need_cluster() { cluster_exists || die "The cluster '$CLUSTER' isn't running. Start it with: ./lab.sh up"; }
ngf_ctl_pod() { $K -n nginx-gateway get pod -l app.kubernetes.io/name=nginx-gateway-fabric -o name 2>/dev/null | head -1; }
nic_pod() { $K -n nginx-ingress get pod -l app.kubernetes.io/name=nginx-ingress -o name 2>/dev/null | head -1; }
# The data plane pod of a Gateway (default: edge/copperline)
gw_pod() {
  local ns=${1:-edge} gw=${2:-copperline}
  $K -n "$ns" get pod -l "gateway.networking.k8s.io/gateway-name=$gw" \
     -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | head -1
}

# kind runs every node's kubelet in the host's kernel; two clusters (s8 and s9) need more inotify instances than
# Ubuntu's default 128, or the second cluster fails to start ("too many open files"). Raised until the next reboot.
inotify() {
  local inst watches
  inst=$(sysctl -n fs.inotify.max_user_instances 2>/dev/null || echo 0)
  watches=$(sysctl -n fs.inotify.max_user_watches 2>/dev/null || echo 0)
  if [ "$inst" -lt 512 ] || [ "$watches" -lt 524288 ]; then
    sysctl -qw fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288 \
      && ok "raised fs.inotify.max_user_instances to 512 and max_user_watches to 524288 (until reboot: to keep it, put both in /etc/sysctl.d/; kind's documented fix)" \
      || bad "couldn't raise the inotify limits (run as root); a second kind cluster may fail to start"
  fi
}

pki() {
  mkdir -p "$LAB/certs" && chmod 700 "$LAB/certs"
  cd "$LAB/certs" || exit 1
  if [ ! -s ca.key ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 365 \
      -subj "/O=Copperline Transit/CN=Copperline Lab CA" -keyout ca.key -out ca.crt 2>/dev/null
  fi
  # copperline: the security team's certificate for the shared edge; fares: the fares team's own
  for c in "copperline:transit.copperline.test:DNS:transit.copperline.test,DNS:*.copperline.test" \
           "fares:fares.copperline.test:DNS:fares.copperline.test"; do
    IFS=: read -r name cn san <<<"$c"
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/O=Copperline Transit/CN=$cn" \
      -keyout "$name.key" -out "$name.csr" 2>/dev/null
    openssl x509 -req -in "$name.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 90 -out "$name.crt" \
      -extfile <(printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\n' "$san") 2>/dev/null
    rm -f "$name.csr"
  done
  chmod 600 ./*.key
  ok "lab/certs: ca.crt (Copperline Lab CA), copperline.crt/.key (transit + *.copperline.test), fares.crt/.key (fares.copperline.test)"
  cd - >/dev/null
}

secrets() {
  mkdir -p "$LAB/secrets" && chmod 700 "$LAB/secrets"
  [ -s "$LAB/secrets/htpasswd" ] || printf 'dispatcher:%s\n' "$(openssl passwd -apr1 radio-check)" > "$LAB/secrets/htpasswd"
  [ -s "$LAB/secrets/jwt.key" ] || openssl rand -hex 32 > "$LAB/secrets/jwt.key"
  chmod 600 "$LAB/secrets/"*
}

apply_apps() {
  for ns in transit fares; do
    $K create namespace $ns --dry-run=client -o yaml | $K apply -f - >/dev/null
    $K -n $ns create configmap app-code --from-file=app.py="$LAB/app.py" --dry-run=client -o yaml | $K apply -f - >/dev/null
  done
  $K -n transit create configmap tracker-code --from-file="$LAB/tracker/tracker.py" --from-file="$LAB/tracker/tracker.proto" \
    --dry-run=client -o yaml | $K apply -f - >/dev/null
  $K apply -f "$LAB/k8s/transit.yaml" -f "$LAB/k8s/fares.yaml" -f "$LAB/k8s/tracker.yaml" >/dev/null || die "Applying the base manifests failed."
  # The security team's namespace and certificate for the shared edge (the sprint lab must use it from there)
  $K create namespace certs --dry-run=client -o yaml | $K apply -f - >/dev/null
  $K -n certs create secret tls copperline-tls --cert="$LAB/certs/copperline.crt" --key="$LAB/certs/copperline.key" \
    --dry-run=client -o yaml | $K apply -f - >/dev/null
  # The platform team's namespace, where the shared Gateway lives
  $K create namespace edge --dry-run=client -o yaml | $K apply -f - >/dev/null
}

wait_apps() {
  $K -n transit rollout status deploy --timeout=240s >/dev/null 2>&1
  $K -n fares rollout status deploy --timeout=180s >/dev/null 2>&1
  $K -n transit wait --for=condition=Ready pod/client --timeout=120s >/dev/null 2>&1
}

crds() {
  say "Gateway API $GWAPI_VERSION CRDs (standard channel)"
  $K apply --server-side -f "$GWAPI_CRDS" >/dev/null || die "Installing the Gateway API CRDs failed."
  ok "$($K get crd -o name | grep -c gateway.networking.k8s.io) Gateway API CRDs"
}

ngf_install() {
  $K get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1 || crds
  say "Installing NGINX Gateway Fabric $NGF_VERSION into namespace nginx-gateway"
  helm --kube-context $CTX upgrade --install ngf $NGF_CHART --version $NGF_VERSION \
    --namespace nginx-gateway --create-namespace -f "$LAB/ngf-values.yaml" "$@" --wait --timeout 5m >/dev/null \
    || die "helm install failed (see: helm --kube-context $CTX -n nginx-gateway status ngf)"
  ok "release ngf: $($K -n nginx-gateway get deploy -o jsonpath='{.items[0].spec.template.spec.containers[0].image}')"
}

nic_install() {
  say "Installing F5 NGINX Ingress Controller 5.8.0 (chart $NIC_CHART_VERSION) into namespace nginx-ingress"
  helm --kube-context $CTX upgrade --install nic $NIC_CHART --version $NIC_CHART_VERSION \
    --namespace nginx-ingress --create-namespace -f "$LAB/nic-values.yaml" --wait --timeout 5m >/dev/null \
    || die "helm install failed (see: helm --kube-context $CTX -n nginx-ingress status nic)"
  ok "release nic: $($K -n nginx-ingress get deploy -o jsonpath='{.items[0].spec.template.spec.containers[0].image}')"
}

up() {
  need_tools
  if cluster_exists; then
    say "Cluster '$CLUSTER' is already running"
  else
    say "Creating the kind cluster '$CLUSTER' (1 control plane + 2 workers, about a minute)"
    inotify
    mkdir -p "$LAB/.kube"
    kind create cluster --config "$LAB/kind.yaml" --image "$NODE_IMAGE" --wait 120s || die "kind create cluster failed."
  fi
  $K wait --for=condition=Ready node --all --timeout=180s >/dev/null 2>&1
  mkdir -p "$LAB/work"
  say "Lab PKI and secrets"
  [ -s "$LAB/certs/copperline.crt" ] && ok "lab/certs already present (./lab.sh pki makes new ones)" || pki
  secrets
  say "Copperline applications (namespaces transit, fares; certs and edge for the shared edge)"
  apply_apps
  wait_apps
  helm --kube-context $CTX -n nginx-ingress status nic >/dev/null 2>&1 && say "NGINX Ingress Controller is already installed" || nic_install
  if [ "${1:-}" = "--no-ngf" ]; then
    say "Skipping Gateway API and NGINX Gateway Fabric (--no-ngf): Day 1 installs them by hand"
  elif helm --kube-context $CTX -n nginx-gateway status ngf >/dev/null 2>&1; then
    say "NGINX Gateway Fabric is already installed"
  else
    ngf_install
  fi
  check
}

# Pods whose IP is outside their node's pod range (kindnet handed out another node's range): "ns name ip node".
stray_pods() {
  local cidrs; cidrs=$($K get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.spec.podCIDR}{"\n"}{end}')
  $K get pods -A -o jsonpath='{range .items[?(@.status.podIP)]}{.metadata.namespace} {.metadata.name} {.status.podIP} {.spec.nodeName} {.spec.hostNetwork}{"\n"}{end}' |
    awk -v cidrs="$cidrs" '
      function ip2n(ip,  a) { split(ip, a, "."); return ((a[1]*256 + a[2])*256 + a[3])*256 + a[4] }
      BEGIN { n = split(cidrs, l, "\n"); for (i = 1; i <= n; i++) { split(l[i], f, " "); split(f[2], c, "/"); net[f[1]] = ip2n(c[1]); size[f[1]] = 2^(32 - c[2]) } }
      $5 != "true" && ($4 in net) && $3 ~ /^[0-9.]+$/ { x = ip2n($3); if (x < net[$4] || x >= net[$4] + size[$4]) print $1, $2, $3, $4 }'
}

# kindnet pods (host network) whose IP isn't their node's current IP: "pod podIP node nodeIP".
stale_kindnet() {
  local nodeips; nodeips=$($K get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
  $K -n kube-system get pods -l app=kindnet -o jsonpath='{range .items[*]}{.metadata.name} {.status.podIP} {.spec.nodeName}{"\n"}{end}' |
    awk -v nodeips="$nodeips" 'BEGIN { n = split(nodeips, l, "\n"); for (i = 1; i <= n; i++) { split(l[i], f, " "); ip[f[1]] = f[2] } }
      ($3 in ip) && $2 != ip[$3] { print $1, $2, $3, ip[$3] }'
}

# Delete pods by label, wait until the old ones are gone, then until the new ones are Ready (so each step really follows the last).
restart_ready() {
  $K -n "$1" delete pod -l "$2" --timeout=90s >/dev/null 2>&1
  sleep 2
  $K -n "$1" wait --for=condition=Ready pod -l "$2" --timeout=120s >/dev/null 2>&1
}

# Recreate pods in namespace $1 (names follow). Pods a controller owns come back by themselves; a bare pod
# (like the lab's client) is saved first and created again, so heal never loses one.
recreate_pods() {
  local ns=$1; shift; [ $# -gt 0 ] || return 0
  local n bare=() saved; saved=$(mktemp -d)
  for n in "$@"; do
    if [ -z "$($K -n "$ns" get pod "$n" -o jsonpath='{.metadata.ownerReferences}' 2>/dev/null)" ]; then
      $K -n "$ns" get pod "$n" -o json | jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
        .metadata.managedFields, .metadata.generation, .status, .spec.nodeName)' > "$saved/$n.json" && bare+=("$n")
    fi
  done
  $K -n "$ns" delete pod "$@" --timeout=90s >/dev/null 2>&1
  for n in "${bare[@]}"; do $K -n "$ns" create -f "$saved/$n.json" >/dev/null && echo "       recreated bare pod $ns/$n"; done
  rm -rf "$saved"
}

# After a host or Docker restart: the node containers come back, but kind's networking can come back wrong.
heal() {
  need_cluster
  say "Healing the cluster after a restart (keeps everything you created)"
  inotify
  $K wait --for=condition=Ready nodes --all --timeout=120s >/dev/null 2>&1 && ok "nodes Ready" || bad "nodes not Ready after 120 s (is Docker running?)"
  local s; s=$(stale_kindnet)
  [ -n "$s" ] && echo "  --   kindnet with an old node IP (pod podIP node nodeIP): $s"
  echo "  --   restarting kindnet, kube-proxy and CoreDNS, in that order"
  restart_ready kube-system app=kindnet && ok "kindnet restarted (pod routes and each node's pod range)" || bad "kindnet not ready"
  restart_ready kube-system k8s-app=kube-proxy && ok "kube-proxy restarted (Service addresses)" || bad "kube-proxy not ready"
  restart_ready kube-system k8s-app=kube-dns && ok "CoreDNS restarted (cluster DNS)" || bad "CoreDNS not ready"
  local strays; strays=$(stray_pods)
  if [ -n "$strays" ]; then
    echo "  --   pods with an address from another node's range, recreating:"
    echo "$strays" | while read -r ns name ip node; do echo "       $ns/$name $ip on $node"; done
    for ns in $(echo "$strays" | awk '{print $1}' | sort -u); do
      recreate_pods "$ns" $(echo "$strays" | awk -v ns="$ns" '$1 == ns {print $2}')
    done
  fi
  # Then anything not Ready, control planes before what depends on them.
  local ns notready
  for ns in nginx-gateway nginx-ingress nginx-plus transit fares assist $($K get pods -A -l gateway.networking.k8s.io/gateway-name -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' | sort -u); do
    $K get ns "$ns" >/dev/null 2>&1 || continue
    notready=$($K -n "$ns" get pods -o jsonpath='{range .items[*]}{.metadata.name} {.status.conditions[?(@.type=="Ready")].status} {.status.phase}{"\n"}{end}' | awk '$2 != "True" && $3 != "Succeeded" {print $1}')
    [ -z "$notready" ] && continue
    echo "  --   $ns: recreating pods that aren't Ready: $(echo $notready)"
    recreate_pods "$ns" $notready
    [ "$ns" = nginx-gateway ] && $K -n nginx-gateway wait --for=condition=Available deploy --all --timeout=120s >/dev/null 2>&1
  done
  echo "  --   waiting for deployments"
  for ns in nginx-gateway nginx-ingress transit fares $($K get deploy -A -l gateway.networking.k8s.io/gateway-name -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' | sort -u); do
    $K get ns "$ns" >/dev/null 2>&1 && $K -n "$ns" wait --for=condition=Available deploy --all --timeout=240s >/dev/null 2>&1
  done
  check
}

check() {
  need_cluster
  local fails=0
  say "Checking the lab"
  local nr; nr=$($K get nodes --no-headers 2>/dev/null | grep -c ' Ready')
  [ "$nr" = 3 ] && ok "3 nodes Ready" || { bad "nodes Ready: $nr of 3"; fails=1; }
  for d in transit/web-v1 transit/arrivals-v1 transit/arrivals-v2 transit/dispatch-v1 transit/tracker-v1 transit/tracker-v2 fares/fares-v1; do
    local r; r=$($K -n ${d%/*} get deploy ${d#*/} -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)
    [ -n "$r" ] && [ "${r%/*}" = "${r#*/}" ] && ok "deployment $d $r ready" || { bad "deployment $d: ${r:-missing} ready"; fails=1; }
  done
  local sk; sk=$(stale_kindnet)
  [ -z "$sk" ] && ok "kindnet on every node uses the node's current IP" || { bad "kindnet with an old node IP ($sk): new pods on that node get no network (./lab.sh heal)"; fails=1; }
  local ips unreach
  local live='{{range .items}}{{if not .metadata.deletionTimestamp}}{{.status.podIP}} {{end}}{{end}}'
  ips=$($K get pods -n transit -l 'app in (web,arrivals,dispatch)' -o go-template="$live" 2>/dev/null)
  ips="$ips $($K get pods -n fares -l app=fares -o go-template="$live" 2>/dev/null)"
  unreach=$($K -n transit exec client -- sh -c "for ip in $ips; do curl -s -m 2 -o /dev/null http://\$ip:8080/healthz || echo \$ip; done" 2>/dev/null | tr '\n' ' ')
  if [ -z "${ips// /}" ]; then bad "no app pods found to probe"; fails=1
  elif [ -z "$unreach" ]; then ok "every app pod answers from the client pod (pod network across nodes)"
  else bad "pods unreachable from the client pod: $unreach(after a host or Docker restart: ./lab.sh heal)"; fails=1; fi
  $K -n certs get secret copperline-tls >/dev/null 2>&1 && ok "Secret certs/copperline-tls (the security team's certificate)" || { bad "Secret certs/copperline-tls missing"; fails=1; }
  if [ -n "$(nic_pod)" ]; then
    local c; c=$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8103/)
    [ "$c" = 404 ] && ok "NGINX Ingress Controller: http://127.0.0.1:8103/ answers 404 (its default server)" || { bad "http://127.0.0.1:8103/ answered '$c', expected 404"; fails=1; }
  else
    bad "NGINX Ingress Controller not installed (./lab.sh nic)"; fails=1
  fi
  if [ -n "$(ngf_ctl_pod)" ]; then
    $K -n nginx-gateway wait --for=condition=Ready "$(ngf_ctl_pod)" --timeout=60s >/dev/null 2>&1 \
      && ok "NGINX Gateway Fabric control plane Ready; GatewayClass nginx Accepted=$($K get gatewayclass nginx -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null)" \
      || { bad "NGINX Gateway Fabric control plane not Ready"; fails=1; }
    local gws; gws=$($K get gateway -A --no-headers 2>/dev/null | awk '{print $1"/"$2}' | tr '\n' ' ')
    [ -n "$gws" ] && echo "  --   Gateways: $gws" || echo "  --   No Gateways yet"
  else
    echo "  --   NGINX Gateway Fabric not installed (Day 1 installs it; or ./lab.sh ngf)"
  fi
  [ $fails = 0 ] && say "Lab ready" || { say "Lab NOT ready"; return 1; }
}

reset() {
  need_cluster
  say "Removing your Gateways, routes, ListenerSets, ReferenceGrants and NGINX Gateway Fabric policies/filters"
  local gwkinds="httproute,grpcroute,tlsroute,tcproute,udproute,listenerset,referencegrant"
  local ngfkinds="clientsettingspolicy,proxysettingspolicy,upstreamsettingspolicy,ratelimitpolicy,accesspolicy,authenticationfilter,snippetsfilter,snippetspolicy,observabilitypolicy"
  $K get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1 && {
    $K delete $gwkinds --all -A --wait=false >/dev/null 2>&1
    $K delete gateway --all -A --wait=true >/dev/null 2>&1
  }
  $K get crd ratelimitpolicies.gateway.nginx.org >/dev/null 2>&1 && $K delete $ngfkinds --all -A --wait=false >/dev/null 2>&1
  say "Removing your Ingresses, VirtualServers, VirtualServerRoutes and Policies (NGINX Ingress Controller)"
  for ns in transit fares edge assist; do
    $K -n $ns delete ingress,virtualserver,virtualserverroute,policy --all --wait=false >/dev/null 2>&1
  done
  say "Removing Secrets in transit and fares, and namespaces the labs create"
  for ns in transit fares; do $K -n $ns delete secret --all >/dev/null 2>&1; done
  $K delete namespace intruder --wait=false >/dev/null 2>&1
  for ns in transit fares assist; do $K label namespace $ns copperline.test/edge- copperline.test/listeners- >/dev/null 2>&1; done
  say "Restoring the applications to lab/k8s (deployments recreated)"
  $K -n transit delete deploy --all --wait=true >/dev/null 2>&1
  $K -n fares delete deploy --all --wait=true >/dev/null 2>&1
  apply_apps
  wait_apps
  helm --kube-context $CTX -n nginx-ingress status nic >/dev/null 2>&1 && {
    say "Restoring NGINX Ingress Controller's settings to lab/nic-values.yaml"
    helm --kube-context $CTX upgrade nic $NIC_CHART --version $NIC_CHART_VERSION -n nginx-ingress -f "$LAB/nic-values.yaml" --wait >/dev/null \
      && ok "release nic reset" || bad "helm upgrade nic failed"
  }
  helm --kube-context $CTX -n nginx-gateway status ngf >/dev/null 2>&1 && {
    say "Restoring NGINX Gateway Fabric's settings to lab/ngf-values.yaml"
    helm --kube-context $CTX upgrade ngf $NGF_CHART --version $NGF_VERSION -n nginx-gateway -f "$LAB/ngf-values.yaml" --wait >/dev/null \
      && ok "release ngf reset (snippets off, Inference Extension off)" || bad "helm upgrade ngf failed"
  }
  check
}

# conf [FILE|-T] [NS/GATEWAY]: the data plane's generated config for a Gateway (default edge/copperline)
conf() {
  need_cluster
  local what=${1:-} gw=${2:-edge/copperline} p
  p=$(gw_pod "${gw%/*}" "${gw#*/}"); [ -n "$p" ] || die "No running NGINX pod for Gateway $gw."
  case "$what" in
    "")  $K -n "${gw%/*}" exec "$p" -c nginx -- sh -c 'cd /etc/nginx && ls conf.d includes stream-conf.d secrets' ;;
    -T)  $K -n "${gw%/*}" exec "$p" -c nginx -- nginx -T 2>/dev/null ;;
    */*) $K -n "${gw%/*}" exec "$p" -c nginx -- cat "/etc/nginx/$what" ;;
    *)   $K -n "${gw%/*}" exec "$p" -c nginx -- cat "/etc/nginx/conf.d/$what" ;;
  esac
}

# iconf [FILE|-T]: NGINX Ingress Controller's generated config
iconf() {
  need_cluster
  local p; p=$(nic_pod); [ -n "$p" ] || die "NGINX Ingress Controller isn't installed."
  case "${1:-}" in
    "") $K -n nginx-ingress exec $p -- ls /etc/nginx/conf.d ;;
    -T) $K -n nginx-ingress exec $p -- nginx -T 2>/dev/null ;;
    *)  $K -n nginx-ingress exec $p -- cat "/etc/nginx/conf.d/$1" ;;
  esac
}

# reloads: configuration applies on both controllers. NGF has no reload counter: count the agent's
# "Config apply successful" lines in the current data plane pod's log (each one is a reload).
reloads() {
  need_cluster
  local p n
  p=$(gw_pod edge copperline)
  if [ -n "$p" ]; then
    n=$($K -n edge logs "$p" -c nginx 2>/dev/null | grep -c 'Config apply successful')
    echo "NGINX Gateway Fabric (edge/copperline, pod $p): $n config applies (reloads) since the pod started"
  else
    echo "NGINX Gateway Fabric: no running data plane pod for edge/copperline"
  fi
  p=$(nic_pod)
  [ -n "$p" ] && $K get --raw "/api/v1/namespaces/nginx-ingress/pods/${p#pod/}:9113/proxy/metrics" 2>/dev/null \
    | grep -E '^nginx_ingress_controller_nginx_reloads_total' | sed -E 's/\{class="[^"]*",?/{/; s/^nginx_ingress_controller_nginx_reloads_total/NGINX Ingress Controller: reloads_total/'
}

logs() {
  need_cluster
  case "${1:-gw}" in
    gw|dp) local p; p=$(gw_pod "${3:-edge}" "${4:-copperline}"); $K -n "${3:-edge}" logs "$p" -c nginx --tail="${2:-50}" ;;
    ngf|cp) $K -n nginx-gateway logs "$(ngf_ctl_pod)" --tail="${2:-50}" ;;
    nic) $K -n nginx-ingress logs "$(nic_pod)" --tail="${2:-50}" ;;
    *) die "usage: ./lab.sh logs gw|ngf|nic [N]" ;;
  esac
}

# Side quest, Part 2: the Gateway API Inference Extension ("Ask Copperline")
assist() {
  need_cluster
  case "${1:-}" in
    up)
      say "Inference Extension CRDs (InferencePool), from NGINX Gateway Fabric v$NGF_VERSION"
      $K kustomize "$INF_CRDS" | $K apply --server-side -f - >/dev/null || die "Installing the Inference Extension CRDs failed."
      ok "$($K get crd -o name | grep -c inference.networking) Inference Extension CRDs"
      say "Turning on Gateway Fabric's Inference Extension support (helm upgrade, keeps your other settings)"
      helm --kube-context $CTX upgrade ngf $NGF_CHART --version $NGF_VERSION -n nginx-gateway --reuse-values \
        --set nginxGateway.gwAPIInferenceExtension.enable=true --wait >/dev/null || die "helm upgrade ngf failed."
      ok "nginxGateway.gwAPIInferenceExtension.enable=true"
      say "Model servers (vLLM simulator, no GPU) in namespace assist"
      $K apply -f "$LAB/assist/model-servers.yaml" >/dev/null || die "Applying lab/assist/model-servers.yaml failed."
      $K -n assist rollout status deploy assist-sim --timeout=180s >/dev/null 2>&1 && ok "3 model server pods ready" || bad "model servers not ready"
      ;;
    down)
      helm --kube-context $CTX -n assist uninstall assist >/dev/null 2>&1
      $K delete namespace assist --wait=false >/dev/null 2>&1
      helm --kube-context $CTX upgrade ngf $NGF_CHART --version $NGF_VERSION -n nginx-gateway --reuse-values \
        --set nginxGateway.gwAPIInferenceExtension.enable=false --wait >/dev/null
      ok "namespace assist removed; Inference Extension support off (the CRDs stay)"
      ;;
    *) die "usage: ./lab.sh assist up|down" ;;
  esac
}

# --- Side quest Part 1: both controllers with NGINX Plus, next to the open source ones -------------------------
nicplus_pod() { $K -n nginx-plus get pod -l app.kubernetes.io/name=nginx-ingress -o name 2>/dev/null | head -1; }
plus_secrets() {   # the license (for NGINX Plus) and a registry pull Secret (the license JWT is the username) in namespace $1
  $K create namespace "$1" --dry-run=client -o yaml | $K apply -f - >/dev/null
  $K -n "$1" create secret generic nplus-license --from-file=license.jwt="$PLUS_LICENSE" --dry-run=client -o yaml | $K apply -f - >/dev/null
  $K -n "$1" create secret docker-registry regcred --docker-server=private-registry.nginx.com \
    --docker-username="$(cat "$PLUS_LICENSE")" --docker-password=none --dry-run=client -o yaml | $K apply -f - >/dev/null
}
plus() {
  need_cluster
  case "${1:-}" in
    up)
      [ -s "$PLUS_LICENSE" ] || die "No NGINX Plus license at $PLUS_LICENSE (see docs/nginx-plus-lab.md)."
      say "NGINX Ingress Controller 5.8.0 with NGINX Plus: namespace nginx-plus, IngressClass nginx-plus, host 8105/8106"
      plus_secrets nginx-plus
      helm --kube-context $CTX upgrade --install nicplus $NIC_CHART --version $NIC_CHART_VERSION -n nginx-plus \
        -f "$LAB/plus/nic-plus-values.yaml" --wait --timeout 5m >/dev/null || die "helm install nicplus failed."
      local c i; for i in $(seq 15); do c=$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1:8105/); [ "$c" = 404 ] && break; sleep 2; done
      [ "$c" = 404 ] && ok "http://127.0.0.1:8105/ answers 404 (its default server)" || bad "http://127.0.0.1:8105/ answered '$c'"
      say "NGINX Gateway Fabric $NGF_VERSION with NGINX Plus: namespace nginx-gateway-plus, GatewayClass nginx-plus, host 8107/8108"
      plus_secrets nginx-gateway-plus
      helm --kube-context $CTX upgrade --install ngfplus $NGF_CHART --version $NGF_VERSION -n nginx-gateway-plus --skip-crds \
        -f "$LAB/plus/ngf-plus-values.yaml" --wait --timeout 5m >/dev/null || die "helm install ngfplus failed."
      $K wait --for=condition=Accepted gatewayclass/nginx-plus --timeout=60s >/dev/null 2>&1 \
        && ok "GatewayClass nginx-plus Accepted (controller gateway.nginx.org/nginx-plus-gateway-controller)" || bad "GatewayClass nginx-plus not Accepted"
      ;;
    down)
      plus api-stop
      for g in $($K get gateway -A -o jsonpath='{range .items[?(@.spec.gatewayClassName=="nginx-plus")]}{.metadata.namespace}/{.metadata.name} {end}' 2>/dev/null); do
        $K -n "${g%/*}" delete gateway "${g#*/}" >/dev/null 2>&1; done
      helm --kube-context $CTX -n nginx-plus uninstall nicplus >/dev/null 2>&1
      helm --kube-context $CTX -n nginx-gateway-plus uninstall ngfplus >/dev/null 2>&1
      $K delete namespace nginx-plus nginx-gateway-plus --wait=false >/dev/null 2>&1
      ok "Plus controllers, their Gateways and namespaces removed (the open source lab keeps running)"
      ;;
    api)   # read-only Plus APIs and dashboards on the host: NIC Plus on 127.0.0.1:8085, NGF Plus (edge/copperline-plus) on 127.0.0.1:8109
      plus api-stop; mkdir -p "$LAB/run"
      local p g; p=$(nicplus_pod); g=$(gw_pod edge copperline-plus)
      [ -n "$p" ] && { nohup $K -n nginx-plus port-forward --address 127.0.0.1 "$p" 8085:8080 >"$LAB/run/plus-api-nic.log" 2>&1 & echo $! >> "$LAB/run/plus-api.pid"; }
      [ -n "$g" ] && { nohup $K -n edge port-forward --address 127.0.0.1 "pod/$g" 8109:8765 >"$LAB/run/plus-api-gw.log" 2>&1 & echo $! >> "$LAB/run/plus-api.pid"; }
      sleep 3
      curl -s -m 3 http://127.0.0.1:8085/api/ >/dev/null && ok "NIC Plus:  http://127.0.0.1:8085/dashboard.html  API http://127.0.0.1:8085/api/9/" || bad "NIC Plus API not reachable (is ./lab.sh plus up done?)"
      curl -s -m 3 http://127.0.0.1:8109/api/ >/dev/null && ok "NGF Plus:  http://127.0.0.1:8109/dashboard.html  API http://127.0.0.1:8109/api/9/ (Gateway edge/copperline-plus)" || bad "NGF Plus API not reachable (does Gateway edge/copperline-plus exist and run?)"
      ;;
    api-stop)
      [ -s "$LAB/run/plus-api.pid" ] && kill $(cat "$LAB/run/plus-api.pid") 2>/dev/null; rm -f "$LAB/run/plus-api.pid"
      ;;
    reloads)
      local p g; g=$(gw_pod edge copperline-plus); p=$(nicplus_pod)
      if [ -n "$g" ]; then
        local l; l=$($K -n edge logs "$g" -c nginx 2>/dev/null)
        echo "NGF Plus (edge/copperline-plus, pod $g): $(grep -c 'Config apply successful' <<<"$l") config applies (reloads), $(grep -c 'Successfully updated HTTP Upstreams' <<<"$l") upstream updates through the Plus API"
      else echo "NGF Plus: no data plane pod for edge/copperline-plus"; fi
      [ -n "$p" ] && $K get --raw "/api/v1/namespaces/nginx-plus/pods/${p#pod/}:9113/proxy/metrics" 2>/dev/null \
        | grep -E '^nginx_ingress_controller_nginx_reloads_total' | sed -E 's/\{class="[^"]*",?/{/; s/^nginx_ingress_controller_nginx_reloads_total/NIC Plus: reloads_total/'
      ;;
    conf)
      case "${2:-}" in
        nic) local p; p=$(nicplus_pod); [ -n "$p" ] || die "NIC Plus isn't installed."
             if [ -z "${3:-}" ]; then $K -n nginx-plus exec $p -- ls /etc/nginx/conf.d; else $K -n nginx-plus exec $p -- cat "/etc/nginx/conf.d/$3"; fi ;;
        gw)  shift 2; conf "${1:-}" edge/copperline-plus ;;
        *)   die "usage: ./lab.sh plus conf nic [FILE] | gw [FILE|DIR/FILE|-T]" ;;
      esac
      ;;
    logs)
      case "${2:-}" in
        nic) $K -n nginx-plus logs "$(nicplus_pod)" --tail="${3:-50}" ;;
        gw)  $K -n edge logs "pod/$(gw_pod edge copperline-plus)" -c nginx --tail="${3:-50}" | grep -v 'closed keepalive\|waiting for request' ;;
        ngf) $K -n nginx-gateway-plus logs deploy/ngfplus-nginx-gateway-fabric --tail="${3:-50}" ;;
        *)   die "usage: ./lab.sh plus logs nic|gw|ngf [N]" ;;
      esac
      ;;
    *) die "usage: ./lab.sh plus up|down|api|api-stop|reloads|conf nic|gw [FILE]|logs nic|gw|ngf [N]" ;;
  esac
}

case "${1:-help}" in
  up)      shift; up "$@" ;;
  check)   check ;;
  heal)    heal ;;
  crds)    need_cluster; crds ;;
  ngf)     need_cluster; shift; ngf_install "$@" ;;
  nic)     need_cluster; nic_install ;;
  reset)   reset ;;
  conf)    shift; conf "$@" ;;
  iconf)   shift; iconf "$@" ;;
  reloads) reloads ;;
  logs)    shift; logs "$@" ;;
  pki)     pki ;;
  assist)  shift; assist "$@" ;;
  plus)    shift; plus "$@" ;;
  kubeconfig) echo "$KUBECONFIG" ;;
  down)    plus api-stop 2>/dev/null; kind delete cluster --name $CLUSTER ;;
  help|*)
    cat <<'EOF'
./lab.sh up [--no-ngf]   create the cluster (if needed), lab certs, the apps, NGINX Ingress Controller and
                         NGINX Gateway Fabric (Day 1: --no-ngf, you install Gateway Fabric by hand)
./lab.sh check           is everything ready?
./lab.sh heal            after a host or Docker restart: fix kind's networking and restart broken pods (keeps your work)
./lab.sh crds | ngf | nic   install the Gateway API CRDs / Gateway Fabric / NGINX Ingress Controller (or re-apply its values)
./lab.sh reset           remove your Gateways, routes, policies, Ingresses, VirtualServers and secrets; restore apps and both controllers
./lab.sh conf [FILE|DIR/FILE|-T] [NS/GATEWAY]   Gateway Fabric's NGINX config for a Gateway (default edge/copperline)
./lab.sh iconf [FILE|-T] NGINX Ingress Controller's generated config
./lab.sh reloads         config applies (reloads) on both controllers
./lab.sh logs gw|ngf|nic [N]   data plane (NGINX + agent), Gateway Fabric control plane, or NGINX Ingress Controller
./lab.sh pki             new lab certificates (same CA)
./lab.sh plus up|down|api|api-stop|reloads|conf nic|gw [FILE]|logs nic|gw|ngf [N]
                         side quest Part 1: both controllers with NGINX Plus (host 8105/8106 NIC Plus, 8107/8108 NGF Plus)
./lab.sh assist up|down  side quest Part 2: Inference Extension CRDs, Gateway Fabric support, model servers
./lab.sh kubeconfig      print the lab's kubeconfig path
./lab.sh down            delete the cluster (everything in it)
EOF
    ;;
esac
