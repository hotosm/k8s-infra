#!/usr/bin/env python3
"""Runs test/cases.json against one controller and compares it with the expected values.

  run.py nginx|envoy|traefik [--long] [--save NAME] [--only TEXT] [--address IP] [--no-baseline]
  run.py --self-test

It only ever connects to a loopback address. Results go to .work/last-TARGET.json, or to
results/NAME.json with --save. Envoy and Traefik are also compared with results/nginx.json, and a case
without a usable recording there fails; --no-baseline skips the comparison, for red runs.
Exit code 0 means that every case that ran has passed. Any connection error is a failure.
"""
import argparse
import base64
import concurrent.futures
import gzip
import hashlib
import ipaddress
import json
import os
import pathlib
import re
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.parse

LAB = pathlib.Path(__file__).resolve().parent.parent
CA = LAB / ".work/certs/ca.crt"
PORTS = {"nginx": (18080, 18443), "envoy": (28080, 28443), "traefik": (38080, 38443)}  # HTTP, HTTPS

# Compared between controllers. Access-Control-* is compared in row R2 only, and the rest are only listed.
# Strict-Transport-Security is judged in row R10 alone. Either way, one difference doesn't fail every row.
COMPARED = ["location", "content-encoding", "content-type", "vary"]
# Different on every request, so only their presence is compared.
VOLATILE = ["x-request-id", "x-real-ip", "x-forwarded-for"]
# Comma-separated sets: order, case and spacing don't matter.
SETS = ["vary", "access-control-allow-methods", "access-control-allow-headers", "access-control-expose-headers"]


class Target:
    def __init__(self, address, http, https):
        if not ipaddress.ip_address(address).is_loopback:
            sys.exit(f"run.py: refusing {address}: not a loopback address")
        self.address, self.http, self.https = address, http, https

    def port(self, url):
        return self.https if url.startswith(("https:", "wss:")) else self.http


# --- Sending requests. Each function returns what was seen; "error" means that the case fails.

