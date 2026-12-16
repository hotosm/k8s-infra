"""Self-test for run.py: the real backend and some broken servers, all on loopback. Run it with run.py --self-test.

test/mutants.py checks this file: it breaks run.py in many ways, and each must make the self-test fail.
"""
import concurrent.futures
import copy
import gzip
import json
import os
import pathlib
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading

import run

bad = []


def expect_that(ok, what):
    print(f"{'ok  ' if ok else 'FAIL'}  {what}")
    if not ok:
        bad.append(what)


# --- Servers

def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def on(port):
    return run.Target("127.0.0.1", port, port)


def answer_once(data):
    """Sends these bytes to one client and hangs up. Returns the port."""
    server = socket.create_server(("127.0.0.1", 0))

    def serve():
        conn, _ = server.accept()
        with server, conn:
            conn.recv(65536)
            conn.sendall(data)
    threading.Thread(target=serve, daemon=True).start()
    return server.getsockname()[1]


def tls_front(certs, backend_port, refuse=None, alert=False):
    """TLS in front of the backend. Hangs up on the server name `refuse`, or on everyone if it is "all"."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(certs / "lab.crt", certs / "lab.key")
    if alert:
        context.sni_callback = lambda sock, name, _: ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME if name == refuse else None
    server = socket.create_server(("127.0.0.1", 0))

    def pump(source, sink):
        try:
            while data := source.recv(65536):
                sink.sendall(data)
        except OSError:
            pass
        for sock in (source, sink):
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def client(conn):
        hello = conn.recv(4096, socket.MSG_PEEK)
        if not alert and refuse and (refuse == "all" or refuse.encode() in hello):
            return conn.close()
        try:
            conn = context.wrap_socket(conn, server_side=True)
        except OSError:
            return
        upstream = socket.create_connection(("127.0.0.1", backend_port))
        for pair in ((conn, upstream), (upstream, conn)):
            threading.Thread(target=pump, args=pair, daemon=True).start()

    def serve():
        while True:
            threading.Thread(target=client, args=(server.accept()[0],), daemon=True).start()
    threading.Thread(target=serve, daemon=True).start()
    return server.getsockname()[1]


def make_certificates(certs):
    """A CA and a certificate for lab.test and other.test only."""
    certs.mkdir(parents=True)

    def openssl(*args):
        subprocess.run(["openssl", *args], cwd=certs, check=True, capture_output=True)
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=self-test CA", "-keyout", "ca.key", "-out", "ca.crt",
            "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign")
    openssl("req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=self-test", "-keyout", "lab.key", "-out", "lab.csr")
    (certs / "ext").write_text("subjectAltName=DNS:lab.test,DNS:other.test\nbasicConstraints=critical,CA:FALSE\nauthorityKeyIdentifier=keyid\n")
    openssl("x509", "-req", "-in", "lab.csr", "-CA", "ca.crt", "-CAkey", "ca.key", "-CAcreateserial", "-days", "2", "-extfile", "ext", "-out", "lab.crt")


# --- Breaking a response

def header(name, *new):
    def change(seen):
        seen["headers"] = [pair for pair in seen["headers"] if pair[0] != name] + [[name, value] for value in new]
    return change


def put(*path_and_value):
    *path, last, value = path_and_value

    def change(seen):
        for key in path:
            seen = seen[key]
        seen[last] = value
    return change


def both(*changes):
    def change(seen):
        for one in changes:
            one(seen)
    return change


def broken(seen, change):
    copied = copy.deepcopy(seen)
    change(copied)
    return copied


# --- The tests

def assertions(target):
    """For each assertion: the true response passes and each broken copy fails. Returns the assertions covered."""
    used = set()

    def prove(name, case, breaks, seen=None):
        seen = seen or run.fetch(case, target)
        wrong = run.judge(case, seen)
        expect_that(not wrong, f"{name}: the true response passes {wrong or ''}")
        for what, change in breaks.items():
            expect_that(run.judge(case, broken(seen, change)), f"{name}: {what} is caught")
        used.update(case["expect"])

    base = "http://lab.test"
    prove("request", {"url": f"{base}/a/b?q=1", "expect": {
        "status": 200, "service": "svc", "path": "/a/b", "query": "q=1", "backend_headers": {"host": "lab.test"}}}, {
        "wrong status": put("status", 500), "wrong service": put("backend", "service", "other"), "wrong path": put("backend", "path", "/b"),
        "lost query": put("backend", "query", ""), "wrong Host": put("backend", "headers", [["Host", "other"]]),
        "no Host": put("backend", "headers", []), "answer not from the backend": put("backend", None)})
    forged = {"x-forwarded-for": "1.2.3.4", "x-real-ip": "6.6.6.6"}
    prove("forged headers", {"url": f"{base}/", "expect": {"service": "svc", "backend_headers_lack": forged}},
          {"a forged value kept": put("backend", "headers", [["X-Forwarded-For", "1.2.3.4"]]),
           "a forged value appended": put("backend", "headers", [["x-forwarded-for", "1.2.3.4,10.42.0.1"]]),
           "the second header is forged": put("backend", "headers", [["X-Real-IP", "10.0.0.1"], ["X-Real-IP", "6.6.6.6"]]),
           "no backend answer": put("backend", None)},
          {"status": 200, "backend": {"service": "svc", "headers": [["X-Forwarded-For", "10.42.0.1"], ["X-Real-IP", "10.42.0.1"],
                                                                      ["X-Original-Forwarded-For", "1.2.3.4"]]}})
    prove("either status", {"url": f"{base}/", "expect": {"status": [200, 204]}}, {"a third status": put("status", 201)})
    for what, query in {"JSON": "", "other": "?size=10"}.items():
        seen = run.http({"url": f"{base}/{query}"}, target)
        expect_that(run.judge({"expect": {"service": None}}, seen), f"controller's own answer: {what} from the backend is caught")
    prove("double slash", {"url": f"{base}//a", "expect": {"path": "//a"}}, {"merged slashes": put("backend", "path", "/a")})
    name, own = "access-control-allow-origin", "https://backend.example"
    prove("response headers", {"url": f"{base}/?cors=1", "expect": {"headers": {name: own}}},
          {"missing header": header(name), "wrong header": header(name, "*"), "duplicate header": header(name, own, own)})
    methods = "access-control-allow-methods"
    prove("header sets", {"expect": {"headers": {methods: "GET, PUT,POST"}}},
          {"a missing entry": header(methods, "GET, PUT"), "an extra entry": header(methods, "GET, PUT, POST, PATCH"), "no header": header(methods)},
          {"headers": [[methods, "post,get, Put"]]})
    age = "access-control-max-age"
    prove("header presence", {"expect": {"headers_present": [age]}}, {"a missing header": header(age)}, {"headers": [[age, "5"]]})
    prove("allowed origin", {"url": f"{base}/?cors=1", "headers": [f"Origin: {own}"], "expect": {"allow_origin": own}},
          {"no origin": header(name), "another origin": header(name, "https://other.example"), "two origins": header(name, "*", own)})
    expect_that(not run.judge({"url": base, "expect": {"allow_origin": own}}, {"headers": [[name, "*"]]}), "allowed origin: * passes")
    prove("plain body", {"url": f"{base}/?size=2000", "expect": {"encoding": None, "body_size": 2000}},
          {"unwanted compression": header("content-encoding", "gzip"), "short body": put("body_bytes", 1999), "changed body": put("body_sha256", "0")})
    seen = run.http({"url": f"{base}/?size=2000"}, target)
    prove("compression", {"expect": {"encoding": "gzip"}},
          {"missing compression": header("content-encoding"), "wrong encoding": header("content-encoding", "br"),
           "compression that saves nothing": put("wire_bytes", 2000)},
          broken(seen, both(header("content-encoding", "gzip"), put("wire_bytes", 100))))
    for encoding, data in {"gzip": gzip.compress(b"x" * 99),
                           "br": subprocess.run(["brotli", "-c"], input=b"x" * 99, capture_output=True).stdout}.items():
        whole, cut = {"headers": [["content-encoding", encoding]]}, {"headers": [["content-encoding", encoding]]}
        run.read_body(whole, data)
        run.read_body(cut, data[:-4])
        expect_that(whole.get("body_bytes") == 99 and "error" not in whole, f"a {encoding} body is decoded")
        expect_that(run.judge({"expect": {}}, cut), f"a truncated {encoding} body is caught")
    prove("upload", {"url": f"{base}/", "method": "POST", "upload_mib": 2, "expect": {"upload": "intact"}},
          {"lost bytes": put("backend", "body_bytes", 1), "changed bytes": put("backend", "body_sha256", "0")})
    prove("no CORS", {"url": f"{base}/", "expect": {"no_cors": True}},
          {"an allowed origin": header(name, "*"), "another CORS header": header(age, "1"), "a backend's own headers": header("access-control-allow-credentials", "true")})
    prove("slow upload", {"url": f"{base}/", "method": "POST", "upload_mib": 2, "upload_rate": "1M", "expect": {"upload": "intact", "min_seconds": 1.5}},
          {"an upload at full speed": put("seconds", 0.2)})
    prove("trickled body", {"url": f"{base}/?trickle=3&size=200", "expect": {"body_size": 200, "min_seconds": 2.5}},
          {"a body at once": put("seconds", 0.2), "a short body": put("body_bytes", 199), "a changed body": put("body_sha256", "0")})
    prove("delay", {"url": f"{base}/?delay=1", "expect": {"min_seconds": 1}}, {"early answer": put("seconds", 0.2)})
    prove("events", {"url": f"{base}/?sse=3", "kind": "sse", "expect": {"sse_events": 3}},
          {"a lost event": put("events", [0, 0.5]), "buffered events": put("events", [1.5, 1.5, 1.5])})
    prove("websocket", {"url": "ws://lab.test/", "kind": "ws", "idle": 1, "expect": {"ws": "open"}},
          {"no upgrade": put("status", 200), "a lost echo": put("echoes", 1), "an early close": put("closed_after", 60)})
    prove("idle close", {"expect": {"ws": [55, 75]}},
          {"staying open": both(put("closed_after", None), put("echoes", 2)), "closing early": put("closed_after", 5.0)},
          {"status": 101, "echoes": 1, "closed_after": 60.0})
    prove("certificate", {"expect": {"certificate": ["a", "b"]}}, {"another certificate": put("certificate", "c")}, {"certificate": "b"})
    used.add("or_tls_refused")  # proven in connections()

    at = {"url": "https://lab.test/x/y", "expect": {"headers": {"location": "https://lab.test/ui"}}}
    for text, ok in {"https://lab.test/ui": True, "/ui": True, "https://lab.test:443/ui": True, "//LAB.test/ui": True, "../ui": True,
                     "http://lab.test/ui": False, "https://lab.test:8443/ui": False, "https://lab.test/ui/": False, "https://lab.test/ui?a=1": False}.items():
        expect_that((not run.judge(at, {"headers": [["location", text]]})) == ok, f"Location: {text} is {'the same' if ok else 'different'}")
    return used


def comparison(target):
    """Comparing with the nginx recording: what counts, what is only listed, and what gets a name."""
    case = {"row": "R2", "url": "http://lab.test/a?q=1", "headers": ["Origin: https://example.org"], "expect": {"status": 200}}
    true = run.http(case, target)
    expect_that(run.compare(case, true, true) == ([], []), "comparison: the same response has no differences")
    added = broken(true, both(header("location", "/a"), header("vary", "Accept-Encoding"), header("content-encoding", "br")))
    for what, change in {
            "status": put("status", 201), "service": put("backend", None), "path": put("backend", "path", "/b"),
            "query": put("backend", "query", ""), "method": put("backend", "method", "POST"), "extra CORS header": header("access-control-max-age", "1"),
            "content type": header("content-type", "text/plain"), "Location": header("location", "/b"), "no Location": header("location"),
            "Vary": header("vary"), "Content-Encoding": header("content-encoding", "gzip")}.items():
        expect_that(run.compare(case, added, broken(added, change))[0], f"comparison: a different {what} counts")
    text = run.http({"url": "http://lab.test/?size=100"}, target)
    expect_that(run.compare(case, text, broken(text, put("body_sha256", "0")))[0], "comparison: a different non-JSON body counts")

    def listed(what, before, after, *texts):
        counts, others = run.compare(case, before, after)
        expect_that(not counts and all(any(text in line for line in others) for text in texts), f"comparison: {what} is listed but doesn't count")
    listed("another header", true, broken(true, header("server", "other")), "server")
    listed("HSTS", true, broken(true, header("strict-transport-security", "max-age=1")), "strict-transport-security")
    listed("the same Location in other words", added, broken(added, header("location", "http://lab.test:80/a")), "location")
    request = true["backend"]["headers"]
    listed("a request header lost on the way", true, broken(true, put("backend", "headers", [h for h in request if h[0] != "Origin"])), "to the backend", "origin")
    listed("a request header changed on the way", true, broken(true, put("backend", "headers", [h for h in request if h[0] != "Host"] + [["Host", "x"]])), "to the backend", "host")
    listed("a request header added on the way", true, broken(true, put("backend", "headers", request + [["X-New", "1"]])), "to the backend", "x-new")
    either = case | {"expect": {"status": [200, 204]}}
    expect_that(not run.compare(either, true, broken(true, put("status", 204)))[0], "comparison: two accepted statuses don't count as different")

    age = "access-control-max-age"
    aged = broken(true, header(age, "1728000"))
    listed("another max-age", aged, broken(aged, header(age, "600")), age)
    expect_that(run.compare(case, aged, true)[0], "comparison: a missing max-age counts")
    allow = "access-control-allow-headers"
    allowed = broken(true, header(allow, "Range,Authorization"))
    expect_that(run.compare(case, allowed, broken(true, header(allow, "authorization, range"))) == ([], []), "comparison: order and case of allowed headers don't matter")
    expect_that(run.compare(case, allowed, broken(true, header(allow, "Range")))[0], "comparison: a missing allowed header counts")

    redirect = {"url": "http://lab.test/", "expect": {"status": [301, 308]}}
    before, after = {"headers": [], "status": 308}, {"headers": [], "status": 301}
    expect_that(not run.judge(redirect, after) and not run.compare(redirect, before, after)[0], "redirect: 301 instead of 308 passes")
    expect_that([line.split(":")[0] for line in run.named(redirect, after)] == ["301 REDIRECT"], "named: 301 instead of 308")
    expect_that(run.named(redirect, before) == [], "named: 308 is nothing special")

    origin = "access-control-allow-origin"
    star, echo = broken(true, header(origin, "*")), broken(true, header(origin, "https://example.org"))
    listed("an echoed origin instead of *", star, echo, origin)
    expect_that(run.compare(case, star, broken(true, header(origin, "https://other.example")))[0], "comparison: another allowed origin counts")
    expect_that(run.named(case, star) == [], "named: * is nothing special")
    expect_that([line.split(":")[0] for line in run.named(case, echo)] == ["ECHOED ORIGIN"], "named: an echoed origin")
    risky = run.named(case, broken(echo, header("access-control-allow-credentials", "true")))
    expect_that([line.split(":")[0] for line in risky] == ["ECHOED ORIGIN", "SECURITY"], "named: an echoed origin with credentials is a security difference")

    for what, before, change in [("an extra CORS header", true, header(age, "1")), ("a missing allowed header", allowed, header(allow, "Range")),
                                 ("another allowed origin", star, header(origin, "https://other.example"))]:
        expect_that(run.compare(case, before, broken(before, change))[0], f"comparison: {what} counts in R2")
        for row in ("R1", "R3", "R6", "R8", "R11"):
            counts, others = run.compare(case | {"row": row}, before, broken(before, change))
            expect_that(not counts and any("access-control-" in line for line in others), f"comparison: {what} in {row} is listed but doesn't count")

    def result(row, name, *lines):
        return {"id": name, "row": row, "result": "pass", "other_differences": list(lines)}
    both_lines = ("header access-control-allow-origin: nginx had ['*'], got []", "header server: nginx had ['a'], got ['b']")
    expect_that(run.cors_outside_r2([result("R1", "a", *both_lines), result("R2", "b", *both_lines), result("R3", "c", both_lines[1]),
                                     result("R8", "d", "to the backend, access-control-max-age: x"), result("R6", "e", both_lines[0])])
                == "CORS differs outside R2 in 2 cases (listed only): a, e", "summary: names the cases outside R2, and only those")
    expect_that(run.cors_outside_r2([result("R1", "a", *both_lines[:1])]) == "CORS differs outside R2 in 1 case (listed only): a", "summary: one case")
    expect_that(run.cors_outside_r2([result("R2", "b", *both_lines), result("R3", "c", both_lines[1])]) is None, "summary: nothing to say without such cases")

def connections(target, certs):
    """Curl and websocket options, TLS verification and broken connections."""
    def get(port, **case):
        case = {"url": "http://lab.test/", "expect": {"status": 200}} | case
        return run.judge(case, run.http(case, on(port)))

    ok = b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\nhello"
    expect_that(get(answer_once(ok % 5)) == [], "a complete response passes")
    expect_that(get(answer_once(ok % 50)), "a truncated body fails")
    expect_that(get(answer_once(b"")), "an empty reply fails")
    expect_that(get(free_port()), "a refused connection fails")
    for expect, what in (("open", "fails"), ([0, 9], "is not an idle close")):
        ws = {"url": "ws://lab.test/", "idle": 1, "expect": {"ws": expect}}
        expect_that(run.judge(ws, run.websocket(ws, on(free_port()))), f"a refused websocket {what}")

    found = run.http({"url": "http://lab.test/"}, on(answer_once(b"HTTP/1.1 302 Found\r\nLocation: http://lab.test/next\r\nContent-Length: 0\r\n\r\n")))
    expect_that(found.get("status") == 302 and "error" not in found, "a redirect is reported, not followed")
    case = {"url": "http://lab.test/a/../b", "expect": {"path": "/a/../b"}}
    expect_that(run.judge(case, run.http(case, target)) == [], "the path is sent as it is")
    with tempfile.TemporaryDirectory() as home:
        pathlib.Path(home, ".curlrc").write_text('header = "X-Curlrc: yes"\n')
        dead = f"http://127.0.0.1:{free_port()}"
        old = dict(os.environ)
        os.environ.update(CURL_HOME=home, HOME=home)
        seen = run.http({"url": "http://lab.test/"}, target)
        expect_that(seen.get("backend") and "X-Curlrc" not in dict(seen["backend"]["headers"]), "curl ignores the user's .curlrc")
        os.environ.update(http_proxy=dead, https_proxy=dead, ALL_PROXY=dead)
        expect_that(not run.http({"url": "http://lab.test/"}, target).get("error"), "curl ignores proxy variables")
        os.environ.clear()
        os.environ.update(old)

    front = tls_front(certs, target.http)
    for host, good in {"lab.test": True, "wrong.test": False}.items():
        ws = {"url": f"wss://{host}/", "kind": "ws", "idle": 1, "expect": {"ws": "open"}}
        expect_that((not get(front, url=f"https://{host}/")) == good, f"curl: a certificate that {'covers' if good else 'does not cover'} the name")
        expect_that((not run.judge(ws, run.websocket(ws, on(front)))) == good, f"websocket: a certificate that {'covers' if good else 'does not cover'} the name")

    case = {"url": "https://other.test/", "expect": {"status": 404, "service": None, "or_tls_refused": "lab.test"}}
    for what, port, accepted in (
            ("a TLS alert for this name only", tls_front(certs, target.http, "other.test", alert=True), True),
            ("hanging up on this name only", tls_front(certs, target.http, "other.test"), True),
            ("hanging up on every name", tls_front(certs, target.http, "all"), False),
            ("a refused connection", free_port(), False), ("an answer with another status", front, False)):
        expect_that((not run.judge(case, run.http(case, on(port)))) == accepted, f"refused TLS: {what} {'passes' if accepted else 'fails'}")
    plain = {"url": "https://other.test/", "expect": {"status": 404}}
    expect_that(run.judge(plain, run.http(plain, on(tls_front(certs, target.http, "other.test")))), "refused TLS: fails in any other case")


def whole_program(port, certs, tmp):
    """Runs a copy of run.py with its own cases and results, as a user would."""
    lab = pathlib.Path(tmp, "lab")
    for folder in ("test", "results", ".work"):
        (lab / folder).mkdir(parents=True)
    shutil.copy(run.__file__, lab / "test/run.py")
    shutil.copytree(certs, lab / ".work/certs")
    cors = {"headers": ["Origin: https://backend.example"], "url": "https://lab.test/c?cors=1"}
    cases = [
        {"id": "main-get", "url": "https://lab.test/a?q=1", "expect": {"status": 200, "path": "/a"}},
        {"id": "main-ws", "url": "wss://lab.test/", "kind": "ws", "idle": 1, "expect": {"ws": "open"}},
        {"id": "main-long", "url": "https://lab.test/?delay=1", "long": True, "expect": {"min_seconds": 1}},
        {"id": "echo", **cors, "expect": {"allow_origin": "https://backend.example"}},
        {"id": "wrong", "url": "https://lab.test/", "expect": {"status": 500}},
        {"id": "control", "tag": "control", "url": "wss://lab.test/", "kind": "ws", "idle": 1, "expect": {"ws": [55, 75]}},
    ]
    (lab / "test/cases.json").write_text(json.dumps({"rows": {"R1": "x"}, "cases": [case | {"row": "R1", "source": "x"} for case in cases]}))
    recording = lab / "results/nginx.json"
    front = tls_front(certs, port)

    def program(*args, only="main"):
        done = subprocess.run([sys.executable, str(lab / "test/run.py"), *args, "--only", only, "--ports", str(port), str(front)], capture_output=True, text=True)
        return done.returncode, done.stdout + done.stderr

    def check(what, want, text, *args, **more):
        code, out = program(*args, **more)
        good = (code == 0) == want and text in out and "Traceback" not in out
        expect_that(good, f"program: {what}" + ("" if good else f" (exit {code}): {out[-400:]}"))

    def saved(name):
        path = lab / "results" / f"{name}.json"
        return {result["id"]: result for result in json.loads(path.read_text())["results"]} if path.exists() else {}

    check("a wrong answer gives a failing exit code", False, "1 failed", "nginx", only="wrong")
    check("without an nginx recording, the others fail", False, "no usable nginx recording", "traefik")
    check("--no-baseline allows it", True, "2 passed", "traefik", "--no-baseline")
    check("recording nginx without the long case", True, "1 not run", "nginx", "--save", "nginx")
    check("a recording without the long case fails it", False, "no usable nginx recording", "traefik", "--long")
    check("recording nginx", True, "3 passed", "nginx", "--long", "--save", "nginx")
    check("the same answers pass", True, "3 passed", "traefik", "--long")
    good = recording.read_text()

    def tampered(what, text, change):
        data = json.loads(good)
        change({result["id"]: result for result in data["results"]}, data)
        recording.write_text(json.dumps(data))
        check(what, False, text, "traefik", "--long")
        recording.write_text(good)
    tampered("a difference from the recording fails", "nginx had", lambda results, data: put("seen", "backend", "query", "q=2")(results["main-get"]))
    tampered("an errored recording fails", "no usable nginx recording", lambda results, data: put("seen", {"error": "x"})(results["main-get"]))
    tampered("a recording without this case fails", "no usable nginx recording", lambda results, data: data["results"].pop(0))
    tampered("a recording of another request fails", "no usable nginx recording", lambda results, data: put("case", "url", "https://lab.test/b")(results["main-get"]))
    data = json.loads(good)
    put("seen", "headers", [["access-control-max-age", "1"]])({result["id"]: result for result in data["results"]}["main-get"])
    recording.write_text(json.dumps(data))
    check("a CORS difference outside R2 is only summarised", True, "CORS differs outside R2 in 1 case (listed only): main-get", "traefik", "--long")
    recording.write_text(good)
    check("no CORS difference, no summary line", True, "3 passed", "traefik", "--long")
    expect_that("CORS differs" not in program("traefik", "--long")[1], "program: no summary line without a CORS difference")
    check("only nginx may write nginx.json", False, "refusing", "traefik", "--no-baseline", "--save", "nginx")
    check("--save takes a plain name", False, "refusing", "traefik", "--no-baseline", "--save", "../results/nginx")
    expect_that(recording.read_text() == good, "program: the nginx recording is untouched")
    check("a control counts for nginx", False, "1 failed", "nginx", only="control")
    check("a control doesn't count for the others", True, "0 failed", "traefik", only="control")
    check("an echoed origin with credentials shows", True, "SECURITY", "traefik", "--no-baseline", "--save", "echo", only="echo")
    expect_that(any("SECURITY" in line for line in saved("echo").get("echo", {}).get("differences", [])), "program: and it is saved")
    for address in ("192.0.2.1", "0.0.0.0", "::"):
        check(f"refuses to connect to {address}", False, "refusing", "nginx", "--address", address)


def main():
    port = free_port()
    with tempfile.TemporaryDirectory() as tmp:
        certs = pathlib.Path(tmp, "certs")
        make_certificates(certs)
        run.CA = certs / "ca.crt"
        pathlib.Path(tmp, "services.txt").write_text(f"lab  svc  80  http  {port}\n")
        backend = subprocess.Popen([sys.executable, str(run.LAB / "backend/server.py"), f"{tmp}/services.txt"], stdout=subprocess.PIPE)
        try:
            backend.stdout.readline()
            for part in (lambda: prove_all(on(port)), lambda: comparison(on(port)), lambda: connections(on(port), certs), lambda: whole_program(port, certs, tmp)):
                try:
                    part()
                except Exception as error:  # a crash is a failure too, and must not hide the other parts
                    expect_that(False, f"crashed: {type(error).__name__}: {error}")
        finally:
            backend.kill()
    print("self-test " + (f"FAILED: {len(bad)}" if bad else "passed"))
    return 1 if bad else 0


def prove_all(target):
    used = assertions(target)
    unproven = sorted({key for case in run.load_cases() for key in case["expect"]} - used)
    expect_that(not unproven, f"every assertion in cases.json was seen failing {unproven or ''}")
