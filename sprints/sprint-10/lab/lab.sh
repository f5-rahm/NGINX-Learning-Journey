#!/usr/bin/env bash
# Sprint 10 lab: Kestrel Outfitters' edge, one day at a time. Each day stands alone: `up` for a day
# removes whatever another day left running, then starts this day's containers.
#
#   ./lab.sh up d1|d2|d3      # start a day (its working files in work/dN/ are created on the first up)
#   ./lab.sh check            # ready check for the day that's up
#   ./lab.sh reload           # nginx -t, then reload, on the day's edge (Day 2: both nodes)
#   ./lab.sh t | T            # nginx -t / nginx -T on the day's edge (Day 2: lb1)
#   ./lab.sh fresh d1|d2|d3   # put the day's starting files back in work/dN/ (your edits are lost)
#   ./lab.sh logs NAME        # follow a container's output: edge, apps, jaeger, prom, grafana, lb1, lb2, waf, plus, ...
#   ./lab.sh down             # remove every Sprint 10 container and the network
#
# Day 1:  ./lab.sh vts             build the VTS module into modules/ (against the edge's nginx version)
#         ./lab.sh edge            recreate the edge (and node_exporter, which lives in the edge's network namespace)
# Day 2:  ./lab.sh ka-reload       reload keepalived on both nodes (SIGHUP)
#         ./lab.sh vip             which node holds the virtual IP 10.60.0.100
# Day 3:  (reload takes ~8 s: ModSecurity compiles the whole Core Rule Set again)
#
# NGINX Plus extensions (~/plus/license.jwt, docs/nginx-plus-lab.md):
#   ./lab.sh plus up          # the Plus extension for the day that's up (d1: Plus edge + exporter; d2: Plus
#                             # HA nodes in place of the open source ones; d3: F5 WAF for NGINX)
#   ./lab.sh plus reload|t    # nginx -t + reload / nginx -t on the Plus edge(s)
#   ./lab.sh plus one         # d1: a Plus instance with NGINX Agent, connected to NGINX One Console
#                             # (reads the data plane key from ~/plus/dataplane.key)
#   ./lab.sh plus compile     # d3: compile work/plus/waf/policy.json and log.json into bundles
#   ./lab.sh plus down        # remove the Plus containers
#
# The network (s10-net, 10.60.0.0/16) and published ports:
#   10.60.0.10  s10-edge    Day 1 edge    :8110 (host 8110); internal status port :8080
#   10.60.0.11  s10-lb1     Day 2 node 1  :80   10.60.0.12  s10-lb2  Day 2 node 2  :80
#   10.60.0.100             Day 2 virtual IP (reach it from the host: curl http://10.60.0.100/)
#   10.60.0.15  s10-waf     Day 3 edge    :8110 (host 8110)
#   10.60.0.20  s10-apps    shop-1 :9001, shop-2 :9002, shop-3 :9003; control :8017 (host 127.0.0.1:8119)
#   10.60.0.30  s10-jaeger  OTLP gRPC :4317, UI (host 127.0.0.1:8112)
#   10.60.0.31  s10-prom    Prometheus (host 127.0.0.1:8113)
#   10.60.0.32  s10-grafana Grafana (host 127.0.0.1:8111)
#   10.60.0.33  s10-exporter nginx-prometheus-exporter :9113
#   10.60.0.60  s10-plus    Plus edge :8115 (host 8115), API :8085 (host 127.0.0.1:8085)
set -u

LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOME="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"
NET=s10-net
SUBNET=10.60.0.0/16
DAYFILE="$LAB/temp/day"

NGINX_VERSION=1.31.11
OTEL_IMAGE="nginx:${NGINX_VERSION}-otel"
PY_IMAGE="${PY_IMAGE:-python:3.12-alpine}"
JAEGER_IMAGE=jaegertracing/jaeger:2.23.0
PROM_IMAGE=prom/prometheus:v3.17.0
GRAFANA_IMAGE=grafana/grafana:13.3.3-slim
EXPORTER_IMAGE=nginx/nginx-prometheus-exporter:1.5.5
NODE_IMAGE=prom/node-exporter:v1.13.1
HA_IMAGE=s10-ha:local
CRS_IMAGE=owasp/modsecurity-crs:4.31.0-nginx-202612200312
OHA_IMAGE=ghcr.io/hatoo/oha:1.14.0
CURL_IMAGE=curlimages/curl:8.16.0