def http(case, target):
    seen = {}
    with tempfile.TemporaryDirectory() as tmp:
        command = [
            "curl", "-q", "-sS", "--noproxy", "*", "--path-as-is", "--connect-timeout", "5",
            "--max-time", str(case.get("timeout", 100)),
            # Empty host and port: whatever the URL says, connect here.
            "--connect-to", f"::{target.address}:{target.port(case['url'])}",
            "--cacert", str(CA), "-D", f"{tmp}/headers", "-X", case.get("method", "GET"),
        ]
        if case.get("insecure"):
            command.append("-k")
        for header in case.get("headers", []):
            command += ["-H", header]
        if "upload_rate" in case:
            command += ["--limit-rate", case["upload_rate"]]
        if "upload_mib" in case:
            data = os.urandom(1 << 20) * case["upload_mib"]
            pathlib.Path(tmp, "upload").write_bytes(data)
            seen["sent"] = {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
            command += ["-T", f"{tmp}/upload"]
        if case.get("kind") == "sse":
            command.append("-N")
        start = time.monotonic()
        curl = subprocess.Popen(command + [case["url"]], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        body, events = b"", []
        for line in curl.stdout:
            body += line
            if line.startswith(b"data:"):
                events.append(round(time.monotonic() - start, 2))
        message = curl.stderr.read().decode().strip()
        code = curl.wait()
        seen["seconds"] = round(time.monotonic() - start, 2)
        if code:
            seen["error"] = message or f"curl exit code {code}"
            other_name = case.get("expect", {}).get("or_tls_refused")
            if code == 35 and other_name and certificate(other_name, target):
                # The handshake failed for this name, but works for another one: the controller refuses the name.
                return {"tls_refused": seen["error"], "seconds": seen["seconds"]}
        headers = pathlib.Path(tmp, "headers")
        # Skip interim responses such as 100 Continue.
        blocks = re.split(r"\r?\n\r?\n", headers.read_text("latin-1").strip()) if headers.exists() else [""]
    lines = blocks[-1].splitlines()
    if not lines:
        seen.setdefault("error", "no response")
        return seen
    seen["status"] = int(lines[0].split()[1])
    seen["headers"] = [[name.strip().lower(), value.strip()] for name, _, value in (line.partition(":") for line in lines[1:])]
    if case.get("kind") == "sse":
        seen["events"] = events
    if "certificate" in case.get("expect", {}):
        seen["certificate"] = certificate(urllib.parse.urlsplit(case["url"]).hostname, target)
    read_body(seen, body)
    return seen


def read_body(seen, body):
    seen["wire_bytes"] = len(body)
    encoding = values(seen, "content-encoding")
    try:
        if encoding == ["gzip"]:
            body = gzip.decompress(body)
        elif encoding == ["br"]:
            body = subprocess.run(["brotli", "-dc"], input=body, capture_output=True, check=True).stdout
    except (OSError, EOFError, subprocess.CalledProcessError) as error:
        seen.setdefault("error", f"cannot decode the {encoding[0]} body: {error}")
        return
    seen["body_bytes"], seen["body_sha256"] = len(body), hashlib.sha256(body).hexdigest()
    try:
        seen["backend"] = json.loads(body)
        seen["backend"]["service"]
    except (ValueError, KeyError, TypeError):
        seen["backend"] = None
        seen["body_start"] = body[:200].decode("utf-8", "replace")


def tls_connect(conn, name):
    context = ssl.create_default_context(cafile=str(CA))
    context.set_alpn_protocols(["http/1.1"])
    return context.wrap_socket(conn, server_hostname=name)


def certificate(name, target):
    """The common name of the certificate served for this host name, or None if there is no valid one."""
    try:
        with socket.create_connection((target.address, target.https), timeout=5) as conn, tls_connect(conn, name) as tls:
            return dict(pair for part in tls.getpeercert()["subject"] for pair in part).get("commonName")
    except OSError:
        return None


def websocket(case, target):
    """Echo, stay idle, echo again."""
    url = urllib.parse.urlsplit(case["url"])
    key = base64.b64encode(os.urandom(16)).decode()
    seen = {"echoes": 0, "closed_after": None}

    def send(opcode, text):
        mask = os.urandom(4)
        conn.sendall(bytes([0x80 | opcode, 0x80 | len(text)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(text)))

    def echo(text):
        send(1, text)
        if stream.read(2 + len(text)) == bytes([0x81, len(text)]) + text:
            seen["echoes"] += 1

    try:
        conn = socket.create_connection((target.address, target.port(case["url"])), timeout=10)
        if url.scheme == "wss":
            conn = tls_connect(conn, url.hostname)
        with conn:
            conn.sendall((f"GET {url.path} HTTP/1.1\r\nHost: {url.hostname}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                          f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
            stream = conn.makefile("rb")
            head = b""
            while not head.endswith(b"\r\n\r\n"):
                byte = stream.read(1)
                if not byte:
                    raise ConnectionError("closed before the handshake finished")
                head += byte
            seen["status"] = int(head.split()[1])
            if seen["status"] != 101:
                return seen
            echo(b"one")
            start = time.monotonic()
            conn.settimeout(case["idle"])
            try:
                conn.recv(1)  # nothing is due, so data, an end or a reset all mean that it is being closed
                closed = True
            except TimeoutError:
                closed = False
            except OSError:
                closed = True
            if closed:
                seen["closed_after"] = round(time.monotonic() - start, 1)
                return seen
            conn.settimeout(10)
            echo(b"two")
            send(8, b"")
    except OSError as error:
        seen["error"] = f"{type(error).__name__}: {error}"
    return seen


def fetch(case, target):
    return websocket(case, target) if case.get("kind") == "ws" else http(case, target)


# --- Judging

def values(seen, name):
    return [value for header, value in seen.get("headers", []) if header == name]


def normal(name, found):
    """Header values in a form that can be compared. Two header lines stay two values, except for sets."""
    if name in SETS:
        return sorted({part.strip().lower() for value in found for part in value.split(",")})
    return sorted(found)


def resolve(url, location):
    """The absolute URL that a browser would go to, without a default port."""
    parts = urllib.parse.urlsplit(urllib.parse.urljoin(url, location))
    host = (parts.hostname or "") + (f":{parts.port}" if parts.port not in (None, {"http": 80, "https": 443}.get(parts.scheme)) else "")
    return urllib.parse.urlunsplit((parts.scheme, host, parts.path or "/", parts.query, parts.fragment))


def request_origin(case):
    return next((line.split(":", 1)[1].strip() for line in case.get("headers", []) if line.lower().startswith("origin:")), None)


def judge(case, seen):
    """Returns the list of things that are wrong."""
    if seen.get("tls_refused"):
        return []  # http() only sets this for a case that allows it
    if seen.get("error"):
        return [f"error: {seen['error']}"]
    wrong = []

    def check(what, want, got):
        if want != got:
            wrong.append(f"{what}: expected {want!r}, got {got!r}")

    backend = seen.get("backend") or {}
    for key, want in case["expect"].items():
        if key == "status":
            if seen.get("status") not in (want if isinstance(want, list) else [want]):
                check("status", want, seen.get("status"))
        elif key == "service":
            # null means that the controller answered, not a backend
            check("service", want, backend.get("service"))
            if want is None:
                check("backend body hash header", [], values(seen, "x-body-sha256"))
        elif key in ("path", "query"):
            check(key, want, backend.get(key))
        elif key == "backend_headers":
            for name, value in want.items():
                check(f"header {name} at the backend", [value], [v for n, v in backend.get("headers", []) if n.lower() == name])
        elif key == "backend_headers_lack":
            # The backend must not see the text a client forged in this header, in any of its values.
            if not backend:
                wrong.append("no backend answer to look at")
            for name, text in want.items():
                for value in [v for n, v in backend.get("headers", []) if n.lower() == name]:
                    if text in value:
                        wrong.append(f"header {name} at the backend carries the client's {text!r}: {value!r}")
        elif key == "headers":
            for name, value in want.items():
                if name == "location":
                    check("header location", [resolve(case["url"], value)], [resolve(case["url"], v) for v in values(seen, name)])
                    continue
                check(f"header {name}", normal(name, [value]), normal(name, values(seen, name)))
        elif key == "headers_present":
            for name in want:
                if not values(seen, name):
                    wrong.append(f"header {name}: missing")
        elif key == "no_cors":
            names = [header for header, _ in seen.get("headers", []) if header.startswith("access-control-")]
            if names:
                wrong.append(f"expected no CORS headers, got {sorted(set(names))}")
        elif key == "allow_origin":
            # Both let a browser's request from this origin succeed. named() reports which one it was.
            found = values(seen, "access-control-allow-origin")
            if found not in (["*"], [want]):
                wrong.append(f"allowed origin: expected ['*'] or [{want!r}], got {found!r}")
        elif key == "or_tls_refused":
            pass  # see http()
        elif key == "certificate":
            if seen.get("certificate") not in want:
                wrong.append(f"certificate: expected one of {want}, got {seen.get('certificate')!r}")
        elif key == "encoding":
            check("content-encoding", [want] if want else [], values(seen, "content-encoding"))
            if want and not seen["wire_bytes"] < seen["body_bytes"]:
                wrong.append(f"body is not smaller: {seen['wire_bytes']} bytes sent for {seen['body_bytes']}")
        elif key == "body_size":
            check("body size", want, seen["body_bytes"])
            check("body hash", values(seen, "x-body-sha256"), [seen["body_sha256"]])
        elif key == "upload":
            check("bytes at the backend", seen["sent"]["bytes"], backend.get("body_bytes"))
            check("hash at the backend", seen["sent"]["sha256"], backend.get("body_sha256"))
        elif key == "min_seconds":
            if seen["seconds"] < want:
                wrong.append(f"answered after {seen['seconds']} s, expected at least {want}")
        elif key == "sse_events":
            check("events", want, len(seen["events"]))
            # The backend sends them 0.5 s apart. Buffered events arrive together.
            gaps = [b - a for a, b in zip(seen["events"], seen["events"][1:])]
            if gaps and min(gaps) < 0.2:
                wrong.append(f"events did not arrive one by one: {seen['events']}")
        elif key == "ws":
            check("status", 101, seen.get("status"))
            if want == "open":
                check("echoes", 2, seen["echoes"])
                check("closed after", None, seen["closed_after"])
            else:
                check("echoes", 1, seen["echoes"])
                if seen["closed_after"] is None or not want[0] <= seen["closed_after"] <= want[1]:
                    wrong.append(f"closed after {seen['closed_after']} s, expected {want[0]} to {want[1]}")
        else:
            raise ValueError(f"unknown expectation: {key}")
    return wrong


def named(case, seen):
    """Differences that don't fail a case but must not be missed."""
    found = []
    if seen.get("status") == 301 and case["expect"].get("status") == [301, 308]:
        found.append("301 REDIRECT: nginx answers 308. With 301 a client may turn a POST into a GET")
    origin = request_origin(case)
    if origin and origin in values(seen, "access-control-allow-origin"):
        found.append(f"ECHOED ORIGIN: allows {origin} by name; nginx answers *")
        if values(seen, "access-control-allow-credentials") == ["true"]:
            found.append("SECURITY: echoed origin with Allow-Credentials: true lets any site read responses with the user's cookies; "
                         "browsers don't allow that with *")
    return found


def compare(case, nginx, seen):
    """Returns (differences that count, differences that are only listed) between an nginx recording and this response."""
    wrong, listed = [], []

    def check(what, before, now, counts=True):
        if before != now:
            (wrong if counts else listed).append(f"{what}: nginx had {before!r}, got {now!r}")

    if nginx.get("tls_refused") or seen.get("tls_refused"):
        check("TLS refused", bool(nginx.get("tls_refused")), bool(seen.get("tls_refused")), counts=False)
        return wrong, listed
    accepted = case["expect"].get("status")
    both_accepted = isinstance(accepted, list) and {nginx.get("status"), seen.get("status")} <= set(accepted)
    check("status", nginx.get("status"), seen.get("status"), counts=not both_accepted)
    if "echoes" in nginx:
        return wrong, listed
    check("certificate", nginx.get("certificate"), seen.get("certificate"), counts=False)

    from_backend = bool(values(nginx, "x-body-sha256")) or "events" in nginx
    if from_backend:
        before, now = nginx.get("backend") or {}, seen.get("backend") or {}
        for key in ("service", "method", "path", "query", "body_bytes"):
            check(key, before.get(key), now.get(key))
        if before:
            old, new = ([[name.lower(), value] for name, value in side.get("headers", [])] for side in (before, now))
            for name in sorted({name for name, _ in old + new}):
                old_values, new_values = ([("present" if name in VOLATILE else value) for n, value in side if n == name] for side in (old, new))
                check(f"to the backend, {name}", old_values, new_values, counts=False)
        else:
            check("body hash", nginx.get("body_sha256"), seen.get("body_sha256"))

    origins = (["*"], [request_origin(case)])
    for name in sorted({name for name, _ in nginx["headers"] + seen.get("headers", [])}):
        raw_before, raw_now = values(nginx, name), values(seen, name)
        if name in ("date", "content-length", "x-body-sha256"):
            continue
        if name == "location":
            same = [resolve(case["url"], v) for v in raw_before] == [resolve(case["url"], v) for v in raw_now]
            check("header location", raw_before, raw_now, counts=not same)
            continue
        # On its own error and redirect pages every controller has its own text, so the type doesn't count there.
        counts = (name in COMPARED or (name.startswith("access-control-") and case.get("row") == "R2")) and (from_backend or name != "content-type")
        if name == "access-control-allow-origin" and raw_before in origins and raw_now in origins:
            counts = False  # named() reports it
        if name == "access-control-max-age" and raw_before and raw_now:
            counts = False  # how long to cache a preflight is a matter of taste
        check(f"header {name}", normal(name, raw_before), normal(name, raw_now), counts)
    return wrong, listed


# --- Running

def load_cases():
    data = json.loads((LAB / "test/cases.json").read_text())
    ids = [case["id"] for case in data["cases"]]
    assert len(ids) == len(set(ids)), "duplicate case id"
    assert {case["row"] for case in data["cases"]} == set(data["rows"]), "a row has no cases"
    for case in data["cases"]:
        assert case["expect"] and case["source"], f"{case['id']}: needs expect and source"
    return data["cases"]


def recorded_case(case):
    """What a recording must have been made with to be comparable."""
    return {key: value for key, value in case.items() if key not in ("source", "uncertain", "settled", "tag")}


def load_baseline():
    path = LAB / "results/nginx.json"
    return {result["id"]: result for result in json.loads(path.read_text())["results"]} if path.exists() else {}


def run_case(case, target, name, long, baseline):
    """baseline: the nginx results by case id, or None to skip the comparison."""
    result = {"id": case["id"], "row": case["row"], "tag": case.get("tag"), "case": recorded_case(case)}
    if case.get("long") and not long:
        return result | {"result": "not run", "wrong": ["needs --long"]}
    seen = fetch(case, target)
    wrong, listed = judge(case, seen), []
    # A control shows that the test can tell a difference on nginx. It says nothing about another controller.
    control = case.get("tag") == "control" and name != "nginx"
    if baseline is not None and not control:
        nginx = baseline.get(case["id"], {})
        usable = nginx.get("seen") and not nginx["seen"].get("error") and nginx.get("case") == recorded_case(case)
        if not usable:
            wrong.append("no usable nginx recording in results/nginx.json: missing, not run, failed to connect, or for another request")
        elif not seen.get("error"):
            different, listed = compare(case, nginx["seen"], seen)
            wrong += different
    outcome = "control" if control else "fail" if wrong else "pass"
    return result | {"result": outcome, "wrong": wrong, "differences": named(case, seen), "other_differences": listed, "seen": seen}


def run(args):
    target = Target(args.address, *(args.ports or PORTS[args.target]))
    if args.save and not re.fullmatch(r"[a-z0-9-]+", args.save):
        sys.exit("run.py: refusing --save: use lower-case letters, digits and dashes")
    if args.save == "nginx" and args.target != "nginx":
        sys.exit("run.py: refusing --save nginx: that file is the nginx recording")
    baseline = None if args.target == "nginx" or args.no_baseline else load_baseline()

    cases = [case for case in load_cases() if args.only in case["id"]]
    if not cases:
        sys.exit(f"run.py: no case matches {args.only}")

    def one(case):
        return run_case(case, target, args.target, args.long, baseline)

    # Long cases wait most of the time, so they run side by side. The rest run one by one.
    with concurrent.futures.ThreadPoolExecutor(10) as pool:
        waiting = {case["id"]: pool.submit(one, case) for case in cases if case.get("long")}
        results = [waiting[case["id"]].result() if case.get("long") else one(case) for case in cases]

    for result in results:
        tag = f" [{result['tag']}]" if result["tag"] else ""
        print(f"{result['result']:8}{result['id']}{tag}")
        for line in result["wrong"] + result.get("differences", []):
            print(f"          {line}")
    count = {kind: sum(result["result"] == kind for result in results) for kind in ("pass", "fail", "not run", "control")}
    summary = cors_outside_r2(results)
    quirks = sum(result["result"] == "fail" and result["tag"] == "quirk" for result in results)
    print(f"{args.target}: {count['pass']} passed, {count['fail']} failed ({quirks} of them quirks), {count['not run']} not run, "
          f"{count['control']} controls not counted")
    if summary:
        print(summary)

    out = LAB / "results" / f"{args.save}.json" if args.save else LAB / ".work" / f"last-{args.target}.json"
    out.write_text(json.dumps({"target": args.target, "time": time.strftime("%FT%TZ", time.gmtime()), "long": args.long,
                               "compared_with_nginx": baseline is not None, "count": count, "results": results}, indent=1) + "\n")
    print(f"saved {out.relative_to(LAB)}")
    return 1 if count["fail"] else 0


def cors_outside_r2(results):
    """One line for the CORS differences that are only listed (they count in R2 alone), or None."""
    ids = [result["id"] for result in results if result["row"] != "R2"
           and any(line.startswith("header access-control-") for line in result.get("other_differences", []))]
    return f"CORS differs outside R2 in {len(ids)} case{'s' * (len(ids) != 1)} (listed only): {', '.join(ids)}" if ids else None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("target", nargs="?", choices=PORTS)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--long", action="store_true", help="also run the cases that take minutes")
    parser.add_argument("--save", metavar="NAME", help="write results/NAME.json")
    parser.add_argument("--only", default="", metavar="TEXT", help="only cases whose id contains TEXT")
    parser.add_argument("--no-baseline", action="store_true", help="don't compare with the nginx recording, for red runs")
    parser.add_argument("--address", default="127.0.0.1")
    parser.add_argument("--ports", nargs=2, type=int, metavar=("HTTP", "HTTPS"), help="other ports, for the self-test")
    args = parser.parse_args()
    if args.self_test:
        import selftest
        return selftest.main()
    if not args.target:
        parser.error("give a target or --self-test")
    return run(args)


if __name__ == "__main__":
    sys.exit(main())
