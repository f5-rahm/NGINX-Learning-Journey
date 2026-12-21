# Sprint 10 helpers: source this file (source helpers.sh) in every terminal you use for the lab.
#
#   r PATH [curl options]        one request to the edge: "<- STATUS", then the body
#                                (Day 1 and 3: http://localhost:8110; Day 2: the virtual IP http://10.60.0.100)
#   rh PATH [curl options]       the same, response headers only
#   shop stats | reset           the shop's counters: TCP connections, requests, idle drops per copy
#   shop set KEY=VALUE ...       switches: copy=shop-1 fail=1 | copy=shop-2 health=degraded | idle=2 | trace=1
#   load N [PATH] [CONC]         N requests (CONC at a time, default 10) to the edge with oha; prints the summary
#   alog [N] / elog [N]          the last N lines of the day's access log / error log
#
# Day 1:  jlog [N]               the last N lines of logs/d1-access.json, one JSON object per line, pretty-printed
#         trace ID               a trace from Jaeger, span by span (ID: 32 hex digits)
#         prom QUERY             one PromQL query against Prometheus, as "labels value" lines
# Day 2:  vipwatch [SECONDS]     poll the virtual IP 10 times a second; print a line when the answer changes
#         vip                    which node holds 10.60.0.100
#         node lb1|lb2 CMD...    run a command inside a node (e.g. node lb1 ip addr)
# Day 3:  attack NAME            sqli | xss | traversal | scanner | rce: one classic attack request
#         audit [N]              the last N audit log entries: status, URI, matched rules
#
# Plus:   pr PATH [opts]         one request to the Plus edge (:8115)
#         papi PATH              GET from the Plus API (Day 1 and 3: 127.0.0.1:8085; Day 2: PATH on lb1, or
#                                PLUS_NODE=lb2 papi PATH)
LAB10="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
CTL10="http://127.0.0.1:8119"

_day10() { cat "$LAB10/temp/day" 2>/dev/null; }
_edge10() { [ "$(_day10)" = d2 ] && echo "http://10.60.0.100" || echo "http://localhost:8110"; }

_show() { # curl args... : prints "<- STATUS" then the body
    local out code
    out=$(curl -s --max-time 15 -w '\n%{http_code}' "$@")
    code=${out##*$'\n'}
    echo "<- $code"
    printf '%s\n' "${out%$'\n'*}" | sed '/^$/d'
}

r()  { local p="$1"; shift; _show "$@" "$(_edge10)$p"; }
rh() { local p="$1"; shift; curl -s -o /dev/null -D - --max-time 15 "$@" "$(_edge10)$p" | tr -d '\r'; }
pr() { local p="$1"; shift; _show "$@" "http://localhost:8115$p"; }

shop() {
    case "${1:-stats}" in
        stats) curl -s "$CTL10/stats" ;;
        reset) curl -s "$CTL10/reset" >/dev/null && echo "shop counters reset" ;;
        set)   shift; local q; q=$(IFS='&'; echo "$*"); curl -s "$CTL10/set?$q" ;;
        *)     echo "usage: shop stats | reset | set KEY=VALUE ..." ;;
    esac
}

load() {
    local n="${1:-1000}" p="${2:-/}" c="${3:-10}"
    docker run --rm --network host ghcr.io/hatoo/oha:1.14.0 -n "$n" -c "$c" --no-tui "$(_edge10)$p" \
        | sed -n '/^Summary/,/^Response time histogram/p;/^Status code distribution/,$p' | grep -v histogram
}

alog() {
    case "$(_day10)" in
        d1) tail -n "${1:-10}" "$LAB10/logs/d1-access.log" ;;
        d2) tail -n "${1:-10}" "$LAB10/logs/d2-access.log" ;;
        d3) tail -n "${1:-10}" "$LAB10/logs/d3-access.log" ;;
    esac
}
elog() {
    case "$(_day10)" in
        d1) tail -n "${1:-10}" "$LAB10/logs/d1-error.log" ;;
        d2) tail -n "${1:-10}" "$LAB10"/logs/d2-error-lb*.log ;;
        d3) tail -n "${1:-10}" "$LAB10/logs/d3-error.log" ;;
    esac
}

jlog()  { python3 "$LAB10/tools.py" jlog "$LAB10/logs/d1-access.json" "${1:-3}"; }
trace() { python3 "$LAB10/tools.py" trace "$1"; }
prom()  { python3 "$LAB10/tools.py" prom "$1"; }

vip() { (cd "$LAB10" && ./lab.sh vip); }

node() { local n="$1"; shift; local c="s10-$n"; docker inspect "$c" >/dev/null 2>&1 || c="s10-p$n"; docker exec "$c" "$@"; }

vipwatch() {
    local secs="${1:-30}" last="" e t0 now
    t0=$(date +%s.%N)
    echo "watching http://10.60.0.100/ for ${secs}s (Ctrl-C to stop)"
    while :; do
        now=$(date +%s.%N)
        awk -v a="$now" -v b="$t0" -v s="$secs" 'BEGIN { exit !(a - b > s) }' && break
        e=$(curl -s -m 0.5 -o /dev/null -D - http://10.60.0.100/ | tr -d '\r' | awk -F': ' 'tolower($1) == "x-edge" { print $2 }')
        e=${e:-NO ANSWER}
        if [ "$e" != "$last" ]; then
            awk -v a="$now" -v b="$t0" -v e="$e" 'BEGIN { printf "%7.2fs  %s\n", a - b, e }'
            last=$e
        fi
        sleep 0.1
    done
}

attack() {
    case "$1" in
        sqli)      r "/search?q=1%27%20OR%20%271%27%3D%271" ;;
        xss)       r "/search?q=%3Cscript%3Ealert(document.cookie)%3C%2Fscript%3E" ;;
        traversal) r "/files/..%2f..%2f..%2fetc%2fpasswd" ;;
        scanner)   r "/" -A "sqlmap/1.8.4#stable (https://sqlmap.org)" ;;
        rce)       r "/search?q=%3Bcat%20%2Fetc%2Fpasswd" ;;
        *)         echo "usage: attack sqli | xss | traversal | scanner | rce" ;;
    esac
}

audit() { python3 "$LAB10/tools.py" audit "$LAB10/logs/d3-audit.json" "${1:-3}"; }

papi() {
    local p="$1"
    if [ "$(_day10)" = d2 ]; then
        docker exec "s10-p${PLUS_NODE:-lb1}" curl -s "http://127.0.0.1:8085/api/10$p"
    else
        curl -s "http://127.0.0.1:8085/api/10$p"
    fi | python3 -m json.tool 2>/dev/null || echo "(no JSON: is the Plus extension up, and is the path right?)"
}