# Plus (docs/nginx-plus-lab.md): PLUS_IMAGE comes from ~/plus/plus.env
[ -f "$HOME/plus/plus.env" ] && . "$HOME/plus/plus.env"
PLUS_IMAGE="${PLUS_IMAGE:-private-registry.nginx.com/nginx-plus/base:nginx-plus-r37.3-debian}"
PLUS_HA_IMAGE=s10-ha-plus:local
AGENT_IMAGE=private-registry.nginx.com/nginx-plus/agentv3:nginx-plus-r37.3-debian
WAF_VERSION=5.16.4
WAF_NGINX_IMAGE=private-registry.nginx.com/nginx-ic-nap-v5/nginx-plus-ingress:5.8.2
WAF_ENFORCER_IMAGE=private-registry.nginx.com/nap/waf-enforcer:$WAF_VERSION
WAF_CFGMGR_IMAGE=private-registry.nginx.com/nap/waf-config-mgr:$WAF_VERSION
WAF_COMPILER_IMAGE=private-registry.nginx.com/nap/waf-compiler:$WAF_VERSION
LICENSE="$HOME/plus/license.jwt"

GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[0;33m'; NC='\033[0m'
ok()   { echo -e "  ${GREEN}[ok]${NC} $*"; }
bad()  { echo -e "  ${RED}[!!]${NC} $*"; FAILED=1; }
note() { echo -e "  ${YELLOW}[..]${NC} $*"; }
FAILED=0

running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
day() { cat "$DAYFILE" 2>/dev/null; }
ALL=(s10-edge s10-node s10-exporter s10-prom s10-grafana s10-jaeger s10-lb1 s10-lb2 s10-waf s10-apps
     s10-plus s10-plus-exporter s10-one s10-plb1 s10-plb2 s10-pwaf s10-waf-enforcer s10-waf-cfgmgr)

net_up() {
    docker network inspect "$NET" >/dev/null 2>&1 || docker network create --subnet "$SUBNET" "$NET" >/dev/null
}

dirs_up() {
    mkdir -p "$LAB/logs" "$LAB/temp" "$LAB/work" "$LAB/modules"
    chmod 777 "$LAB/logs"   # Day 3's workers (user nginx) write the audit log here
}

# Copy a day's starting files into work/ (only missing ones, unless "force")
work_up() {
    local d="$1" force="${2:-}"
    mkdir -p "$LAB/work"
    if [ "$force" = force ] || [ ! -d "$LAB/work/$d" ]; then
        rm -rf "$LAB/work/$d"
        mkdir -p "$LAB/work/$d"
        case "$d" in
            d1) cp "$LAB/d1/nginx.conf" "$LAB/work/d1/" ;;
            d2) cp "$LAB/d2/nginx.conf" "$LAB/d2/keepalived-lb1.conf" "$LAB/d2/keepalived-lb2.conf" "$LAB/work/d2/" ;;
            d3) cp "$LAB/d3/nginx.conf" "$LAB/work/d3/"; cp -r "$LAB/d3/modsec" "$LAB/work/d3/" ;;
        esac
        echo "  working files: work/$d/ (from $d/)"
    fi
}

stop_all() {
    docker rm -f "${ALL[@]}" >/dev/null 2>&1
}

apps_up() {
    running s10-apps && return 0
    docker rm -f s10-apps >/dev/null 2>&1
    docker run -d --name s10-apps --network "$NET" --ip 10.60.0.20 -p 127.0.0.1:8119:8017 \
        -v "$LAB/app.py:/app.py:ro" "$PY_IMAGE" python3 -u /app.py >/dev/null
}

# ---------- Day 1 ----------
D1_NGX=(nginx -p /lab/ -c work/d1/nginx.conf -e logs/d1-error.log)

