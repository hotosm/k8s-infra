#!/usr/bin/env python3
"""loop.py HOST PORT STOPFILE MAXSECONDS: a request loop for steps 6 and 7.
Two clients run until STOPFILE exists (or MAXSECONDS pass):
  new   a new TCP+TLS connection and one GET every 0.1 s
  keep  one long-lived connection, one GET every 0.25 s; it reconnects after an error and counts that
It prints one line per failure and per change of the served certificate (time.time(), sha256 of the DER, first 12 hex),
and at the end one JSON line with the totals. Certificates are not verified: this checks what is served, not trust."""
import hashlib, http.client, json, os, socket, ssl, sys, threading, time

host, port, stop, maxs = sys.argv[1], int(sys.argv[2]), sys.argv[3], float(sys.argv[4])
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
ctx.set_alpn_protocols(["http/1.1"])
end = time.time() + maxs
lock = threading.Lock()
res = {"new": {"n": 0, "fail": 0, "certs": []}, "keep": {"n": 0, "fail": 0, "reconnects": 0, "certs": []}}

def log(m):
    with lock: print(m, flush=True)

def connect():
    s = socket.create_connection(("127.0.0.1", port), timeout=3)
    ss = ctx.wrap_socket(s, server_hostname=host)
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    c.sock = ss
    return c, hashlib.sha256(ss.getpeercert(True)).hexdigest()[:12]

def get(c):
    c.request("GET", "/", headers={"Host": host}); r = c.getresponse(); r.read(); return r.status

def note_cert(kind, fp):
    certs = res[kind]["certs"]
    if not certs or certs[-1][1] != fp:
        certs.append((time.time(), fp)); log(f"{kind} cert {fp} first seen {time.time():.3f}")

def running(): return time.time() < end and not os.path.exists(stop)

def new_loop():
    while running():
        res["new"]["n"] += 1
        try:
            c, fp = connect(); st = get(c); c.close(); note_cert("new", fp)
            if st != 200: raise RuntimeError(f"status {st}")
        except Exception as e:
            res["new"]["fail"] += 1; log(f"new FAIL {time.time():.3f} {type(e).__name__} {e}")
        time.sleep(0.1)

def keep_loop():
    c = None
    while running():
        res["keep"]["n"] += 1
        try:
            if c is None: c, fp = connect(); note_cert("keep", fp)
            st = get(c)
            if st != 200: raise RuntimeError(f"status {st}")
        except Exception as e:
            res["keep"]["fail"] += 1; res["keep"]["reconnects"] += 1; log(f"keep FAIL {time.time():.3f} {type(e).__name__} {e}")
            try: c.close()
            except Exception: pass
            c = None
        time.sleep(0.25)

ts = [threading.Thread(target=f) for f in (new_loop, keep_loop)]
[t.start() for t in ts]; [t.join() for t in ts]
print("SUMMARY " + json.dumps(res), flush=True)
