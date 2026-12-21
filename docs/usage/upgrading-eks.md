# Upgrading EKS

Runbook for a single-minor control-plane upgrade (e.g. `1.33` → `1.34`).
EKS only supports one minor version per upgrade - **never skip versions**.

Set the target version once, use it throughout:

```bash
export TARGET=1.34
export REGION=us-east-1
export CLUSTER=hotosm-production-cluster
export CONTEXT=<your-kube-context>
```

Order: pre-checks -> control plane + add-ons -> core node group -> Karpenter AMIs -> verify.

The cluster is on the `STANDARD` support policy, so AWS upgrades the control plane by itself when standard support ends. Upgrade before that date:

```bash
aws eks describe-cluster-versions --region $REGION --cluster-versions <current version> \
  --query 'clusterVersions[0].endOfStandardSupportDate'
```

## 1. Pre-checks

Look for blockers in EKS Insights:

```bash
aws eks list-insights --region $REGION --cluster-name $CLUSTER \
  --query 'insights[?insightStatus.status!=`PASSING`]'
```

Investigate anything not PASSING. Insights refreshes on AWS's own schedule (~daily), so it can lag reality by up to a day - cross-check against actual cluster state before treating a warning as blocking.

Upgrade insights with `ERROR` must be fixed before upgrading.

### Deprecated APIs

Check apps for removed APIs:

```bash
# Live cluster: anything still calling a deprecated API
kubectl --context $CONTEXT get --raw /metrics | grep apiserver_requested_deprecated_apis

# Manifests under apps/
grep -rh '^apiVersion:' apps/ --include=*.yaml | sort | uniq -c

# Helm charts (version and values from apps/<app>.yaml or terraform/helm-repos.tf)
helm template <release> <chart> --repo <repo-url> --version <version> \
  -f <values-file> --kube-version $TARGET.0 | grep '^apiVersion:' | sort | uniq -c
```