edge_up() {
    docker rm -f s10-node s10-edge >/dev/null 2>&1
    docker run -d --name s10-edge --hostname edge --network "$NET" --ip 10.60.0.10 -p 8110:8110 \
        -v "$LAB:/lab" "$OTEL_IMAGE" "${D1_NGX[@]}" -g 'daemon off;' >/dev/null
    sleep 0.5
    running s10-edge || { bad "the edge exited at start:"; docker logs s10-edge 2>&1 | grep -v entrypoint | tail -5; return 1; }
    # node_exporter shares the edge's network namespace, so its network counters (listen queue
    # overflows, TIME_WAIT, sockets) are the edge's; CPU, memory and file descriptors are the host's
    docker run -d --name s10-node --network container:s10-edge --pid host \
        -v /proc:/host/proc:ro -v /sys:/host/sys:ro "$NODE_IMAGE" \
        --path.procfs=/host/proc --path.sysfs=/host/sys --web.listen-address=:9100 >/dev/null
}

dashboards_up() {
    local dir="$LAB/temp/dashboards"
    mkdir -p "$dir"
    # Two dashboards provisioned for you; the VTS one you import yourself (Activity 3.7)
    if [ ! -s "$dir/nginx-exporter.json" ]; then
        curl -fsSL https://raw.githubusercontent.com/nginx/nginx-prometheus-exporter/v1.5.5/grafana/dashboard.json \
            | sed 's/\${DS_PROMETHEUS}/prometheus/g' > "$dir/nginx-exporter.json" \
            || note "couldn't download the NGINX exporter dashboard (Grafana works without it)"
    fi
    if [ ! -s "$dir/node-exporter-full.json" ]; then
        curl -fsSL https://grafana.com/api/dashboards/1860/revisions/latest/download > "$dir/node-exporter-full.json" \
            || note "couldn't download the Node Exporter Full dashboard (Grafana works without it)"
    fi
}

d1_up() {
    work_up d1
    dashboards_up
    docker run -d --name s10-jaeger --network "$NET" --ip 10.60.0.30 -p 127.0.0.1:8112:16686 "$JAEGER_IMAGE" >/dev/null
    docker run -d --name s10-prom --network "$NET" --ip 10.60.0.31 -p 127.0.0.1:8113:9090 \
        -v "$LAB/d1/prometheus.yml:/etc/prometheus/prometheus.yml:ro" "$PROM_IMAGE" >/dev/null
    docker run -d --name s10-grafana --network "$NET" --ip 10.60.0.32 -p 127.0.0.1:8111:3000 \
        -e GF_AUTH_ANONYMOUS_ENABLED=true -e GF_AUTH_ANONYMOUS_ORG_ROLE=Admin -e GF_AUTH_DISABLE_LOGIN_FORM=true \
        -e GF_ANALYTICS_REPORTING_ENABLED=false -e GF_NEWS_NEWS_FEED_ENABLED=false \
        -v "$LAB/d1/grafana/provisioning:/etc/grafana/provisioning:ro" \
        -v "$LAB/temp/dashboards:/var/lib/grafana/dashboards:ro" "$GRAFANA_IMAGE" >/dev/null
    docker run -d --name s10-exporter --network "$NET" --ip 10.60.0.33 "$EXPORTER_IMAGE" \
        --nginx.scrape-uri=http://10.60.0.10:8080/stub_status >/dev/null
    edge_up || return 1
    echo "  waiting for Prometheus and Grafana..."
    local i
    for i in $(seq 40); do
        curl -s --max-time 2 http://127.0.0.1:8113/-/ready | grep -qi ready \
            && curl -s --max-time 2 http://127.0.0.1:8111/api/health | grep -q ok && break
        sleep 1
    done
}

d1_check() {
    local c
    for c in s10-apps s10-edge s10-node s10-jaeger s10-prom s10-grafana s10-exporter; do
        running "$c" && ok "$c running" || bad "$c is not running (./lab.sh logs ${c#s10-})"
    done
    docker exec s10-edge "${D1_NGX[@]}" -t -q 2>/dev/null && ok "work/d1/nginx.conf passes nginx -t" \
        || bad "work/d1/nginx.conf fails nginx -t (./lab.sh t)"
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://localhost:8110/)" = 200 ] \
        && ok "edge answers on http://localhost:8110/" || bad "no 200 from http://localhost:8110/"
    curl -s --max-time 3 http://127.0.0.1:8119/stats | grep -q shop-1 && ok "shop control on 127.0.0.1:8119" \
        || bad "shop control 127.0.0.1:8119 not answering"
    curl -s --max-time 3 -o /dev/null http://127.0.0.1:8112/ && ok "Jaeger UI http://127.0.0.1:8112" || bad "Jaeger UI not answering"
    curl -s --max-time 3 http://127.0.0.1:8113/-/ready | grep -qi ready && ok "Prometheus http://127.0.0.1:8113" \
        || bad "Prometheus not ready"
    curl -s --max-time 3 http://127.0.0.1:8111/api/health | grep -q ok && ok "Grafana http://127.0.0.1:8111" \
        || bad "Grafana not answering (./lab.sh logs grafana)"
    [ -s "$LAB/modules/ngx_http_vhost_traffic_status_module.so" ] && ok "VTS module built (modules/)" \
        || note "VTS module not built yet (Activity 3.7: ./lab.sh vts)"
}

