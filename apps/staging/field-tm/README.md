# Field-TM staging

Opening a PR on [hotosm/field-tm](https://github.com/hotosm/field-tm) from `staging`
to `main` deploys <https://stage.field.hotosm.org>, via the `field-tm-staging`
ApplicationSet (`../field-tm.yaml`). Closing or merging the PR tears it down again.

| Component | Where it comes from |
| --- | --- |
| backend + planner | the chart, from the PR commit, image `sha-<head_sha>` |
| PostGIS | the same chart, `db.enabled=true`, ephemeral (`emptyDir`) |
| login | `dev.login.hotosm.org` (`../login.yaml`) |
| raw-data-api | prod's |

Not deployed yet: ODK Central, QFieldCloud and the QGIS packager, so publishing
projects to a field app fails. The rest, e.g. the planner, works.

## What survives between PRs

The namespace, quota and sealed secret (`Prune=false,Delete=false`). The database
is fresh for each PR, and also on any pod restart, so you need to make yourself
admin again after logging in:

```bash
kubectl -n field-staging exec deploy/field-tm-db -- \
  psql -U fieldtm -d fieldtm -c "UPDATE users SET is_admin = true WHERE username = 'xxx';"
```

## Secrets

The chart sets everything else from `helm/values.yaml`: `FTM_DOMAIN` (ingress host),
`AUTH_PROVIDER`, `HANKO_API_URL` and `LOGIN_URL` (dev.login), and `FTM_DB_*` (bundled
db). Values in the secret can't override these, so only the encryption key goes here.

```bash
# python -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())'
kubectl create secret generic field-tm-staging-secrets \
    --from-literal=ENCRYPTION_KEY='Ofh6E-8HDLzaVr1GC6JQNRr6T-AjCcVgueFB1bDVmNc=' \
    --dry-run=client \
    --namespace='field-staging' \
    -o yaml > secret.yaml

kubeseal -f secret.yaml -w sealed-secret.yaml
```

Then add `metadata.annotations` with
`argocd.argoproj.io/sync-options: Prune=false,Delete=false` to `sealed-secret.yaml`.
