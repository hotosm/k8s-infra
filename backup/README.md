# Cluster Backups

- Most of our application state is backed up by ArgoCD / GitOps.
- All except:
  - The SealedSecrets master key.
  - Persistent volumes / storage, backed up daily by Velero.
  - CloudNativePG databases, backed up to S3 by barman-cloud.

## 1. Sealed Secret Master Key

- Install the sealed-secrets controller, then restore the backed up
  master key secret:

```bash
kubectl apply -f main.yaml
```

## 2. Velero (Storage)

- Velero backs up all namespaces daily (except `kube-system`, `velero`
  and `postgres`) and keeps them 30 days. See `apps/platform/velero/helm/values.yaml`.
- Volume data is copied through the pods, so backups need the whole
  namespace, not just the PVs/PVCs.
- To test this, restore on a local TalosOS cluster.

> [!IMPORTANT]
> Switch to the new cluster now. It needs a StorageClass named `gp3`
> before the restore, as our PVCs use it.

We install Velero before ArgoCD, so Velero restores the pods with their
volumes first, and ArgoCD then picks them up without touching the data.
`restore-values.yaml` makes the backup bucket read-only and turns off the
schedule, so the new cluster can't change or add to the prod backups:

```bash
kubectl create namespace velero
kubectl apply -f apps/platform/velero/sealed-secret.yaml

helm upgrade --install velero velero \
  --repo https://vmware-tanzu.github.io/helm-charts --version 12.2.5 \
  -n velero \
  -f apps/platform/velero/helm/values.yaml \
  -f backup/restore-values.yaml
```

Check backups:

```bash
velero get backups
```

Restore the namespaces that have volumes
(see `velero backup describe <backup-name> --details`):

```bash
velero restore create --from-backup <backup-name> \
  --include-namespaces <namespace>,<namespace> \
  --exclude-resources secrets \
  --wait

# Then check if success
kubectl get pods --all-namespaces
kubectl get pvc,pv --all-namespaces
```

## 3. ArgoCD (Apps)

To restore the ArgoCD setup:

- Go to `kubernetes/argocd-bootstrap` and follow the instructions
  to install ArgoCD and the root app.
- Restore the databases from S3 as in
  [docs/tutorial/postgres.md](../docs/tutorial/postgres.md),
  with the archiver `serverName` bumped.
- To force sync all the apps, run:

```bash
argocd app sync --all
```

> [!WARNING]
> In a test restore, keep the `velero` app from syncing (it has auto-sync),
> or the test cluster starts backing up into the prod bucket.