For OCI charts, use `oci://<registry>/<chart>` instead of `<chart> --repo <repo-url>`. Compare against the [deprecation guide](https://kubernetes.io/docs/reference/using-api/deprecation-guide/).

Common breakers: `extensions/v1beta1`, `networking.k8s.io/v1beta1`, `policy/v1beta1`, `batch/v1beta1`, `autoscaling/v2beta*`.

### Operators

Check every operator supports the target version and upgrade it first if not. Karpenter is the usual blocker, see its [compatibility matrix](https://karpenter.sh/docs/upgrading/compatibility/#compatibility-matrix).

### Cluster state

```bash
kubectl --context $CONTEXT get clusters.postgresql.cnpg.io -n postgres  # healthy, prod DBs with 2 instances
kubectl --context $CONTEXT get pdb -A                                    # 0 allowed disruptions blocks the drain
bash scripts/k8s-helpers/verify-cnpg-backups.sh  # backups archiving (uses the current kube context)
```

- Check node capacity: the first new node in each AZ takes everything drained in that AZ.
- Pick a quiet time and let people know.

## 2. Look up target versions

```bash
# Add-ons
for addon in aws-ebs-csi-driver vpc-cni coredns kube-proxy; do
  echo "$addon: $(aws eks describe-addon-versions --region $REGION \
    --addon-name $addon --kubernetes-version $TARGET \
    --query 'addons[0].addonVersions[?compatibilities[0].defaultVersion==`true`].addonVersion' \
    --output text)"
done

# AL2023 release: full value for the node group, date part for Karpenter
aws ssm get-parameter --region $REGION --query Parameter.Value --output text \
  --name /aws/service/eks/optimized-ami/$TARGET/amazon-linux-2023/x86_64/standard/recommended/release_version

# NVIDIA AMI for Karpenter GPU nodes
aws ssm get-parameter --region $REGION --query Parameter.Value --output text \
  --name /aws/service/eks/optimized-ami/$TARGET/amazon-linux-2023/x86_64/nvidia/recommended/image_id
```

## 3. Control plane + add-ons

Edit `terraform/variables.tf`:

```hcl
kubernetes_version  = "1.34"
ebs_driver_version  = "..."
vpc_cni_version     = "..."
coredns_version     = "..."
kube_proxy_version  = "..."
```

- Always bump `kube_proxy_version`. Bump the others only if below the target's default, never downgrade.
- The plan should only change `aws_eks_cluster.cluster` and the `aws_eks_addon` resources.
- CI applies it on merge (~15 min). It can't be cancelled.

If CI fails, apply locally:

```bash
cd terraform
tofu init -var-file=vars/production.tfvars
tofu plan -var-file=vars/production.tfvars -out=upgrade.tfplan
tofu apply upgrade.tfplan
```

## 4. Core node group

EKS cordons **all** old nodes at once, then drains them one by one. If a CNPG primary and its replica are both on old nodes, the PDB blocks the drain and the update fails with `PodEvictionFailure` after 15 min. `scripts/infra-upgrades/cnpg-move-replicas.sh` moves the replicas to the new nodes first so the primaries can switch over.

1. Check no ScaleODM job is running (no `scaleodm-*` nodeclaims) and do a dry run (should say "No cordoned nodes"):

   ```bash
   kubectl --context $CONTEXT get nodeclaims
   CONTEXT=$CONTEXT ./scripts/infra-upgrades/cnpg-move-replicas.sh
   ```

2. Start the update:

   ```bash
   aws eks update-nodegroup-version --region $REGION \
     --cluster-name $CLUSTER --nodegroup-name core \
     --kubernetes-version $TARGET --release-version <release_version from section 2>
   ```

3. Watch the databases in a second terminal (status and primary of each cluster):

   ```bash
   kubectl --context $CONTEXT get clusters.postgresql.cnpg.io -n postgres -w
   ```

4. Once the old nodes are cordoned (~1 min), run the dry run again. If every AZ has a new node:

   ```bash
   CONTEXT=$CONTEXT DRY_RUN=0 ./scripts/infra-upgrades/cnpg-move-replicas.sh
   ```

5. Wait until the update is `Successful`:

   ```bash
   aws eks describe-update --region $REGION --name $CLUSTER --nodegroup-name core \
     --update-id <update-id> --query 'update.[status,errors]'
   ```

**Never use `--force` or disable PDBs**, recent writes can be lost.

Expect ~5 min per node. If the update fails, EKS rolls back. Fix the cause and run it again.

## 5. Karpenter AMIs

After the node group is done (and no `scaleodm-*` nodeclaims exist):

| File | Value |
|---|---|
| `apps/karpenter/ec2nodeclass.yaml` | `alias: al2023@vYYYYMMDD` |
| `apps/karpenter/scaleodm-ec2nodeclass.yaml` | same alias |
| `apps/karpenter/gpu-ec2nodeclass.yaml` | `id: <NVIDIA AMI>` |

Karpenter replaces its nodes once Argo syncs.

## 6. Verify

```bash
kubectl --context $CONTEXT get nodes -o wide
kubectl --context $CONTEXT get pods -A --field-selector=status.phase=Pending
kubectl --context $CONTEXT get clusters.postgresql.cnpg.io -n postgres
kubectl --context $CONTEXT get applications -n argocd
```

Insights can take up to a day to update.

## Notes

- All four EKS add-ons are Terraform-managed. Version bumps are variable changes only.
- New `aws_iam_role` or `aws_eks_addon` resources need `tags = { project = "k8s-control" }` (required by the CI role). Copy the pattern from `terraform/addons.tf`.
- A node group update can't be cancelled once started. Double-check the command before running it.
- Steps 3 and 4 can be on different days.
- The control plane can be rolled back one version within 7 days, see the [EKS rollback docs](https://docs.aws.amazon.com/eks/latest/userguide/rollback-cluster.html).
