# Envoy Gateway lab (#222)

Tests for [hotosm/k8s-infra#222](https://github.com/hotosm/k8s-infra/issues/222) (ingress-nginx to Envoy Gateway). They run HOT's patched ingress-nginx and Envoy Gateway v1.10.1 side by side in one small local k3s cluster, and send both the same 75 checks. The lab deploys nothing to the real cluster and talks to no HOT or AWS service.

## Requirements

- A Mac with Rancher Desktop running, and about 3 GB of memory free in its VM. The scripts use the Docker context `rancher-desktop`.
- `kubectl`, `helm`, `openssl`, `curl` and Python 3 (no packages); `jq` for the certificate test. Last run with Helm 4.3.1 and Python 3.15.3.
- Internet access, to download images and charts. Versions are pinned in `versions.env`.
- These ports free on 127.0.0.1: 16443, 18080, 18443, 28080, 28443, 38080, 38443.

Names like `stac.ai.hotosm.org` are pointed at your own machine; nothing is sent to HOT's servers.

## Run the main tests

```bash
cd scripts/envoy-gateway-lab
./reproduce.sh
```

About 15 minutes. It builds the cluster, installs everything, runs the test tool's self-test, runs both sets of tests and checks the counts. It stops if a lab cluster already exists. Exit code 0 only if both counts match.

The same, step by step:

```bash
./lab.sh up                      # cluster: one container, hot222-k3s
nginx/install.sh                 # HOT's nginx
./deploy.sh                      # test backend, certificates, 19 of HOT's Ingresses
envoy/install.sh policies        # Envoy Gateway, routes and policies
python3 test/run.py --self-test  # does the test tool catch wrong answers?
mkdir -p results
caffeinate -i python3 test/run.py nginx --long --save nginx   # first: Envoy is compared with this run
caffeinate -i python3 test/run.py envoy --long
```

- `--save nginx` writes `results/nginx.json` (not committed). The Envoy run reads it as the baseline.
- `--long` adds the slow cases. Without it, 8 cases are skipped.
- `--only TEXT` runs only the cases whose name contains TEXT, such as `--only R2`.
- `caffeinate` keeps the Mac awake. A run that the Mac slept through gave false failures.
- `envoy/install.sh routes` installs the routes without the policies, to see what Envoy does by default.

### Expected counts

| | Passed | Failed | Control |
| --- | --- | --- | --- |
| nginx | 75 | 0 | |
| Envoy | 48 | 26 | 1 |

The 26 Envoy failures are known differences: CORS on purpose (11), small nginx quirks (8), compression (4), only a `Vary` header (2), no 100 MiB upload limit (1). The control is a websocket that Envoy must close.

## Other checks

Run these on the finished lab. Use port 18443 for nginx and 28443 for Envoy. The scripts that take a label also save their output in `results/evidence-1c2/` (not committed); use a new label each time.

| Question | Command |
| --- | --- |
| Are slow responses cut? (4 minutes) | `checks/timeouts.sh 28443` |
| Who compresses what? | `checks/compression-optin.sh 28443` |
| Are CORS answers right? | `checks/cors-options.sh 28443` |
| Is there an upload limit? | `checks/upload-limit.sh 28443` |
| How much memory do uploads use? | `checks/upload-memory.sh envoy my-run` |
| What happens when an app restarts? | `checks/backend-restart.sh 28443 my-run 1` (last number: replicas) |
| What if an app never answers? (up to 6 minutes) | `checks/backend-hang.sh 28443 my-run` |
| What if the host name is unknown? | `checks/sni.sh 28080 28443` |
| Does the self-test notice a broken test tool? (slow) | `python3 test/mutants.py` |

The upload limit in `envoy/optional/` is not applied by default. With it on, Envoy buffers whole uploads and can hang or run out of memory:

```bash
./lab.sh k apply -f envoy/optional/upload-limit-stac-ai.yaml
checks/upload-memory.sh envoy my-limit-run "8"
./lab.sh k delete -f envoy/optional/upload-limit-stac-ai.yaml
./lab.sh k -n envoy-gateway-system describe pod -l app.kubernetes.io/component=proxy   # look for OOMKilled
```

## DNS and certificate tests

external-dns against a fake Route53 (about 45 minutes). It records what happened but does not judge it; read the `*.zone.txt` files in `results/evidence-1d/`.

```bash
extdns/run.sh setup      # also proves that external-dns can't reach AWS
extdns/run.sh step 1     # then steps 2 to 8, in order
extdns/run.sh clean
```

cert-manager with a local CA (about 11 minutes). A step stops when a check fails. Step 8 reads HOT's cert-manager config from `../../apps` in this repo.

```bash
certs-lab/run.sh all
```

## Clean up

```bash
./lab.sh down
```

This deletes the `hot222-k3s` container and its volumes, and nothing else. Downloads stay in `.work/`; `.work/` and `results/` are git-ignored.

## Troubleshooting

- Many failures at once: check whether the Mac slept, then run the tests again.
- "timed out waiting for" during `up`: run `./lab.sh up` again. It carries on where it stopped. `LAB_WAIT=600 ./lab.sh up` waits longer.
- After a reboot: start Rancher Desktop, then run `./lab.sh up`.
- State of the lab: `./lab.sh status`. Use `./lab.sh k ...` in place of `kubectl`; it only talks to the lab cluster.

## Not tested

Real AWS load balancers, Route53, Let's Encrypt, CloudFront, production load, and the 28 Ingresses that aren't in the lab. Some results vary between runs: how the proxy fails with the upload limit on, errors during an app restart, and memory figures.
