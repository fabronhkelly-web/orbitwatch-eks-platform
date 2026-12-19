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
| 1. Foundation | Terraform remote state (S3 native locking), VPC, EKS with KMS-encrypted secrets and audit logs, Karpenter on Spot, ECR, app CI with Trivy, GitHub OIDC | 🔨 In progress |
| 2. Secure delivery | Helm chart, Argo CD GitOps, Argo Rollouts canary with automatic rollback, image signing | ⏳ Planned |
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

### Phase 1
| Check | Result |
|---|---|
| Terraform | bootstrap: _ resources · platform: _ resources |
| Cluster | EKS _ , _ system nodes Ready |
| Karpenter | Pending pods → Spot node launched in _ s; consolidated back after scale-down |
| CI | Tests _ passed, Trivy _ HIGH/CRITICAL, image pushed with SHA tag |
| App | `/conjunctions` returned _ close approaches from _ satellites |

## Run it

See the phase guides in `docs/`. Short version:

```bash
terraform -chdir=terraform/bootstrap init && terraform -chdir=terraform/bootstrap apply
terraform -chdir=terraform/platform init -backend-config="bucket=$(terraform -chdir=terraform/bootstrap output -raw state_bucket)"
terraform -chdir=terraform/platform apply
aws eks update-kubeconfig --name orbitwatch --region us-east-1
kubectl apply -f k8s/karpenter/
./scripts/deploy-app.sh
```

Teardown: `./scripts/teardown.sh` (removes Karpenter nodes **before** `terraform destroy`, then checks for orphans).

## Issues hit and fixes

| Issue | Cause | Fix |
|---|---|---|
| First CI run failed Checkov `CKV_AWS_394` | `aws_availability_zones` returned "first 3 available AZs", a set that can change when AWS adds a zone and would make Terraform re-plan the subnets | Pinned the AZs by name in `var.availability_zones` (validated to exactly 3) and removed the data source |
| First `app-ci` run could not start the build job: `Unable to resolve action aquasecurity/trivy-action@0.28.0` | After the March 2026 supply-chain compromise of trivy-action tags, the old un-prefixed tags were removed | Pinned `trivy-action` to the full commit SHA of `v0.36.0`, so a moved or deleted tag can never change what CI runs |

## Cost

About $8–12 per day while the cluster is up (EKS control plane $0.10/h, NAT gateway, two t3.medium system nodes,
Spot app nodes). Torn down between sessions.
