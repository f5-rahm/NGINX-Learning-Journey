"""Sprint 10 lab tools, called by helpers.sh: python3 tools.py COMMAND [ARGS].

  jlog FILE N        the last N lines of a JSON access log, pretty-printed
  trace ID           a trace from Jaeger (127.0.0.1:8112), span by span
  prom QUERY         one PromQL query against Prometheus (127.0.0.1:8113)
  audit FILE N       the last N ModSecurity audit log entries
"""
import json
import sys
import urllib.parse
import urllib.request


def jlog(path, n):
    for line in open(path).read().splitlines()[-int(n):]:
        try:
            print(json.dumps(json.loads(line), indent=1))
        except ValueError:
            print("NOT JSON:", line)


def get(url):
    try:
        with urllib.request.urlopen(url, timeout=5) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return {"http_error": e.code}


def trace(trace_id):
    d = get(f"http://127.0.0.1:8112/api/v3/traces/{trace_id}")
    if "result" not in d:
        sys.exit("no such trace (yet): spans reach Jaeger a few seconds after the request")
    for rs in d["result"]["resourceSpans"]:
        svc = [a["value"].get("stringValue") for a in rs["resource"]["attributes"] if a["key"] == "service.name"]
        for ss in rs["scopeSpans"]:
            for s in ss["spans"]:
                ms = (int(s["endTimeUnixNano"]) - int(s["startTimeUnixNano"])) / 1e6
                parent = s.get("parentSpanId") or "-"
                print(f"span {s['spanId']}  parent {parent:16}  service {svc[0] if svc else '?'}  "
                      f"name \"{s['name']}\"  {ms:.1f} ms")
                for a in s.get("attributes", []):
                    if not a["key"].startswith("@"):
                        print(f"    {a['key']} = {list(a['value'].values())[0]}")


def prom(query):
    d = get("http://127.0.0.1:8113/api/v1/query?" + urllib.parse.urlencode({"query": query}))
    if d.get("status") != "success":
        sys.exit(str(d.get("error", d)))
    if not d["data"]["result"]:
        print("(no series)")
    for r in d["data"]["result"]:
        m = {k: v for k, v in r["metric"].items() if k not in ("instance", "job")}
        print(m or "{}", r["value"][1])


def audit(path, n):
    for line in open(path).read().splitlines()[-int(n):]:
        t = json.loads(line)["transaction"]
        req = t["request"]
        print(f"{t['response']['http_code']}  {req['method']} {req['uri'][:70]}  id={t['unique_id']}")
        for m in t.get("messages", []):
            det = m["details"]
            print(f"   {det['ruleId']:>6}  {m['message'][:72]}  [{det['data'][:60]}]")


if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    {"jlog": jlog, "trace": trace, "prom": prom, "audit": audit}[cmd](*args)