vts_build() {
    echo "building nginx-module-vts against nginx $NGINX_VERSION (lab/vts/Dockerfile):"
    DOCKER_BUILDKIT=1 docker buildx build --build-arg NGINX_VERSION="$NGINX_VERSION" \
        --output type=local,dest="$LAB/modules" "$LAB/vts" || { bad "the build failed"; return 1; }
    ls -l "$LAB/modules/"
}

# ---------- Day 2 ----------
D2_NGX=(nginx -p /lab/ -c work/d2/nginx.conf)

ha_image() {
    local img="$1" base="$2"
    docker image inspect "$img" >/dev/null 2>&1 && return 0
    echo "  building $img (NGINX + keepalived) from $base"
    docker build -q --build-arg BASE="$base" -t "$img" "$LAB/d2" >/dev/null || { bad "image build failed"; return 1; }
}

d2_up() {
    work_up d2
    chmod +x "$LAB/d2/node.sh"
    ha_image "$HA_IMAGE" "nginx:$NGINX_VERSION" || return 1
    local n ip
    for n in lb1:10.60.0.11 lb2:10.60.0.12; do
        ip=${n#*:}; n=${n%%:*}
        docker run -d --name "s10-$n" --hostname "$n" --network "$NET" --ip "$ip" \
            --cap-add NET_ADMIN --cap-add NET_BROADCAST --cap-add NET_RAW \
            -v "$LAB:/lab" "$HA_IMAGE" >/dev/null
    done
    sleep 4
}

vip_holder() {
    local n
    for n in lb1 lb2 plb1 plb2; do
        running "s10-$n" || continue
        docker exec "s10-$n" ip -4 -o addr show eth0 2>/dev/null | grep -q "10.60.0.100/" && echo "${n#p}"
    done
}

d2_check() {
    local n c
    running s10-apps && ok "s10-apps running" || bad "s10-apps is not running"
    for n in lb1 lb2; do
        c=s10-$n
        running "$c" || { bad "$c is not running (docker start $c)"; continue; }
        docker exec "$c" pidof nginx >/dev/null && ok "$c: nginx running" || bad "$c: nginx not running"
        docker exec "$c" pidof keepalived >/dev/null && ok "$c: keepalived running" || bad "$c: keepalived not running"
    done
    docker exec s10-lb1 "${D2_NGX[@]}" -t -q 2>/dev/null && ok "work/d2/nginx.conf passes nginx -t" \
        || bad "work/d2/nginx.conf fails nginx -t (./lab.sh t)"
    local holder; holder=$(vip_holder | tr '\n' ' ')
    case "$(echo "$holder" | wc -w)" in
        1) ok "virtual IP 10.60.0.100 is on: $holder" ;;
        0) bad "no node holds the virtual IP 10.60.0.100" ;;
        *) bad "more than one node holds 10.60.0.100 (split brain): $holder" ;;
    esac
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://10.60.0.100/)" = 200 ] \
        && ok "http://10.60.0.100/ answers" || bad "no 200 from http://10.60.0.100/"
}

# ---------- Day 3 ----------
D3_NGX=(nginx -p /lab/ -c work/d3/nginx.conf -e logs/d3-error.log)

waf_wait() { # the Core Rule Set takes a few seconds to load before the port opens
    local i
    for i in $(seq 30); do
        curl -s -o /dev/null --max-time 2 http://localhost:8110/ && return 0
        sleep 1
    done
    return 1
}

