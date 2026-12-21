"""Sprint 10 lab: Kestrel Outfitters' shop, three copies in one container (s10-apps, 10.60.0.20).

  :9001 shop-1   :9002 shop-2   :9003 shop-3     the same application on three ports
  :8017 control  counters and switches (published on 127.0.0.1:8119)

Every path answers. What the application does with a request:

  GET  /anything[?delay=MS]     JSON: which copy answered, the connection and request numbers,
                                the trace headers it received, a few other headers
  GET  /status/CODE             answers with that status code
  GET  /catalog/NAME            cacheable: Cache-Control max-age=5, slow when ?delay= is given
  GET  /download?s=N            streams one 16 KB block a second for N seconds
  GET  /cart                    sets a session cookie (kestrel_cart) when the request has none
  GET  /account                 a customer record with a card number and an SSN (test data)
  GET  /search?q=...            echoes the search
  POST /anything                reads the body and reports its size
  GET  /healthz                 "OK" (200), or what control set: "DEGRADED" (200) or "DOWN" (503)

Control (port 8017):
  GET /stats                    per copy: TCP connections accepted, requests, closed-while-idle drops
  GET /reset                    zero the counters
  GET /set?copy=shop-1&fail=1   every request to shop-1 answers 500 (fail=0 to undo)
  GET /set?copy=shop-1&health=ok|degraded|down
  GET /set?idle=SECONDS         a connection left idle longer than this is closed when its next request
                                arrives, without an answer (0 = off). A server whose idle timeout fires
                                just as a request arrives looks exactly like this to its client.
  GET /set?trace=1              print each request's trace headers to the container log

Nothing here is hardened: it's a lab backend.
"""
import json
import socket
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

COPIES = {"shop-1": 9001, "shop-2": 9002, "shop-3": 9003}

lock = threading.Lock()
state = {"idle": 0.0, "trace": False,
         "copies": {c: {"fail": False, "health": "ok"} for c in COPIES}}


def fresh_stats():
    return {c: {"connections": 0, "requests": 0, "idle_drops": 0} for c in COPIES}


stats = fresh_stats()


def bump(copy, key):
    with lock:
        stats[copy][key] += 1


class Shop(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    copy = "?"
    conn_seq = 0

    def log_message(self, *args):
        pass

    # One handler object per TCP connection: number the connection and its requests
    def setup(self):
        super().setup()
        with lock:
            stats[self.copy]["connections"] += 1
            type(self).conn_seq += 1
            self.conn_no = type(self).conn_seq
        self.req_no = 0
        self.last_done = None

    def send_json(self, code, obj, extra=None):
        data = (json.dumps(obj, indent=1) + "\n").encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Shop-Copy", self.copy)
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def dropped_while_idle(self):
        idle = state["idle"]
        if idle and self.req_no > 0 and self.last_done and time.time() - self.last_done > idle:
            bump(self.copy, "idle_drops")
            self.close_connection = True
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            return True
        return False

    def handle_any(self):
        if self.dropped_while_idle():
            return
        self.req_no += 1
        bump(self.copy, "requests")
        u = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        if state["trace"]:
            print(f"{self.copy} {self.command} {self.path} traceparent={self.headers.get('traceparent')}",
                  flush=True)
        if "delay" in q:
            time.sleep(int(q["delay"]) / 1000)
        me = state["copies"][self.copy]
        try:
            if u.path == "/healthz":
                h = me["health"]
                text = {"ok": "OK\n", "degraded": "DEGRADED\n", "down": "DOWN\n"}[h].encode()
                self.send_response(503 if h == "down" else 200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(text)))
                self.end_headers()
                self.wfile.write(text)
                return
            if me["fail"]:
                return self.send_json(500, {"copy": self.copy, "error": "internal error"})
            if u.path.startswith("/status/"):
                return self.send_json(int(u.path.split("/")[2]), {"copy": self.copy, "path": u.path})
            if u.path.startswith("/catalog/"):
                return self.send_json(200, {"copy": self.copy, "item": u.path[9:], "made": time.strftime("%H:%M:%S")},
                                      {"Cache-Control": "max-age=5"})
            if u.path == "/download":
                # one 16 KB block a second, so NGINX's buffers fill and pass it on as it arrives
                secs = int(q.get("s", "10"))
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(secs * 16384))
                self.end_headers()
                for i in range(secs):
                    line = f"{self.copy} block {i}"
                    self.wfile.write((line + "." * (16383 - len(line)) + "\n").encode())
                    self.wfile.flush()
                    time.sleep(1)
                return
            if u.path.startswith("/cart"):
                # a session cookie, made by whichever copy first sees the customer
                extra = {}
                if "kestrel_cart=" not in (self.headers.get("Cookie") or ""):
                    extra["Set-Cookie"] = f"kestrel_cart={self.copy}-{self.conn_no}-{int(time.time())}; Path=/"
                return self.send_json(200, {"copy": self.copy, "cart_cookie": self.headers.get("Cookie")}, extra)
            if u.path == "/account":
                return self.send_json(200, {"customer": "Jo Rivera", "email": "jo@example.com",
                                            "card": "4111-1111-1111-1111", "ssn": "123-45-6789",
                                            "copy": self.copy})
            self.send_json(200, {
                "copy": self.copy, "connection": self.conn_no, "request_on_connection": self.req_no,
                "method": self.command, "path": u.path, "query": q, "body_bytes": len(body),
                "traceparent": self.headers.get("traceparent"), "tracestate": self.headers.get("tracestate"),
                "x_request_id": self.headers.get("X-Request-ID"),
                "user_agent": self.headers.get("User-Agent")})
        finally:
            self.last_done = time.time()

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_HEAD = handle_any


class Control(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        global stats
        u = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        with lock:
            if u.path == "/reset":
                stats = fresh_stats()
            elif u.path == "/set":
                if "idle" in q:
                    state["idle"] = float(q["idle"])
                if "trace" in q:
                    state["trace"] = q["trace"] == "1"
                copies = [q["copy"]] if q.get("copy") in COPIES else list(COPIES) if q.get("copy") == "all" else []
                for c in copies:
                    if "fail" in q:
                        state["copies"][c]["fail"] = q["fail"] == "1"
                    if q.get("health") in ("ok", "degraded", "down"):
                        state["copies"][c]["health"] = q["health"]
            out = {"stats": stats, "idle_drop_after": state["idle"] or "off",
                   "switches": state["copies"]}
        data = (json.dumps(out, indent=1) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def serve(handler, port):
    srv = ThreadingHTTPServer(("0.0.0.0", port), handler)
    srv.daemon_threads = True
    srv.request_queue_size = 256
    srv.serve_forever()


if __name__ == "__main__":
    for name, port in COPIES.items():
        h = type(name, (Shop,), {"copy": name, "conn_seq": 0})
        threading.Thread(target=serve, args=(h, port), daemon=True).start()
    print("shop-1 :9001, shop-2 :9002, shop-3 :9003, control :8017", flush=True)
    sys.stdout.flush()
    serve(Control, 8017)
