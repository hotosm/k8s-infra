#!/usr/bin/env python3
"""Breaks run.py in one way at a time. The self-test must fail for each, or it isn't testing that line."""
import pathlib
import shutil
import subprocess
import sys
import tempfile

LAB = pathlib.Path(__file__).resolve().parent.parent
MUTANTS = {
    "run_case() doesn't call compare": ('different, listed = compare(case, nginx["seen"], seen)', "different, listed = [], []"),
    "run_case() drops compare's result": ("wrong += different", "pass"),
    "run_case() drops judge's result": ("wrong, listed = judge(case, seen), []", "wrong, listed = [], []"),
    "exit code of run() is always 0": ('return 1 if count["fail"] else 0', "return 0"),
    "main() drops the exit code": ("return run(args)", "run(args)"),
    "no baseline check": ("if not usable:", "if False:"),
    "a baseline for another request is fine": ('and nginx.get("case") == recorded_case(case)', ""),
    "an errored baseline is fine": ('and not nginx["seen"].get("error")', ""),
    "a control counts": ('outcome = "control" if control else', "outcome ="),
    "--save nginx for anyone": ('if args.save == "nginx" and args.target != "nginx":', "if False:"),
    "named differences not saved": ('"differences": named(case, seen)', '"differences": []'),
    "curl: no TLS verification": ('"--cacert", str(CA),', '"-k",'),
    "websocket: no TLS verification": ("context.set_alpn", "context.check_hostname = False; context.verify_mode = ssl.CERT_NONE; context.set_alpn"),
    "curl: follows redirects": ('"-sS",', '"-sS", "-L",'),
    "curl: no --path-as-is": ('"--path-as-is",', ""),
    "curl: no -q": ('"curl", "-q",', '"curl",'),
    "curl: no --noproxy": ('"--noproxy", "*",', ""),
    "curl: errors ignored": ("if code:", "if False:"),
    "any address": ("if not ipaddress.ip_address(address).is_loopback:", "if False:"),
    "a dead port counts as refused TLS": ("and certificate(other_name, target)", ""),
    "compare ignores Location": ("raw_before, raw_now, counts=not same)", "raw_before, raw_now, counts=False)"),
    "compare ignores Vary": ('"content-type", "vary"]', '"content-type"]'),
    "compare ignores Content-Encoding": ('COMPARED = ["location", "content-encoding",', 'COMPARED = ["location",'),
    "compare ignores Content-Type": ('"content-type", "vary"]', '"vary"]'),
    "compare ignores Access-Control-*": ('or (name.startswith("access-control-") and case.get("row") == "R2")', ""),
    "Access-Control-* counts in every row": ('and case.get("row") == "R2")', ")"),
    "Access-Control-* counts except in R3": ('case.get("row") == "R2")', 'case.get("row") != "R3")'),
    "judge ignores no_cors": ('wrong.append(f"expected no CORS headers, got', '(f"expected no CORS headers, got'),
    "a slow upload isn't slow": ('command += ["--limit-rate", case["upload_rate"]]', "pass"),
    "no CORS summary": ("summary = cors_outside_r2(results)", "summary = None"),
    "the CORS summary includes R2": ('result["row"] != "R2"', "True"),
    "compare ignores the query": ('("service", "method", "path", "query", "body_bytes")', '("service", "method", "path", "body_bytes")'),
    "compare ignores the method": ('("service", "method", "path", "query", "body_bytes")', '("service", "path", "query", "body_bytes")'),
    "compare ignores a non-JSON body": ('check("body hash", nginx.get("body_sha256"), seen.get("body_sha256"))', "pass"),
    "compare ignores the status": ('counts=not both_accepted)', "counts=False)"),
    "compare ignores headers to the backend": ('check(f"to the backend, {name}", old_values, new_values, counts=False)', "pass"),
    "HSTS counts everywhere": ('"content-type", "vary"]', '"content-type", "vary", "strict-transport-security"]'),
    "an echoed origin isn't named": ('found.append(f"ECHOED ORIGIN', '(f"ECHOED ORIGIN'),
    "a 301 isn't named": ('found.append("301 REDIRECT', '("301 REDIRECT'),
    "any set of allowed methods": ('SETS = ["vary", "access-control-allow-methods",', 'SETS = ["vary",'),
    "a missing header is fine": ('wrong.append(f"header {name}: missing")', "pass"),
    "compare counts the max-age": ('if name == "access-control-max-age" and raw_before and raw_now:', "if False:"),
    "any allowed origin": ('if found not in (["*"], [want]):', "if False:"),
    "judge ignores the status": ("if seen.get(\"status\") not in (want if isinstance(want, list) else [want]):", "if False:"),
    "judge ignores forged backend headers": ("if text in value:", "if False:"),
    "forged headers are matched by exact case": ("if n.lower() == name]:", "if n == name]:"),
    "judge ignores the Location": ('check("header location", [resolve(case["url"], value)]', 'check("", [], []) if True else check("", []'),
}

source = (LAB / "test/run.py").read_text()
survived = 0
with tempfile.TemporaryDirectory() as tmp:
    for folder in ("test", "backend"):
        shutil.copytree(LAB / folder, pathlib.Path(tmp, folder))
    copy = pathlib.Path(tmp, "test/run.py")
    for name, (old, new) in MUTANTS.items():
        if sys.argv[1:] and not any(word in name for word in sys.argv[1:]):
            continue  # python3 test/mutants.py WORD... runs only the mutants whose name has one of these words
        assert source.count(old) == 1, f"{name}: found {source.count(old)} times, so this mutant needs updating"
        copy.write_text(source.replace(old, new))
        done = subprocess.run([sys.executable, str(copy), "--self-test"], capture_output=True, text=True)
        failures = [line[6:] for line in done.stdout.splitlines() if line.startswith("FAIL")]
        caught = done.returncode != 0 and failures
        survived += not caught
        print(f"{'caught  ' if caught else 'SURVIVED'}  {name}" + (f"  <- {failures[0][:90]}" if caught else ""), flush=True)
ran = [name for name in MUTANTS if not sys.argv[1:] or any(word in name for word in sys.argv[1:])]
print(f"{len(ran) - survived} of {len(ran)} caught")
if not ran:
    print("no mutant name contains any of: " + " ".join(sys.argv[1:]), file=sys.stderr)
sys.exit(1 if survived or not ran else 0)