d3_up() {
    work_up d3
    docker run -d --name s10-waf --hostname waf --network "$NET" --ip 10.60.0.15 -p 8110:8110 --user 0 \
        -v "$LAB:/lab" --entrypoint nginx "$CRS_IMAGE" "${D3_NGX[@]:1}" -g 'daemon off;' >/dev/null
    echo "  waiting for ModSecurity to load the Core Rule Set..."
    waf_wait || { bad "the WAF edge isn't answering:"; tail -5 "$LAB/logs/d3-error.log"; return 1; }
}

d3_check() {
    running s10-apps && ok "s10-apps running" || bad "s10-apps is not running"
    running s10-waf && ok "s10-waf running" || { bad "s10-waf is not running (./lab.sh logs waf)"; return; }
    docker exec s10-waf "${D3_NGX[@]}" -t -q 2>/dev/null && ok "work/d3/nginx.conf passes nginx -t" \
        || bad "work/d3/nginx.conf fails nginx -t (./lab.sh t)"
    local rules; rules=$(grep -o 'rules loaded inline/local/remote: [0-9/]*' "$LAB/logs/d3-error.log" 2>/dev/null | tail -1)
    [ -n "$rules" ] && ok "ModSecurity: $rules" || bad "no 'rules loaded' line in logs/d3-error.log"
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://localhost:8110/)" = 200 ] \
        && ok "edge answers on http://localhost:8110/" || bad "no 200 from http://localhost:8110/"
    local mode; mode=$(awk '$1 == "SecRuleEngine" {print $2}' "$LAB/work/d3/modsec/engine.conf")
    ok "SecRuleEngine $mode (work/d3/modsec/engine.conf)"
}

# ---------- shared ----------
edge_of() { case "$(day)" in d1) echo s10-edge ;; d2) echo s10-lb1 ;; d3) echo s10-waf ;; esac; }

ngx() { # nginx args... on the day's edge
    case "$(day)" in
        d1) docker exec s10-edge "${D1_NGX[@]}" "$@" ;;
        d2) docker exec s10-lb1 "${D2_NGX[@]}" "$@" ;;
        d3) docker exec s10-waf "${D3_NGX[@]}" "$@" ;;
        *) bad "no day is up (./lab.sh up d1|d2|d3)"; return 1 ;;
    esac
}

# reload_ok LOGFILE SIZE_BEFORE: did the master log an [emerg] since? (a reload can fail after nginx -t passed,
# e.g. a shared memory zone that can't change; the old configuration then keeps running)
reload_ok() {
    sleep 1
    local new; new=$(tail -c +"$(( $2 + 1 ))" "$1" 2>/dev/null | grep -E '\[emerg\]|\[alert\]' | tail -1)
    [ -z "$new" ] && return 0
    echo -e "  ${RED}reload refused, the old configuration is still running:${NC} ${new#*] }"
    return 1
}
logsize() { stat -c %s "$1" 2>/dev/null || echo 0; }

reload() {
    case "$(day)" in
        d1) ngx -t || return 1
            local sz; sz=$(logsize "$LAB/logs/d1-error.log")
            ngx -s reload && reload_ok "$LAB/logs/d1-error.log" "$sz" ;;
        d2) ngx -t || return 1
            local n
            for n in lb1 lb2; do
                running "s10-$n" || { note "s10-$n is not running: skipped"; continue; }
                docker exec "s10-$n" pidof nginx >/dev/null || { note "$n: nginx isn't running: skipped"; continue; }
                local sz; sz=$(logsize "$LAB/logs/d2-error-$n.log")
                docker exec "s10-$n" "${D2_NGX[@]}" -s reload 2>/dev/null \
                    && reload_ok "$LAB/logs/d2-error-$n.log" "$sz" && echo "  $n reloaded"
            done ;;
        d3) ngx -t || return 1
            local sz; sz=$(logsize "$LAB/logs/d3-error.log")
            ngx -s reload && echo "  reloading: ModSecurity reloads the Core Rule Set (~8 s)..."
            sleep 7; reload_ok "$LAB/logs/d3-error.log" "$sz" ;;
        *) bad "no day is up"; return 1 ;;
    esac
}

