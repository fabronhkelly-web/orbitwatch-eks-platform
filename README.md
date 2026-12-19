# OrbitWatch: Production-Grade EKS Platform with GitOps, Observability and Incident Response

A satellite-tracking API (positions and close-approach alerts from public CelesTrak orbit data) running on an
Amazon EKS platform built the way a production team would run it: Terraform with remote state, Karpenter
autoscaling on Spot, GitOps with automatic canary rollback, policy-as-code, TLS, SLO-based alerting, a game day
with written postmortems, ML model serving, and tested backup/restore.

> Part of a cloud portfolio: [Golden AMI](https://github.com/fabronhkelly-web/rhel9-golden-ami-pipeline) ·
> [SSM fleet](https://github.com/fabronhkelly-web/aws-ssm-fleet-management) ·
> [Auto-remediation](https://github.com/fabronhkelly-web/aws-security-auto-remediation) ·
> [Backup & DR](https://github.com/fabronhkelly-web/aws-backup-dr-vault-lock) ·
> [Landing zone](https://github.com/fabronhkelly-web/aws-landing-zone-nist) ·
> [HIPAA PHI platform](https://github.com/fabronhkelly-web/hipaa-phi-platform) ·
> [EKS GitOps](https://github.com/fabronhkelly-web/aws-eks-gitops-cicd)

## Roadmap

| Phase | What it adds | Status |
|---|---|---|
| 1. Foundation | Terraform remote state (S3 native locking), VPC, EKS with KMS-encrypted secrets and audit logs, Karpenter on Spot, ECR, app CI with Trivy, GitHub OIDC | ✅ Done |
| 2. Secure delivery | Helm chart, Argo CD GitOps, Argo Rollouts canary with automatic rollback, image signing | 🔨 In progress |
| 3. Edge and secrets | Route 53 + ACM (HTTPS), AWS Load Balancer Controller, ExternalDNS, External Secrets + Secrets Manager, Kyverno policies, NetworkPolicies | ⏳ Planned |
| 4. Observability | Prometheus, Grafana, Loki, SLOs and burn-rate alerts | ⏳ Planned |
| 5. Game day | Injected failures, incident response, blameless postmortems with root cause | ⏳ Planned |
| 6. ML serving | Orbit-anomaly model with MLflow versioning and model metrics | ⏳ Planned |
| 7. DR and cost | Velero backup/restore test, cost report before/after Spot and right-sizing | ⏳ Planned |

## Architecture (phase 1)

```mermaid
flowchart LR
  dev[git push main] --> gha[GitHub Actions<br/>ruff, pytest, Trivy]
  gha -- OIDC, no keys --> ecr[(ECR<br/>immutable tags)]
  subgraph vpc[VPC, 3 AZs]
    subgraph eks[EKS]
      sys[system node group<br/>add-ons + Karpenter]
      karp[Karpenter] -- launches Spot/on-demand --> apps[app nodes]
      apps --> pods[OrbitWatch pods]
    end
    nat[NAT gateway]
  end
  ecr --> pods
  pods -- TLE download --> nat --> celestrak[(CelesTrak)]
```

## The app

| Endpoint | Purpose |
|---|---|
| `GET /satellites` | Catalog (default: CelesTrak "stations" group) |
| `GET /satellites/{norad_id}/position?at=ISO-8601` | Latitude, longitude and altitude, computed with SGP4 (Skyfield) |
| `GET /conjunctions?threshold_km=50&hours=1` | Pairs that come within the threshold, with time of closest approach |
| `GET /healthz`, `/readyz` | Liveness (process up) vs readiness (catalog loaded) |
| `GET /metrics` | Prometheus metrics: requests, latency histogram, catalog size and age |

If CelesTrak is unreachable the API keeps the last good catalog (or a bundled synthetic one), so a dependency
outage degrades the service instead of taking it down. `FAULT_ERROR_RATE` and `FAULT_LATENCY_MS` inject failures
for the canary and game-day phases.

## Security choices (phase 1)

| Control | How |
|---|---|
| No long-lived keys | Workstation uses IAM Identity Center (SSO); CI uses GitHub OIDC pinned to `main` of this repo |
| Least privilege for CI | The CI role can push to one ECR repository, nothing else |
| Cluster access | EKS access entries (no aws-auth ConfigMap); API endpoint limited to one IP |
| Node hardening | IMDSv2 only, hop limit 1 (pods can't read node credentials), encrypted gp3 volumes, SSM instead of SSH |
| Workload hardening | Non-root UID, read-only root filesystem, all capabilities dropped, seccomp RuntimeDefault, Pod Security "restricted" on the namespace |
| Audit | EKS control-plane audit logs and VPC flow logs to CloudWatch; Kubernetes secrets envelope-encrypted with KMS |
| Supply chain | Immutable image tags, ECR scan on push, Trivy gate on fixable HIGH/CRITICAL, Checkov on Terraform/K8s/Dockerfile/workflows |

## Results

_Filled in as each phase is completed._

### Phase 1 (run 2026-12-19)
| Check | Result |
|---|---|
| Terraform | bootstrap: 9 resources (reused the account's existing GitHub OIDC provider) · platform: 91 resources, applied in 15 min 26 s |
| Cluster | EKS 1.37, 2 × t3.medium system nodes Ready, 2 Karpenter 1.15.5 controllers Running |
| Karpenter | 2 pending pods → Spot node launched and app ready in **58 s** from zero app nodes |
| Scale-out | 2 → 10 replicas: 2 more Spot nodes, all 10 running in **85 s** |
| Consolidation | 10 → 2 replicas: Karpenter drained and deleted the spare nodes, app nodes 3 → 1 within **~2 min**, PDB kept the app serving |
| CI | ruff + 10 pytest tests passed, Trivy found no fixable HIGH/CRITICAL, image pushed to ECR as `orbitwatch:c7a17d04e11b` via OIDC (no stored keys) |
| App | Live CelesTrak catalog (11 objects); ISS at 51.0° N, **419.7 km**; `/conjunctions` found 12 close approaches within 200 km in 3 h |
| Pod security | runs as uid 10001, root filesystem read-only, IMDS token request **times out** (hop limit 1) |

Evidence: [`docs/screenshots/`](docs/screenshots/) (00-bootstrap to 08-scale-out-and-consolidate).

## Run it

See the phase guides in `docs/`. Short version:

```bash
terraform -chdir=terraform/bootstrap init && terraform -chdir=terraform/bootstrap apply
terraform -chdir=terraform/platform init -backend-config="bucket=$(terraform -chdir=terraform/bootstrap output -raw state_bucket)"
terraform -chdir=terraform/platform apply
aws eks update-kubeconfig --name orbitwatch --region us-east-1
kubectl apply -f k8s/karpenter/
bash scripts/p2.sh gitops    # applies one Argo CD Application; Git does the rest
```

From then on nobody runs `kubectl apply` for the app. A push to `app/` is tested, scanned, signed and committed as a
new `image.tag` in `deploy/helm/orbitwatch/values.yaml`; Argo CD syncs it and Argo Rollouts releases it as a canary.
`scripts/p2.sh` lists the other steps (good release, bad release, signature check, UIs).

Teardown: `./scripts/teardown.sh` (removes Karpenter nodes **before** `terraform destroy`, then checks for orphans).

## Issues hit and fixes

| Issue | Cause | Fix |
|---|---|---|
| First CI run failed Checkov `CKV_AWS_394` | `aws_availability_zones` returned "first 3 available AZs", a set that can change when AWS adds a zone and would make Terraform re-plan the subnets | Pinned the AZs by name in `var.availability_zones` (validated to exactly 3) and removed the data source |
| First `app-ci` run could not start the build job: `Unable to resolve action aquasecurity/trivy-action@0.28.0` | After the March 2026 supply-chain compromise of trivy-action tags, the old un-prefixed tags were removed | Pinned `trivy-action` to the full commit SHA of `v0.36.0`, so a moved or deleted tag can never change what CI runs |
| Platform plan failed: `could not login to OCI registry "public.ecr.aws"`, `The stub received bad data` | The Helm provider logged in to ECR Public and tried to save the token in Windows Credential Manager, which rejected it as too long | Removed the login; the Karpenter chart is public and is pulled anonymously |
| A manually started `app-ci` run would pass without pushing an image | The AWS login and push steps only ran on `push` events, so `workflow_dispatch` skipped them | The steps now run for any event except `pull_request`, still only on `main` |
| Karpenter launched `m1.medium` Spot nodes during scale-out | The NodePool allowed any generation in the t/m/c families, so the cheapest Spot offer was a 2006-era Xen instance | Added `instance-generation > 2` to the NodePool, so only current Nitro-based types are used |
| Teardown hung for 30 min deleting the EC2NodeClass | Karpenter 1.15 lists its instance profiles under the `karpenter/` IAM path to clean them up, and the v20 module policy has no `iam:ListInstanceProfiles` (AccessDenied every minute in the controller logs) | Found it in the Karpenter logs; deleted the one instance profile by hand, released the finalizer, finished the destroy (91 destroyed, no orphaned instances). Added the permission, scoped to `instance-profile/karpenter/*`, to the controller policy |

## Cost

About $8–12 per day while the cluster is up (EKS control plane $0.10/h, NAT gateway, two t3.medium system nodes,
Spot app nodes). Torn down between sessions.