check() {
    local d; d=$(day)
    echo "Sprint 10 lab check: ${d:-no day is up}"
    case "$d" in
        d1) d1_check ;;
        d2) d2_check ;;
        d3) d3_check ;;
        *) bad "no day is up: ./lab.sh up d1|d2|d3"; return 1 ;;
    esac
    if [ "$FAILED" = 0 ]; then echo -e "${GREEN}Sprint 10 Day ${d#d} is ready to go.${NC}"
    else echo -e "${RED}Something above needs fixing before you start.${NC}"; return 1; fi
}

up() {
    local d="${1:-}"
    case "$d" in d1|d2|d3) ;; *) echo "usage: ./lab.sh up d1|d2|d3"; return 1 ;; esac
    dirs_up
    local prev; prev=$(day)
    stop_all
    [ -n "$prev" ] && [ "$prev" != "$d" ] && echo "  removed Day ${prev#d}'s containers"
    net_up
    echo "$d" > "$DAYFILE"
    apps_up
    "${d}_up" || return 1
    check
}

# ---------- Plus ----------
plus_ready() {
    [ -s "$LICENSE" ] || { bad "no license at $LICENSE (docs/nginx-plus-lab.md)"; return 1; }
}

plus_d1() {
    docker run -d --name s10-plus --hostname plus --network "$NET" --ip 10.60.0.60 \
        -p 8115:8115 -p 127.0.0.1:8085:8085 \
        -v "$LICENSE:/etc/nginx/license.jwt:ro" -v "$LAB:/lab" \
        "$PLUS_IMAGE" nginx -p /lab/ -c work/plus/d1.conf -e logs/plus-d1-error.log -g 'daemon off;' >/dev/null
    docker run -d --name s10-plus-exporter --network "$NET" --ip 10.60.0.61 "$EXPORTER_IMAGE" \
        --nginx.plus --nginx.scrape-uri=http://10.60.0.60:8085/api >/dev/null
}

plus_one() {
    local key="$HOME/plus/dataplane.key"
    [ -s "$key" ] || { bad "no data plane key at $key (NGINX One Console > Manage > Data Plane Keys)"; return 1; }
    [ "$(stat -c %a "$key")" = 600 ] || note "$key is mode $(stat -c %a "$key"); chmod 600 it"
    docker rm -f s10-one >/dev/null 2>&1
    # The key is mounted as a file and read through ..._TOKENPATH: it never appears in
    # `docker inspect`, the process list or the environment
    docker run -d --name s10-one --hostname kestrel-edge-one --network "$NET" --ip 10.60.0.62 -p 8116:8110 \
        -v "$LICENSE:/etc/nginx/license.jwt:ro" \
        -v "$key:/run/secrets/dataplane.key:ro" \
        -v "$LAB/work/plus/one.conf:/etc/nginx/nginx.conf:ro" \
        -e NGINX_AGENT_COMMAND_SERVER_HOST=agent.connect.nginx.com \
        -e NGINX_AGENT_COMMAND_SERVER_PORT=443 \
        -e NGINX_AGENT_COMMAND_AUTH_TOKENPATH=/run/secrets/dataplane.key \
        -e NGINX_AGENT_COMMAND_TLS_SKIP_VERIFY=false \
        -e NGINX_AGENT_INSTANCE_GROUP=kestrel-edges \
        "$AGENT_IMAGE" >/dev/null
    sleep 5
    running s10-one && ok "s10-one running (NGINX Plus + Agent); it should appear in the console within a minute" \
        || { bad "s10-one exited:"; docker logs s10-one 2>&1 | tail -10; }
}

plus_d2() {
    ha_image "$PLUS_HA_IMAGE" "$PLUS_IMAGE" || return 1
    docker rm -f s10-lb1 s10-lb2 >/dev/null 2>&1
    echo "  removed the open source nodes s10-lb1/s10-lb2; the Plus nodes take over their addresses"
    local n ip
    for n in lb1:10.60.0.11 lb2:10.60.0.12; do
        ip=${n#*:}; n=${n%%:*}
        docker run -d --name "s10-p$n" --hostname "$n" --network "$NET" --ip "$ip" \
            --cap-add NET_ADMIN --cap-add NET_BROADCAST --cap-add NET_RAW \
            -v "$LICENSE:/etc/nginx/license.jwt:ro" -v "$LAB:/lab" \
            -e NODE_CONF=work/plus/d2.conf "$PLUS_HA_IMAGE" >/dev/null
    done
    # Each node's Plus API (:8085) stays inside its container: helpers.sh's papi uses docker exec
    sleep 4
}

plus_compile() {
    mkdir -p "$LAB/work/plus/waf"
    chmod 777 "$LAB/work/plus/waf"   # the compiler runs as UID 101
    local f
    for f in policy log; do
        [ -s "$LAB/work/plus/waf/$f.json" ] || { bad "missing work/plus/waf/$f.json"; return 1; }
    done
    echo "compiling work/plus/waf/policy.json -> policy.tgz"
    docker run --rm -v "$LAB/work/plus/waf:/waf" "$WAF_COMPILER_IMAGE" -p /waf/policy.json -o /waf/policy.tgz \
        | python3 -c 'import json,sys; d=json.loads(sys.stdin.read().strip().splitlines()[-1]); print("  ", {k: d.get(k) for k in ("completed_successfully","policy_name","error_message")}, "signatures", (d.get("attack_signatures_package") or {}).get("version"))'
    echo "compiling work/plus/waf/log.json -> log.tgz"
    docker run --rm -v "$LAB/work/plus/waf:/waf" "$WAF_COMPILER_IMAGE" -l /waf/log.json -o /waf/log.tgz \
        | python3 -c 'import json,sys; d=json.loads(sys.stdin.read().strip().splitlines()[-1]); print("  ", {k: d.get(k) for k in ("completed_successfully","error_message")})'
}

plus_d3() {
    local w="$LAB/work/plus/waf"
    [ -s "$w/policy.tgz" ] || plus_compile || return 1
    mkdir -p "$w/bd_config" "$w/config"
    chown -R 101:101 "$w/bd_config" "$w/config" 2>/dev/null || chmod 777 "$w/bd_config" "$w/config"
    docker run -d --name s10-waf-enforcer --network "$NET" --ip 10.60.0.65 -e ENFORCER_PORT=50000 \
        -v "$w/bd_config:/opt/app_protect/bd_config" -v "$LAB/logs:/lab/logs" "$WAF_ENFORCER_IMAGE" >/dev/null   # the enforcer writes the security log
    docker run -d --name s10-waf-cfgmgr --network none \
        -v "$w/bd_config:/opt/app_protect/bd_config" -v "$w/config:/opt/app_protect/config" \
        -v "$w:/etc/app_protect/bundles" "$WAF_CFGMGR_IMAGE" >/dev/null
    # NGINX Plus with the F5 WAF module: the data plane image NGINX Ingress Controller ships for WAF v5,
    # run here as plain NGINX with our own nginx.conf (see the side quest guide)
    docker run -d --name s10-pwaf --hostname pwaf --network "$NET" --ip 10.60.0.60 \
        -p 8115:8115 -p 127.0.0.1:8085:8085 --user 0 \
        -v "$LICENSE:/etc/nginx/license.jwt:ro" -v "$LAB:/lab" \
        -v "$w/bd_config:/opt/app_protect/bd_config" -v "$w/config:/opt/app_protect/config" \
        -v "$w:/etc/app_protect/bundles" \
        --entrypoint nginx "$WAF_NGINX_IMAGE" -p /lab/ -c work/plus/d3.conf -e logs/plus-d3-error.log -g 'daemon off;' >/dev/null
    local i
    for i in $(seq 30); do
        grep -q waf_connected "$LAB/logs/plus-d3-error.log" 2>/dev/null && break
        sleep 1
    done
}

plus_edges() { case "$(day)" in d1) echo s10-plus ;; d2) echo s10-plb1 s10-plb2 ;; d3) echo s10-pwaf ;; esac; }
plus_conf()  { echo "work/plus/$(day).conf"; }
plus_ngx() { # container nginx-args...
    local c="$1"; shift
    case "$(day)" in
        d2) docker exec "$c" nginx -p /lab/ -c "$(plus_conf)" "$@" ;;
        *)  docker exec "$c" nginx -p /lab/ -c "$(plus_conf)" -e "logs/plus-$(day)-error.log" "$@" ;;
    esac
}

plus_work() {
    mkdir -p "$LAB/work/plus"
    case "$(day)" in
        d1) [ -f "$LAB/work/plus/d1.conf" ] || cp "$LAB/plus/d1.conf" "$LAB/work/plus/"
            [ -f "$LAB/work/plus/one.conf" ] || cp "$LAB/plus/one.conf" "$LAB/work/plus/" ;;
        d2) [ -f "$LAB/work/plus/d2.conf" ] || cp "$LAB/plus/d2.conf" "$LAB/work/plus/" ;;
        d3) [ -f "$LAB/work/plus/d3.conf" ] || cp "$LAB/plus/d3.conf" "$LAB/work/plus/"
            mkdir -p "$LAB/work/plus/waf"
            [ -f "$LAB/work/plus/waf/policy.json" ] || cp "$LAB/plus/waf/policy.json" "$LAB/plus/waf/log.json" "$LAB/work/plus/waf/" ;;
    esac
}

plus() {
    local cmd="${1:-}"
    case "$cmd" in
        up)
            plus_ready || return 1
            local d; d=$(day)
            [ -n "$d" ] || { bad "start a day first: ./lab.sh up d1|d2|d3"; return 1; }
            plus_work
            docker rm -f s10-plus s10-plus-exporter s10-plb1 s10-plb2 s10-pwaf s10-waf-enforcer s10-waf-cfgmgr >/dev/null 2>&1
            "plus_$d" || return 1
            sleep 1
            local c
            for c in $(plus_edges); do
                running "$c" && ok "$c running" || { bad "$c exited:"; docker logs "$c" 2>&1 | tail -5; }
            done
            [ "$d" = d2 ] && { sleep 2; ok "virtual IP on: $(vip_holder | tr '\n' ' ')"; }
            curl -s --max-time 3 http://127.0.0.1:8085/api/ >/dev/null && ok "Plus API http://127.0.0.1:8085/api/"
            ;;
        reload)
            local c; c=$(plus_edges | awk '{print $1}')
            plus_ngx "$c" -t || return 1
            for c in $(plus_edges); do
                running "$c" || continue
                local lf="$LAB/logs/plus-$(day)-error.log"
                [ "$(day)" = d2 ] && lf="$LAB/logs/d2-error-${c#s10-p}.log"
                local sz; sz=$(logsize "$lf")
                plus_ngx "$c" -s reload 2>/dev/null && reload_ok "$lf" "$sz" && echo "  $c reloaded"
            done ;;
        t)  plus_ngx "$(plus_edges | awk '{print $1}')" -t ;;
        T)  plus_ngx "$(plus_edges | awk '{print $1}')" -T ;;
        one) plus_ready && plus_work && plus_one ;;
        compile) plus_work; plus_compile ;;
        down)
            docker rm -f s10-plus s10-plus-exporter s10-one s10-plb1 s10-plb2 s10-pwaf s10-waf-enforcer s10-waf-cfgmgr >/dev/null 2>&1
            echo "Plus containers removed"
            [ "$(day)" = d2 ] && { d2_up >/dev/null; echo "open source nodes s10-lb1/s10-lb2 back"; } ;;
        *) echo "usage: ./lab.sh plus up|reload|t|T|one|compile|down" ;;
    esac
}

case "${1:-}" in
    up)      up "${2:-}" ;;
    check)   check ;;
    reload)  reload ;;
    t)       ngx -t ;;
    T)       ngx -T ;;
    fresh)   case "${2:-}" in d1|d2|d3) work_up "$2" force ;; *) echo "usage: ./lab.sh fresh d1|d2|d3" ;; esac ;;
    edge)    [ "$(day)" = d1 ] && edge_up && echo "edge (and node_exporter) recreated" ;;
    vts)     vts_build ;;
    ka-reload)
             for n in lb1 lb2 plb1 plb2; do running "s10-$n" && docker exec "s10-$n" kill -HUP 1 && echo "  keepalived on $n reloaded"; done ;;
    vip)     echo "virtual IP 10.60.0.100 is on: $(vip_holder | tr '\n' ' ')" ;;
    logs)    docker logs -f --tail 50 "s10-${2:-edge}" ;;
    plus)    shift; plus "$@" ;;
    down)    stop_all; docker network rm "$NET" >/dev/null 2>&1; rm -f "$DAYFILE"; echo "Sprint 10 containers and network removed (work/ stays)" ;;
    *)       sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
