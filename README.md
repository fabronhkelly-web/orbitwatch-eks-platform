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

## Project summary

Seven phases, each built, broken on purpose, measured and torn down; the numbers below are from those runs.

| Area | What was built | Headline result |
|---|---|---|
| Platform | Terraform with remote state in three stacks (bootstrap, data, platform), VPC, EKS 1.37 with KMS and audit logs, Karpenter on Spot | 162 platform resources in about 17 min; Spot app nodes at **53–57% below on-demand**; 2 → 10 replicas in 85 s |
| Delivery | Argo CD GitOps, Argo Rollouts canary on the load balancer's weights, signed images, Kyverno admission, NetworkPolicies, TLS | Bad releases **rolled back automatically in 138–174 s**, never past 20% of traffic; unsigned, `:latest` and unlimited pods refused |
| Observability | Prometheus, Grafana, Loki, SLOs with multi-window burn-rate alerts, one runbook per alert ([runbooks](docs/runbooks/README.md)) | A slow release paged in 611 s and a real refresh failure paged and resolved by itself |
| Game day | Five injected failures with hypotheses, TTD/TTM/TTR and blameless [postmortems](docs/postmortems/README.md) | TTD 31–886 s; 10 failed requests from outside across all five (the Spot interruption); one security finding fixed |
| ML serving | IsolationForest with MLflow, a quality gate, keyless-signed model manifests the scorer verifies, a canary on the model's own metrics, drift alerts ([model card](docs/model-card.md), [threat model](#threat-model)) | Recall 80.5% at a 1.03% false-positive rate; a broken model refused by the gate and, forced through, aborted by the canary in 136 s; tampered models refused in 18–22 s |
| Backup and DR | Velero with kopia, S3 Object Lock (governance, 7 days), replica in us-west-2, CloudTrail data events ([DR plan and results](docs/dr/README.md)) | Namespace deleted → serving again in **5m21s** (target 15 min, RPO 32 s); full region rebuild **43m25s** against a 30 min target (an 18-minute restore stall, fixed; about 25 min without it); the cluster's backup role refused 5 of 5 tampering attempts |
| Cost | OpenCost, a Cost dashboard, VPA recommendations applied through a pull request ([cost report](docs/cost-report.md)) | Idle floor **$0.36/h**; app requests −38% CPU, −22% memory; **about $30 for all seven phases**, $16 of it the domain |

Every number has its evidence in [`docs/screenshots/`](docs/screenshots/) and the run logs behind them; every surprise is in [Issues hit and fixes](#issues-hit-and-fixes).

## Roadmap

| Phase | What it adds | Status |
|---|---|---|
| 1. Foundation | Terraform remote state (S3 native locking), VPC, EKS with KMS-encrypted secrets and audit logs, Karpenter on Spot, ECR, app CI with Trivy, GitHub OIDC | ✅ Done |
| 2. Secure delivery | Helm chart, Argo CD GitOps, Argo Rollouts canary with automatic rollback, image signing | ✅ Done |
| 3. Edge and secrets | Route 53 + ACM (HTTPS), AWS Load Balancer Controller, ExternalDNS, External Secrets + Secrets Manager, Kyverno policies, NetworkPolicies | ✅ Done |
| 4. Observability | Prometheus, Grafana, Loki, SLOs and burn-rate alerts. Also one CronJob that downloads the orbit data every 2 hours and caches it for all pods | ✅ Done |
| 5. Game day | Five injected failures with written hypotheses, measured TTD/TTM/TTR, blameless postmortems, an incident timeline built from evidence, and a security finding fixed | ✅ Done |
| 6. ML serving | Orbit-anomaly model (IsolationForest) with MLflow tracking and registry, a quality gate, keyless-signed model manifests the scorer verifies before loading, a canary on the model's own metrics, and drift alerts | ✅ Done |
| 7. DR and cost | Velero backups that a compromised cluster can't delete (Object Lock, a replica in another region, CloudTrail), three timed recovery drills, OpenCost and a cost report with Spot, right-sizing, consolidation and whole-project numbers | ✅ Done |

## Architecture (phases 1 to 4)

```mermaid
flowchart LR
  dev[git push main] --> gha[GitHub Actions<br/>ruff, pytest, Trivy]
  gha -- "push + cosign sign<br/>(OIDC, no keys)" --> ecr[(ECR<br/>immutable tags)]
  gha -- "commit new image.tag" --> git[(Git main<br/>deploy/)]
  user((User)) -- "HTTPS, TLS 1.2/1.3" --> alb[Application Load Balancer<br/>ACM certificate]
  user -. "app.orbitwatch-fk.com" .-> r53[(Route 53)]
  sm[(Secrets Manager<br/>KMS key)]
  subgraph vpc[VPC, 3 AZs]
    alb
    subgraph eks[EKS]
      subgraph sys[system node group]
        argocd[Argo CD]
        rollouts[Argo Rollouts]
        prom[Prometheus<br/>Alertmanager]
        graf[Grafana]
        loki[Loki]
        karp[Karpenter]
        lbc[Load Balancer Controller]
        edns[ExternalDNS]
        eso[External Secrets]
        kyv[Kyverno]
      end
      subgraph apps["app nodes, Spot first (NetworkPolicy: default deny)"]
        stable[stable pods]
        canary[canary pods]
        load[load generator]
        cron[TLE refresh job<br/>every 2 hours]
      end
    end
    nat[NAT gateway]
  end
  git -- "polled every 60 s" --> argocd
  argocd -- sync --> rollouts
  alb -- "80% → 50% → 0%" --> stable
  alb -- "20% → 50% → 100%<br/>or abort to 0%" --> canary
  rollouts -- sets weights --> alb
  rollouts -- "canary success rate ≥ 95%?" --> prom
  prom -- scrape --> stable & canary
  load --> stable & canary
  lbc -- manages --> alb
  edns -- writes records --> r53
  sm -- "read every minute" --> eso
  eso -- "key as a mounted file" --> stable & canary
  ecr --> kyv
  kyv -- "admits signed images only" --> apps
  karp -- launches --> apps
  cron -- "one download" --> nat --> celestrak[(CelesTrak)]
  cron -- writes --> cm[(ConfigMap<br/>orbit data)]
  cm -- mounted file --> stable & canary
  stable & canary -- "JSON logs (Alloy on each node)" --> loki
  prom & loki --> graf
  alb -- "owner's IP only" --> graf
  prom -- "burn-rate alerts" --> sns[SNS] --> mail[on-call e-mail]
```

## The app

| Endpoint | Purpose |
|---|---|
| `GET /satellites` | Catalog (CelesTrak "stations" group, from the cache) |
| `GET /satellites/{norad_id}/position?at=ISO-8601` | Latitude, longitude and altitude, computed with SGP4 (Skyfield) |
| `GET /conjunctions?threshold_km=50&hours=1` | Pairs that come within the threshold, with time of closest approach |
| `GET /healthz`, `/readyz` | Liveness (process up) vs readiness (catalog loaded) |
| `GET /metrics` | Prometheus metrics: requests, latency histogram, catalog size and age. Inside the cluster only; the load balancer answers 404 |
| `POST /admin/refresh` | Reads the cached catalog file again. Needs the admin key in `X-API-Key` |

The API never contacts CelesTrak. One CronJob downloads the orbit data every 2 hours, checks every line's checksum and
writes it to a ConfigMap that all pods mount. If CelesTrak is down or refuses us, the last good data stays in place and
its age is visible in `/readyz`, the metrics and an alert. `FAULT_ERROR_RATE` and `FAULT_LATENCY_MS` inject failures
for the canary and game-day phases.

## Security choices

| Control | How |
|---|---|
| No long-lived keys | Workstation uses IAM Identity Center (SSO); CI uses GitHub OIDC pinned to `main` of this repo |
| Least privilege for CI | The CI role can push to one ECR repository. While the platform is up it may also push the two ML images and, for a model release, read models and write one kind of object: the signature next to a manifest |
| Cluster access | EKS access entries (no aws-auth ConfigMap); API endpoint limited to one IP |
| Node hardening | IMDSv2 only, hop limit 1 (pods can't read node credentials), encrypted gp3 volumes, SSM instead of SSH |
| Workload hardening | Non-root UID, read-only root filesystem, all capabilities dropped, seccomp RuntimeDefault, Pod Security "restricted" on the namespace |
| Audit | EKS control-plane audit logs and VPC flow logs to CloudWatch; Kubernetes secrets envelope-encrypted with KMS |
| Signed releases | cosign keyless: the signature is tied to this repository's `app-ci` workflow on `main` (`ml-ci` for the ML images), so there is no signing key to store or leak. Signed by digest. Kyverno checks each image against its own workflow |
| Model supply chain | Models are skops files, never pickles. Every release is a SHA-256 manifest of the model's files, signed keyless by `model-release.yml` on `main` and pinned by hash in Git. The scorer verifies pin, signature, version and digests before it loads anything ([threat model](#threat-model)) |
| Admission control | Kyverno refuses any pod in the app's namespace that isn't signed by that workflow, comes from another registry, uses `:latest`, or has no requests and limits. It fails closed, and only for that namespace, so a Kyverno outage can't block system pods |
| TLS | ACM certificate, TLS 1.2 and 1.3 only, HTTP redirected to HTTPS |
| Secrets | The admin key lives in Secrets Manager under its own KMS key. Terraform creates it with write-only arguments, so it isn't in the state file. Pods get it as a read-only file, never an environment variable, and it is never logged |
| Least privilege for add-ons | EKS Pod Identity, one role per add-on: ExternalDNS can change only this hosted zone, External Secrets can read only `orbitwatch/*` |
| Network policy | Default deny for incoming traffic. Only the load balancer's subnets, the load generator and Prometheus can reach the app. Outgoing traffic is still open |
| Monitoring access | Grafana needs a login (password from Secrets Manager, no anonymous access or sign-up) and answers one IP address only. Alertmanager's role can publish to one SNS topic. Grafana and Alloy can't read Kubernetes Secrets, which their charts allow by default |
| Supply chain | Immutable image tags, every GitHub Action pinned by commit SHA, ECR scan on push, Trivy gate on fixable HIGH/CRITICAL, Checkov on Terraform/K8s/Dockerfile/workflows |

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

Evidence: [`docs/screenshots/`](docs/screenshots/), 00-bootstrap to 09-teardown.

### Phase 2 (run 2026-12-19)
| Check | Result |
|---|---|
| Platform | 94 resources in 15 min 27 s, now with Argo CD 3.6.6, Argo Rollouts 1.11.0 and Prometheus 3.17.0 on the same two t3.medium system nodes |
| GitOps | One Argo CD Application applied; app Synced and Healthy in **65 s**, including new Spot nodes |
| Good release (2.0.0 → 2.0.1) | `git push` to 100% of traffic in **401 s** with no `kubectl`: 110 s for CI, signing and the Git bump, 28 s until Argo CD synced, 263 s of canary |
| Canary analysis | 2 runs (at 20% and 50%), 6 of 6 measurements at 100% success |
| Bad release (30% injected errors) | **Rolled back automatically 174 s after the push**, 98 s after the canary started. The analysis measured 75.0% and 76.4% success against a 95% minimum |
| Impact of the bad release | It never got past one canary pod. The stable version answered 100% of its requests, with never fewer than 4 ready pods |
| Image signing | `cosign verify` passes for the running image; the same image re-pushed unsigned is refused (`no signatures found`) |
| CI | 11 pytest tests, Trivy and Checkov pass (Checkov: 302 checks passed, 0 failed, 11 justified skips) |
| Teardown | 94 resources destroyed. A check afterwards found no NAT gateways, Elastic IPs, volumes, load balancers, network interfaces or log groups left |

In phase 2 the canary shared traffic by pod count, so "20%" was one pod out of five. Phase 3 moves the split to the
load balancer.

| Evidence | Shows |
|---|---|
| [10-addons-running](docs/screenshots/10-addons-running.png) | Argo CD, Argo Rollouts and Prometheus pods and chart versions |
| [11-rollouts-dashboard](docs/screenshots/11-rollouts-dashboard.png) | All canary steps done, and the rolled-back revision with no pods |
| [12-canary-progressing](docs/screenshots/12-canary-progressing.png) | Push, CI, Git bump, then the canary timeline to 100% |
| [13-canary-success](docs/screenshots/13-canary-success.png) | Both analysis runs successful, release 2.0.1 live |
| [14-bad-release-auto-rollback](docs/screenshots/14-bad-release-auto-rollback.png) | Failed analysis, abort and rollback |
| [15-cosign-verify](docs/screenshots/15-cosign-verify.png) | Signed image accepted, unsigned image refused |
| [16-ci-sign-and-bump](docs/screenshots/16-ci-sign-and-bump.png) | The CI run that built, signed and released 2.0.1 |
| [17-argocd-app-tree](docs/screenshots/17-argocd-app-tree.png) | Everything Argo CD manages, Synced and Healthy |
| [18-teardown](docs/screenshots/18-teardown.png) | 94 resources destroyed, no orphaned instances |

### Phase 3 (run 2026-12-19)
| Check | Result |
|---|---|
| Platform | 126 resources in 16 min 24 s. The AWS Load Balancer Controller, ExternalDNS, External Secrets and Kyverno fit on the same two t3.medium system nodes |
| GitOps | Policies first, then the app: Synced and Healthy in **107 s**, including the load balancer |
| HTTPS | `https://app.orbitwatch-fk.com` with an Amazon-issued certificate and TLS 1.3. HTTP returns a 301, TLS 1.1 is refused. ExternalDNS created the DNS records |
| Good release (2.0.2 → 2.0.3) | The load balancer moved traffic 20% → 50% → 100%. Measured from outside: 18.5% at the 20% step and 48.2% at the 50% step. **0 of 9,174 requests failed**, with never fewer than 4 ready pods. `git push` to 100% took 538 s, of which the canary was 344 s |
| Bad release (30% injected errors) | **Rolled back automatically**: traffic was off the canary 138 s after the push and the rollback finished at 169 s. The analysis measured 72.4% and 76.9% success against a 95% minimum |
| Impact of the bad release | It never got more than 20% of traffic. 79 of 4,201 requests (1.9%) got the injected error; the stable version answered 100% of its own |
| Secret rotation | A new key in Secrets Manager was live in every pod after **62 s** and **106 s** (two runs), with no restarts. Old key 401, new key 200, and neither key appears in the app's logs |
| Admission control | Refused: an unsigned copy of our own image, `busybox`, a `:latest` tag and a pod without limits. The signed image is admitted |
| Network policy | A pod in another namespace times out on both the Service and the pod IP. The load generator and Prometheus get through |
| CI | 18 pytest tests and 33 Kyverno policy tests pass. Checkov: 344 checks passed, 0 failed, 13 justified skips |
| Teardown | Took two runs, because uninstalling Kyverno blocked the first (see [Issues](#issues-hit-and-fixes)); the second destroyed the last 50 resources. A check afterwards found no load balancers, target groups, NAT gateways, Elastic IPs, volumes, network interfaces, secrets or log groups left, and only the NS and SOA records in the hosted zone |

The app was using its bundled 3-satellite sample in several of these runs, because CelesTrak was limiting downloads.
The sample shows in some of the screenshots; the cause and the planned fix are in [Issues](#issues-hit-and-fixes).

| Evidence | Shows |
|---|---|
| [19-addons-edge-running](docs/screenshots/19-addons-edge-running.png) | The new add-ons running, each with AWS access through Pod Identity |
| [20-https-browser](docs/screenshots/20-https-browser.png) | Release 2.0.3 in a browser at its public address |
| [21-https-curl-tls](docs/screenshots/21-https-curl-tls.png) | DNS records, redirect, certificate, TLS 1.3 accepted and TLS 1.1 refused |
| [22-canary-alb-weights](docs/screenshots/22-canary-alb-weights.png) | Load balancer weights during the canary, and the traffic share measured from outside |
| [23-secret-rotation](docs/screenshots/23-secret-rotation.png) | Key rotated in AWS and picked up by the same pods |
| [24-kyverno-denies-unsigned](docs/screenshots/24-kyverno-denies-unsigned.png) | Four pods refused and the signed one admitted (output condensed) |
| [25-networkpolicy-blocked](docs/screenshots/25-networkpolicy-blocked.png) | Another namespace blocked, allowed callers getting through |
| [26-teardown](docs/screenshots/26-teardown.png) | The final destroy run and empty leftovers lists |

### Phase 4 (run 2026-12-19 and 20)
| Check | Result |
|---|---|
| Platform | 137 resources in 16 min 15 s, on three t3.medium system nodes instead of two. No PersistentVolumes |
| GitOps | Policies, app and monitoring are three Argo CD Applications. The app was Synced and Healthy in **86 s** |
| Orbit data cache | One download by the refresh job served all 4 pods with the 11 live satellites. 0 of 1,141 API log lines mention CelesTrak, and a second run found fresh data and didn't contact it |
| Metrics and rules | 15 recording rules and 9 alerts loaded, and every dashboard panel returns data |
| Logs | JSON logs from every pod are searchable in Loki: 1,276 app lines in 5 minutes |
| Grafana access | 401 without a login. From another IP address Grafana answers 404, while the app on the same load balancer answers 200 |
| CI | 34 pytest tests, the alert-rule unit tests and 33 Kyverno policy tests pass. Checkov: 550 checks passed, 0 failed, 20 justified skips |
| Teardown | One run: Kyverno and its webhooks removed first without a hang, then 136 resources destroyed (the 137th, Kyverno's Helm release, was already gone). A check afterwards found no load balancers, target groups, NAT gateways, Elastic IPs, volumes, network interfaces, secrets, SNS topics or log groups left, and only the NS and SOA records in the hosted zone |

**Alert test.** A release that adds 800 ms to every request went out through Git, the same way as any other release. The
canary let it through, because its analysis only checks for errors, so catching it was up to the latency SLO.

| Step | Time |
|---|---|
| Push → canary starts | 88 s |
| Push → slow version has 100% of traffic | 450 s |
| Push → FastBurn alert firing | **611 s** (523 s after the canary started) |
| Alert firing → accepted by SNS | **10 s** |
| Revert pushed → good version has 100% of traffic | **69 s** (with `promote --full`, which skips the canary steps) |
| Revert pushed → FastBurn resolved | **349 s** |
| Revert pushed → resolved notice accepted by SNS | **374 s** |

Two things to know when reading these numbers:

- **The latency budget is skewed.** The slow release stayed live about 35 minutes longer than the test needed. The alert
  had gone out on time, but the test script didn't recognise Alertmanager's log line and kept waiting. The script is fixed;
  the full test has not been run again since. On a cluster with about an hour of history, that pushed the latency budget to
  about −7,100%. It recovers as good traffic adds up: −650% in the screenshot taken the next morning.
- **Detection was faster than it would normally be.** The cluster had only about 10 minutes of good traffic before the
  fault, so the 1-hour window filled quickly. With a full hour of history the same fault takes a few minutes longer to page.

The next morning the alerts caught a real problem: the 07:00 orbit data refresh timed out. The app kept serving the last
good data, the 09:00 run succeeded, and the alert resolved by itself with no human action. The cause is still open (see
[Issues](#issues-hit-and-fixes)).

| Evidence | Shows |
|---|---|
| [27-catalog-cache](docs/screenshots/27-catalog-cache.png) | One download for the whole cluster, and all 4 pods serving the cached data |
| [28-grafana-service-dashboard](docs/screenshots/28-grafana-service-dashboard.png) | Service health over 12 hours, with the slow release between 23:00 and midnight |
| [29-grafana-slo-dashboard](docs/screenshots/29-grafana-slo-dashboard.png) | Burn rates and error budgets. The latency budget is the skewed value explained above |
| [30-loki-logs](docs/screenshots/30-loki-logs.png) | The app's JSON logs in Grafana |
| [31-alert-firing](docs/screenshots/31-alert-firing.png) | Alerts firing for the real 07:00 refresh failure, not for the alert test |
| [32-alert-email](docs/screenshots/32-alert-email.png) | The same real incident, not the alert test: the FIRING e-mail for `OrbitWatchTleRefreshFailed`, started 14:10:07 UTC (07:10 local), with its runbook link |
| [33-alert-resolved](docs/screenshots/33-alert-resolved.png) | The RESOLVED e-mail for that incident at 16:00:37 UTC (09:00 local). It cleared by itself when the 09:00 run succeeded, with no human action |
| [34-teardown](docs/screenshots/34-teardown.png) | 136 resources destroyed in one run, and every phase 3 and phase 4 leftovers list empty |

### Phase 5: game day (run 2026-12-20)
First the real incident from phase 4 was closed: its [postmortem](docs/postmortems/2026-12-20-tle-refresh-timeout.md)
and action items (90 s limit, a schedule off the hour, a log line that names the failed call) shipped through CI and the
canary. Then five planned failures on the running platform, one at a time from steady state, each with its hypothesis
written down first. Every fault went in through Git (or Terraform, for the Spot interruption) and out the same way,
except the deliberate kubectl actions of scenario 5. The [game day page](docs/gameday/README.md) has the rules and
hypotheses; each scenario has a [postmortem](docs/postmortems/README.md).

| # | Fault | TTD | TTM | TTR | Fewest ready pods | Failed requests from outside | Hypothesis |
|---|---|---|---|---|---|---|---|
| [1](docs/postmortems/2026-12-20-gd1-slow-release.md) | Release 800 ms slower | **886 s** (target 600 s) | 1,051 s | 1,324 s | 4 of 4 | 0 of 10,233 | Partly wrong |
| [2](docs/postmortems/2026-12-20-gd2-spot-interruption.md) | Spot interruption (AWS FIS) | 31 s | 70 s | 210 s | **2 of 4** | **10 of 3,107** (6 × 502, 4 no answer) | Wrong |
| [3](docs/postmortems/2026-12-20-gd3-az-loss.md) | Loss of one Availability Zone | none needed | 82 s | about 26 min, by hand | 3 of 4 | 0 of 20,312 | Right for users, one surprise |
| [4](docs/postmortems/2026-12-20-gd4-celestrak-unreachable.md) | CelesTrak unreachable | 592 s | 751 s | 1,132 s | 4 of 4 | 0 of 16,352 | Right, one surprise |
| [5](docs/postmortems/2026-12-20-gd5-unauthorised-change.md) | Admin goes around the pipeline | 33 s | 248 s | 628 s | 3 of 4 | 0 of 9,752 | Right, with a finding |

TTD, TTM and TTR count from the moment the fault took effect. What the misses were:

- **GD1:** the page came 886 s after the slow canary started, not within 600 s. That target came from phase 4, on a cluster
  with 10 minutes of history. With a full hour of good traffic, FastBurn can't fire sooner than about 10.6 minutes even
  for a release that is slow on every request, and the canary passed the release twice because it only checks errors.
- **GD2:** all four app pods were on the one Spot node that was interrupted. The disruption budget moves one pod at a
  time, and two moves fit in the 2-minute warning. The other two were killed at shutdown: 2 of 4 pods ready, and 10
  requests failed at the load balancer (CloudWatch: 10 5xx, all target connection errors). The app's own SLO didn't see
  them.
- **GD3:** users saw nothing, but a system node stayed at its 17-pod limit after the zone came back, and the only alert
  (`info`) e-mails nobody. Three system pods were restarted by hand. Prometheus keeps its data in `emptyDir` and wasn't
  in the lost zone; it would have lost all history if it had been.
- **GD4:** the job failed in 10 s with `stage=celestrak`, and the alert e-mailed as designed. But Argo CD rated the CronJob
  Degraded after its failed run, so the revert's sync didn't finish on its own. A run by hand cleared it; that is now in the
  runbook.
- **GD5:** both deploys were refused, `OrbitWatchPolicyDenied` fired in 33 s and the audit log named the role, IP and
  action. But a shell in an app pod could read the admin key. The key was rotated without a restart, and a new policy,
  `restrict-pod-exec`, now refuses `exec` in app pods except for a break-glass group. Re-tested: the admin is refused.

| Check | Result |
|---|---|
| Platform | Plan 140 to add, 0 to change, 0 to destroy; applied in 17 min 12 s. The app was Synced and Healthy in 80 s |
| Orbit data refresh | Runs at 17 minutes past every second hour; a failure logs the stage, host, seconds and exception in one line |
| Incident timelines | `scripts/timeline.sh` merged Prometheus alert history, Alertmanager's log, Kubernetes events, Argo Rollouts, Karpenter and the job's logs: 53 to 325 rows per scenario, account ID masked |
| CI | 38 app tests, 6 timeline tests, the alert-rule tests (with the new `OrbitWatchPolicyDenied`) and 33 Kyverno policy tests pass. Checkov: 0 failed. ShellCheck and actionlint clean |
| FIS | One experiment, one instance, a 2-minute warning, about 20 cents. Its IAM role can only send interruptions to instances tagged `karpenter.sh/nodepool=apps`, and only FIS in this account can use it. The template is destroyed at teardown |
| Teardown | The first run stopped at `terraform destroy` with all but 4 of the 140 resources gone: two network interfaces left by the VPC CNI blocked two private subnets and the node security group (see [Issues](#issues-hit-and-fixes)). After deleting them, and making the teardown skip its kubectl steps once the cluster is gone, a rerun destroyed the last 4. A check afterwards: empty Terraform state, and no VPC, subnets, NAT gateways, Elastic IPs, load balancers, target groups, volumes, network interfaces, instances, FIS templates or experiments, log groups, SNS topics or secrets left. The hosted zone holds only its NS and SOA records; the bootstrap stack stays |

| Evidence | Shows |
|---|---|
| [36-gd1-slow-release](docs/screenshots/36-gd1-slow-release.png) | The slow release, the page after 886 s, the revert and the times |
| [37-gd2-spot-interruption](docs/screenshots/37-gd2-spot-interruption.png) | All four pods on one Spot node, the FIS warning, the replacement, and the failed requests |
| [38-gd3-az-loss](docs/screenshots/38-gd3-az-loss.png) | us-east-1b drained, the app moved in 82 s with 0 of 20,312 failed, and `KubeletTooManyPods` still firing |
| [39-gd4-dependency-outage](docs/screenshots/39-gd4-dependency-outage.png) | The block, the one-line failure log, the alert after 592 s, the app serving its cache, and the revert that didn't sync |
| [40-gd5-kyverno-denied-alert](docs/screenshots/40-gd5-kyverno-denied-alert.png) | Both deploys refused, the alert after 33 s, and the shell that read the key |
| [41-gd5-audit-log-query](docs/screenshots/41-gd5-audit-log-query.png) | CloudWatch Logs Insights over the EKS audit log: who, what, when, from where (masked) |
| [35-gameday-plan](docs/screenshots/35-gameday-plan.png) | The game day results table |
| [42-timeline](docs/screenshots/42-timeline.png) | The timeline `scripts/timeline.sh` built for scenario 5 |
| [43-postmortem](docs/screenshots/43-postmortem.png) | The scenario 5 postmortem |
| [44-teardown](docs/screenshots/44-teardown.png) | The end of the teardown rerun: the phase 5 leftovers lists (FIS role, network interfaces, log groups) empty, and no fault left in Git |

The screenshots are taken from the runner's logs and timelines.

### Phase 6: ML serving (run 2026-12-20)
An orbit-anomaly model scores each satellite's latest element set, and the API shows the score next to its position. The
point of the phase is everything around the model: tracking, a gate, a signed supply chain, a canary that judges the
model and not just the server, and alerts when the data moves. [Model card](docs/model-card.md) ·
[runbooks](docs/runbooks/README.md) · runner: `scripts/p6.sh`.

**The model.** An IsolationForest (scikit-learn, 300 trees) on two features: how far an object's mean motion and
inclination are from the median of the other objects of its own launch. The threshold flags the 1% most unusual
objects of the training sample. On the orbit values alone the model was useless (recall 1.1% at a 1.1% false-positive
rate: other satellites fly at every inclination); relative to its launch siblings it works. It is evaluated on synthetic
manoeuvres: every 5th catalog object is held out and gets a shifted copy (mean motion 3-10%, or inclination 3-15
degrees). There are no labelled manoeuvres in public data, so this is outlier scoring, not a proven manoeuvre detector.

```mermaid
flowchart LR
  ct[CelesTrak active group<br/>once a day] --> dj[data CronJob] --> s3d[(S3 data/)]
  s3d --> tj[training Job on Spot] --> mf[MLflow<br/>runs + registry] --> s3m[(S3 mlflow/<br/>model, manifest)]
  tj --> gate{quality gate}
  gate -- passed --> req[promote: commit<br/>release request]
  req --> mr[model-release.yml<br/>check digests + gate<br/>cosign sign-blob] --> pin[commit: pin version,<br/>path, manifest SHA-256]
  pin --> argo[Argo CD] --> ro[Rollout canary<br/>33% / 66%, analysis]
  ro --> sc[scorer: verify pin,<br/>signature, digests,<br/>then load] --> api[API: anomaly field,<br/>150 ms timeout]
  s3m --> sc
```

| Model 1 (released) | Value |
|---|---|
| Training data | 16,949 objects from CelesTrak's `active` group; 13,539 trained on, 3,410 held out |
| Recall (shifted copies flagged) | **80.5%**: inclination 94.3%, mean motion 66.6% (small shifts 40%, large 92%) |
| False-positive rate (untouched held-out objects flagged) | **1.03%** |
| Precision, if 5% of objects were anomalous | **0.80** |
| Flagged share of the catalog | **1.01%** (live traffic, 15 minutes: 0.9-1.6%) |
| Training time | 24 s from `kubectl create job` to a registered version, on a Spot node already running (99 s for a later run that waited for a new one) |
| Release | 131 s from the release request to model 1 serving on 3 of 3 pods (signature, pin commit, sync) |
| Scoring latency, live | p99 95 ms per lookup (SLO 200 ms); the API waits at most 150 ms and serves the position without a score after that |
| The API | 0 5xx in 23,296 requests over the two hours of drills; 1 lookup error in the last hour |

| Drill | What happened | Detected / stopped |
|---|---|---|
| `bad-model`: columns shuffled before training | The gate refused it: false-positive rate **13.05%** (limit 2%, champion 1.03% + 0.5). Its recall, 87.7%, looked better than the good model's | Refused at training |
| `bad-model`, forced past the gate (override with a reason, in Git) | The canary on 1 of 3 pods flagged **10.9 points** more objects than the stable model (limit 5). `flagged-share-delta` failed twice and aborted the rollout; errors (0) and p99 (90 ms) passed. A revert in Git put model 1 back on all pods in 15 s | Aborted **136 s** after the pin |
| `tamper` A: payload appended to the model file in S3 | A new scorer pod refused it (`digest`); the other two kept the verified model. Restored from S3's versions | Refused in **18 s**, page at **90 s**, healed 28 s after the restore |
| `tamper` B: changed model and a manifest rewritten to match | Refused for `pin` (Git's hash) and `signature` (`Bundle message digest mismatch`) | Refused in **22 s**, page at **105 s**, healed in 61 s |
| `drift`: 3,000 real objects replayed with inclination +25 degrees | Inclination PSI 0.037 → 1.79. `OrbitWatchModelDrift` fired for `inclination` and `d_inclination_launch`; `OrbitWatchAnomalyRateSpike` too, since the model flagged 95% of them | Alert at **372 s** (5 of those minutes are its `for:`), resolved 910 s after the replay stopped |
| MLflow restart (not planned) | MLflow's SQLite database is on an emptyDir, so the registry was empty. `scripts/mlflow-restore.sh` registered version 1 again from its manifest in S3 and set the champion alias to the version Git pins | Restored in about 90 s; serving was never affected |

**Thresholds**, with the reasons in the code ([gate](ml/orbitwatch_ml/gate.py), [canary](deploy/helm/orbitwatch-anomaly/values.yaml),
[alerts](deploy/helm/monitoring/values.yaml)):

| Check | Limit | Why |
|---|---|---|
| Gate: recall | ≥ 0.70 | Ten points under what the model does; below it, mean-motion detection has collapsed |
| Gate: false-positive rate | ≤ 0.02 | Twice the 1% the threshold is built for. The broken model scores 13% |
| Gate: vs. the champion | recall ≥ champion - 0.03, FPR ≤ champion + 0.005 | About 3 times the seed's noise. The champion is evaluated again on the same objects; if it can't be, the gate refuses |
| Canary: flagged share | within 5 points of the stable version, on ≥ 100 scored objects each | Noise is about 1 point on 200 objects. Too few objects is "inconclusive", never a pass |
| Canary: errors, latency | ≤ 1% 5xx, p99 ≤ 200 ms | The scorer's SLO |
| Drift | PSI > 0.25 on ≥ 300 distinct objects, 5 minutes | The usual "population shifted" line; normal traffic measured 0.006 to 0.12 |
| Rate spike | flagged share 5 points over expected, 10 minutes | A few real manoeuvres move it by a fraction of a point |

#### Threat model
What the model's supply chain defends against, and what proves it:

| Threat | Control | Tested by |
|---|---|---|
| Someone changes the model file in S3 | Its SHA-256 is in the signed manifest; the scorer checks every file before loading | `tamper` A, unit tests |
| Someone changes the model and rewrites the manifest to match | Git pins the manifest's hash, and the manifest must carry a Sigstore signature from `model-release.yml` on `main` | `tamper` B, unit tests |
| A model file that runs code when loaded (pickle RCE) | skops with an allowlist of types; pickle is never loaded; anything outside the list is refused (`untrusted`) | unit tests |
| A signature from another workflow or another repo | The scorer accepts exactly one identity and issuer; the release run self-tests that another workflow's identity is refused | `model-release.yml` self-test |
| A bad model (bug, poisoned data) released on purpose or by mistake | The gate, then the canary's flagged-share check against the stable version | `bad-model` |
| A compromised CI role | It can read models and write only `*/serving/manifest.sigstore.json`; it can't change a model or a manifest, and a bundle it forges fails the identity check | IAM policy in `terraform/platform/ml.tf` |
| A compromised training Job or MLflow | Neither can sign. The Job can only read `data/`; MLflow can write `mlflow/`, which the scorer then refuses. A release needs a commit on `main` | `tamper` (same effect as MLflow writing) |
| Vulnerable dependencies | Hash-locked requirements for Linux (`scripts/ml-lock.sh`), pip-audit on all three locks, Trivy on both images, every Action pinned by SHA | CI |
| Bad data upstream (CelesTrak) | Size and format checks in the data job, PSI drift and rate-spike alerts; the model would flag a bad element set, not rule it out | `drift` |
| Secrets in MLflow | There are none to leak: public orbit data, hyperparameters and metrics only. MLflow is ClusterIP only, its NetworkPolicy admits only the ML jobs, and people reach it with `kubectl port-forward` | `p6.sh ui` |

**Why MLflow runs on SQLite and not RDS.** MLflow's database is SQLite on an emptyDir: no PersistentVolume, no database
to pay for between sessions. That is safe here because the registry is derived data. Every version's model, card,
metrics, gate decision and signed manifest are in S3, versioned, and the scorer never asks MLflow anything: it reads the
artifact Git pins. When MLflow restarts, `scripts/mlflow-restore.sh` registers every version again from the manifests
and points `champion` at the version Git pins (it happened once in this run, and worked). What is lost is run history of
crashed runs and the original run IDs. For a team, the change is `--backend-store-uri` to RDS for PostgreSQL (or Aurora
Serverless v2) with IAM authentication, automated backups and Multi-AZ, plus two MLflow replicas; about $15-30 a month
more, and the restore script becomes a disaster-recovery tool instead of a routine one.

| Check | Result |
|---|---|
| Platform | Plan 170 to add, 0 to change, 0 to destroy (phase 5's 140 plus `ml.tf`); applied in 18 min 11 s |
| Model bucket | KMS key of its own, versioned, public access blocked, TLS only, lifecycle (snapshots 7 days, old model copies 30 days). Four Pod Identities, each limited to its prefixes: MLflow `mlflow/`, training reads `data/`, the data job `data/`, the scorer reads both |
| CelesTrak | The `active` group is downloaded at most once a day with If-Modified-Since (HTTP 200 in 0.9 s); never from a request |
| CI | 67 ML tests, 47 app tests, 45 Kyverno policy tests, 36 alert rules with promtool tests (6 new alerts), pip-audit and Trivy clean, Checkov 0 failed. `ml-ci`, `model-release` and `terraform-ci` green |
| No PersistentVolumes | `kubectl get pvc -A`: none |
| Teardown | One run of `bash scripts/p6.sh down`: the ML Applications first, then the app, then `terraform destroy` of all 170 resources, the versioned model bucket emptied with them. A check afterwards: empty Terraform state, and no VPC, NAT gateway, Elastic IP, load balancer, target group, EBS volume, network interface, instance, EKS cluster, model bucket, ECR repository, KMS alias, log group, secret, SNS topic or FIS template left. Of the CI role's policies only the bootstrap's `ecr-push-orbitwatch` remains; the hosted zone holds only its NS and SOA records; the bootstrap stack stays |

| Evidence | Shows |
|---|---|
| [45-mlflow-runs](docs/screenshots/45-mlflow-runs.png) | MLflow: the training runs with their metrics |
| [46-mlflow-registry](docs/screenshots/46-mlflow-registry.png) | The registry: versions, gate tags and the champion alias |
| [47-quality-gate](docs/screenshots/47-quality-gate.png) | A training Job's log: the gate's decision, line by line |
| [48-model-canary](docs/screenshots/48-model-canary.png) | Argo Rollouts: the analysis of the bad-model canary |
| [49-bad-model-refused](docs/screenshots/49-bad-model-refused.png) | The gate refusing the shuffled-columns model, and the canary aborted on `flagged-share-delta` |
| [50-tamper-refused](docs/screenshots/50-tamper-refused.png) | The scorer refusing the tampered artifact, with the reasons |
| [51-grafana-model-dashboard](docs/screenshots/51-grafana-model-dashboard.png) | Grafana's model dashboard: versions, flagged share, PSI, latency |
| [52-drift-alert](docs/screenshots/52-drift-alert.png) | `OrbitWatchModelDrift` firing during the replay |
| [53-api-anomaly](docs/screenshots/53-api-anomaly.png) | An HTTPS position with its `anomaly` field |
| [54-teardown](docs/screenshots/54-teardown.png) | The end of the teardown: the ML leftovers lists empty, the CI role back to its bootstrap policy, and `Done` |

### Phase 7: backup, DR and cost (run 2026-12-23)
The targets were written before any drill ([DR plan](docs/dr/README.md)): RTO 15 min for a namespace, 30 min for the
whole platform from an empty region; RPO 24 h for cluster state, 0 for anything in Git. Images, models and backups moved
to their own Terraform stack (`terraform/data`), so destroying the platform leaves them. Runner: `scripts/p7.sh`.

```mermaid
flowchart LR
  ns[orbitwatch namespace<br/>resources + MLflow volume] --> v[Velero + kopia<br/>daily, and before drills]
  v --> b[(S3 us-east-1<br/>Object Lock governance 7 d<br/>KMS, versioned)]
  b -- CRR, no delete markers --> r[(S3 us-west-2<br/>replica, own KMS key)]
  b --> ct[CloudTrail data events<br/>/orbitwatch/backup-audit]
  b -. restore .-> new[rebuilt cluster:<br/>Terraform, policies,<br/>restore, Argo CD]
```

| Check | Result |
|---|---|
| Data stack | 53 resources: the backup bucket and its us-west-2 replica, KMS keys in both regions, the kopia key in Secrets Manager, the audit trail, and the ECR repositories and model bucket moved out of the platform |
| Platform | 162 resources: phase 6's, minus the 15 that moved, plus Velero, OpenCost, VPA and Velero's Pod Identity role |
| Backup | 69 items and MLflow's database volume (kopia) in about 30 s; locked until 7 days later; the same objects in us-west-2 marked `REPLICA`, locked and KMS-encrypted |
| DR1: namespace deleted | Paged in **2m41s**. Argo CD frozen, namespace restored, Argo CD unfrozen: **HTTPS 200 in 5m21s**, everything verified in 5m59s, RPO 32 s. Same cache hash, model, MLflow versions, champion alias and runs; the scorer verified the model on 3 of 3 pods; Kyverno admitted Velero's restore helper and refused nothing |
| DR2: platform destroyed | 161 resources destroyed; rebuild plan identical to the approved one (162 to add); EKS and add-ons in 17m31s; restore done at 20m39s. Then an 18-minute stall: the restored Ingress named the old cluster's certificate, and the restored pods' readiness gates named its target groups. Fixed by hand and in the runner; **HTTPS 200 at 43m25s** (target 30 min, missed; about 25 min with the fix). RPO 31 s |
| DR2: state | Model and its verification the same; the catalog newer (Argo CD's sync refreshed it); the MLflow registry empty, because it was already empty in the backup: right-sizing had restarted MLflow, whose SQLite is on an emptyDir. Rebuilt from S3 with `scripts/mlflow-restore.sh`; drills now refuse to start in that state |
| DR3: stolen backup credentials | A pod with Velero's ServiceAccount: delete a version, delete with the bypass and shorten the lock refused by IAM; change the lifecycle or lock settings refused by the bucket policy. The administrator without the bypass: refused by Object Lock. All 4 object-level attempts in CloudTrail |
| Cost | Spot 53–57% below on-demand; idle floor $0.36/h; right-sizing −38% CPU and −22% memory requested in the app pool, with three under-requested workloads raised. All numbers: [cost report](docs/cost-report.md) |
| Capacity | The system nodes ran out of pod slots (17 per t3.medium), not CPU: 3 → 4 nodes |
| CI | Terraform validate for three stacks, Checkov (284 passed, 0 failed, 33 justified skips), 57 Kyverno policy tests, promtool tests for the backup alerts |
| Teardown | `bash scripts/p7.sh down`: the platform, then the data stack, with the locked backup versions in both regions removed using the governance bypass. Afterwards both stacks' state is empty, and us-east-1 and us-west-2 have no cluster, VPC, NAT gateway, Elastic IP, load balancer, instance, volume, ENI, project bucket (replica included), ECR repository, secret, trail, log group, FIS template or KMS alias; the project's KMS keys are pending deletion. Left on purpose: the bootstrap stack (state bucket, CI role) and the hosted zone |

| Evidence | Shows |
|---|---|
| [55-dr-plan](docs/screenshots/55-dr-plan.png) | The DR targets and what is rebuilt vs restored |
| [56-velero-backup](docs/screenshots/56-velero-backup.png) | A backup: items, MLflow's kopia volume, Completed, and its Object Lock retention |
| [57-backup-replica](docs/screenshots/57-backup-replica.png) | The same backup in us-west-2: `REPLICA`, locked, KMS |
| [58-dr1-restore](docs/screenshots/58-dr1-restore.png) | DR1: deletion, page, freeze, restore, verification and RTO |
| [59-dr2-rto](docs/screenshots/59-dr2-rto.png) | DR2: the rebuild timeline, the measured RTO and what went wrong |
| [60-dr3-object-lock-denied](docs/screenshots/60-dr3-object-lock-denied.png) | DR3: every tampering attempt refused, and the audit trail |
| [61-opencost-dashboard](docs/screenshots/61-opencost-dashboard.png) | The Cost dashboard on the rebuilt cluster: cost per namespace and workload, node cost by pool, one Spot app node |
| [62-rightsize-before-after](docs/screenshots/62-rightsize-before-after.png) | VPA recommendations, the changes, and node packing before and after |
| [63-cost-report](docs/screenshots/63-cost-report.png) | The [cost report](docs/cost-report.md) on GitHub: Spot vs on-demand and the whole-project spend |
| [64-teardown](docs/screenshots/64-teardown.png) | After `p7.sh down`: both stacks' state empty and every leftovers list empty in us-east-1 and us-west-2; KMS keys pending deletion; the bootstrap stack and hosted zone kept |

## SLOs and alerts

| SLO | Target over 30 days | Error budget | Measured as |
|---|---|---|---|
| Availability | 99.5% | 0.5% | Share of requests without a 5xx. Probes and `/metrics` are not counted |
| Latency | 99% | 1% | Share of `/satellites*` requests under 300 ms |

**Burn rate** is the share of bad requests divided by the error budget. At 1x the budget lasts exactly 30 days; at 14.4x
it is gone in about 2. Alerting on burn rate instead of a fixed error percentage ties every alert to how much of the
SLO is at stake: a short blip doesn't page anyone, and a slow leak still gets noticed.

| Alert | Burn rate | Long and short window | Budget spent when it fires | Example for latency |
|---|---|---|---|---|
| FastBurn, page | 14.4x | 1 h and 5 min | 14.4 × 1 h / 720 h = 2% | more than 14.4% of requests slow |
| MediumBurn, page | 6x | 6 h and 30 min | 6 × 6 h / 720 h = 5% | more than 6% slow |
| SlowBurn, ticket | 1x | 3 d and 6 h | 1 × 72 h / 720 h = 10% | more than 1% slow |

**How soon they can fire.** With a full window of good traffic before a fault, FastBurn needs 14.4% of an hour's requests
to be bad, so even a fault that hits every request pages after about 8.6 minutes plus its 2-minute `for`: about 10.6
minutes. A canary that ramps up adds more; [game day 1](docs/postmortems/2026-12-20-gd1-slow-release.md) measured 886 s.
On a cluster with little history it fires sooner, which is why phase 4 measured 523 s.

These are the values recommended in the Google SRE workbook. Both windows must be over the limit: the long one shows
that it matters, the short one that it is still happening, so the alert clears soon after the fix. The rules are written
by hand as one Helm template over a small table
([values.yaml](deploy/helm/monitoring/values.yaml)) instead of generated with Sloth: it is one less tool, and the rules
have their own unit tests ([slo-tests.yaml](deploy/monitoring-tests/slo-tests.yaml)) that run in CI.

Three more alerts cover what SLOs can't see: no reachable pod at all, orbit data older than 6 hours, and a failed refresh
job.

**Limits of the lab.** Prometheus, Loki, Alertmanager and Grafana keep 24 hours of data in `emptyDir`, because EBS volumes
created by a claim are not in the Terraform state and would survive a teardown, billing. So the 3-day and 30-day figures
only see the history there is. Production would use volumes, or S3 behind Loki and Thanos or Mimir.

## On-call

Alerts go from Alertmanager to SNS to e-mail, and again when resolved. Every alert links to its
[runbook](docs/runbooks/README.md): what it means, what to check (Grafana, PromQL, LogQL), how to roll back, and when to
escalate. A page repeats every hour; a ticket waits for working hours and is held back while the same SLO is paging.

| Page | Ticket |
|---|---|
| Availability [FastBurn](docs/runbooks/OrbitWatchAvailabilityFastBurn.md), [MediumBurn](docs/runbooks/OrbitWatchAvailabilityMediumBurn.md) | Availability [SlowBurn](docs/runbooks/OrbitWatchAvailabilitySlowBurn.md) |
| Latency [FastBurn](docs/runbooks/OrbitWatchLatencyFastBurn.md), [MediumBurn](docs/runbooks/OrbitWatchLatencyMediumBurn.md) | Latency [SlowBurn](docs/runbooks/OrbitWatchLatencySlowBurn.md) |
| [OrbitWatchDown](docs/runbooks/OrbitWatchDown.md) | [CatalogStale](docs/runbooks/OrbitWatchCatalogStale.md), [TleRefreshFailed](docs/runbooks/OrbitWatchTleRefreshFailed.md) |
| | Security: [PolicyDenied](docs/runbooks/OrbitWatchPolicyDenied.md), then [OrbitWatchSecurityEvent](docs/runbooks/OrbitWatchSecurityEvent.md) with the [audit log queries](docs/runbooks/security-audit-queries.md) |

## Run it

See the phase guides in `docs/`. Short version:

You need a domain with a Route 53 hosted zone; set `domain_name` in `terraform/platform/terraform.tfvars`, and
`alert_email` for the alerts. AWS sends a confirmation e-mail first; click its link.

```bash
terraform -chdir=terraform/bootstrap init && terraform -chdir=terraform/bootstrap apply
terraform -chdir=terraform/platform init -backend-config="bucket=$(terraform -chdir=terraform/bootstrap output -raw state_bucket)"
terraform -chdir=terraform/platform apply
aws eks update-kubeconfig --name orbitwatch --region us-east-1
kubectl apply -f k8s/karpenter/
bash scripts/p4.sh gitops    # applies three Argo CD Applications (policies, app, monitoring); Git does the rest
```

From then on nobody runs `kubectl apply` for the app. A push to `app/` is tested, scanned, signed and committed as a
new `image.tag` in `deploy/helm/orbitwatch/values.yaml`; Argo CD syncs it and Argo Rollouts releases it as a canary.
`scripts/p3.sh` lists the release, secret rotation, policy and network tests; `scripts/p4.sh` lists the monitoring steps
(catalog cache, metrics and logs, alert test, UIs).

The model: `scripts/p6.sh` runs `data`, `train`, `promote` (a commit that asks `model-release.yml` to sign and pin the
model), and the drills `bad-model`, `tamper` and `drift`. `scripts/mlflow-restore.sh` rebuilds MLflow's registry from S3.

Backup, DR and cost: `scripts/p7.sh` runs `rebuild` (the data stack, then the platform), `backup`, the drills `dr1`,
`dr2` and `dr3`, `cost` and `rightsize`.

Teardown: `bash scripts/p7.sh down`. First the platform: it stops any running FIS experiment, removes the ML
Applications and then the app, so the controllers delete the load balancer and DNS records, then Kyverno and Karpenter's
nodes, then runs `terraform destroy` and checks for orphans. Then the data stack: it empties the backup buckets in both
regions (every locked version, with the governance bypass), and destroys the replica, the ECR repositories, the model
bucket, the audit trail and their KMS keys. The bootstrap stack, the domain and its zone stay.

## Issues hit and fixes

| Issue | Cause | Fix |
|---|---|---|
| First CI run failed Checkov `CKV_AWS_394` | `aws_availability_zones` returned "first 3 available AZs", a set that can change when AWS adds a zone and would make Terraform re-plan the subnets | Pinned the AZs by name in `var.availability_zones` (validated to exactly 3) and removed the data source |
| First `app-ci` run could not start the build job: `Unable to resolve action aquasecurity/trivy-action@0.28.0` | After the March 2026 supply-chain compromise of trivy-action tags, the old un-prefixed tags were removed | Pinned `trivy-action` to the full commit SHA of `v0.36.0`, so a moved or deleted tag can never change what CI runs |
| Platform plan failed: `could not login to OCI registry "public.ecr.aws"`, `The stub received bad data` | The Helm provider logged in to ECR Public and tried to save the token in Windows Credential Manager, which rejected it as too long | Removed the login; the Karpenter chart is public and is pulled anonymously |
| A manually started `app-ci` run would pass without pushing an image | The AWS login and push steps only ran on `push` events, so `workflow_dispatch` skipped them | The steps now run for any event except `pull_request`, still only on `main` |
| Karpenter launched `m1.medium` Spot nodes during scale-out | The NodePool allowed any generation in the t/m/c families, so the cheapest Spot offer was a 2006-era Xen instance | Added `instance-generation > 2` to the NodePool, so only current Nitro-based types are used |
| Teardown hung for 30 min deleting the EC2NodeClass | Karpenter 1.15 lists its instance profiles under the `karpenter/` IAM path to clean them up, and the v20 module policy has no `iam:ListInstanceProfiles` (AccessDenied every minute in the controller logs) | Found it in the Karpenter logs; deleted the one instance profile by hand, released the finalizer, finished the destroy (91 destroyed, no orphaned instances). Added the permission, scoped to `instance-profile/karpenter/*`, to the controller policy |
| Phase 1 CI logs, which are public, showed the AWS account ID | The role ARN was a plain repository variable, and the ECR login and push print the registry URL | Moved the ARN to a secret, added an `::add-mask::` step for the bare account ID, deleted the old logs. The ECR URL is passed to Argo CD as a Helm parameter instead of being committed |
| Checkov could not see the app's pod spec once it became a Rollout | Checkov has no rules for Argo's `Rollout` kind and skips it silently | `scripts/render-chart.sh` renders the chart and relabels the Rollout as a Deployment for the scan only. That immediately found a missing `imagePullPolicy: Always` (`CKV_K8S_15`) |
| `terraform-ci` failed with `Permission denied` on a new script | Git on Windows does not record the executable bit | `git update-index --chmod=+x` |
| GitHub rejected `app-ci.yml` and no jobs ran | A `: ` inside a one-line `run:` is invalid YAML. actionlint caught it, but the push was not gated on the result | Used a block `run: \|`, and lint must now pass before pushing |
| Reading Prometheus through the Kubernetes API proxy hung | The node security group only lets the control plane reach kubelet and webhook ports, not 9090 or 8080 | Kept the firewall closed; the runner script queries from inside the cluster with `kubectl exec` |
| The UI check reported failure although the UI returned HTTP 200 | Windows `curl` cannot open `/dev/null` when MSYS path conversion is off | Redirected the output in the shell instead of using `curl -o` |
| The app served 3 sample satellites instead of the 11 live ones | CelesTrak limits repeat downloads from one address. Every pod downloads the catalog when it starts and again every hour, and all pods leave through one NAT gateway IP. One pod got the live data, then all 17 later downloads by the running pods were refused with `403 Forbidden`, for at least two hours. The app did what it was built to do: new pods fell back to the bundled sample, the pod with live data kept it, and all of them stayed ready | **Fixed in phase 4:** one CronJob downloads the orbit data every 2 hours into a ConfigMap, and pods read only that. A run that finds data younger than 1 h 50 min doesn't contact CelesTrak |
| Teardown stopped: uninstalling Kyverno timed out on its pre-delete hook | The chart's pre-delete jobs run an image from `ghcr.io`. Terraform had already removed the NAT gateway route, because nothing told it Kyverno still needed the internet, so most likely the image could not be pulled | That time: `helm uninstall --no-hooks`, deleted the leftover webhooks, `terraform state rm helm_release.kyverno`, then finished the destroy. Since then `teardown.sh` uninstalls Kyverno and its webhooks before `terraform destroy`, and the hooks are switched off in the Helm values. Confirmed on a real cluster at the phase 4 teardown |
| The first canary through the load balancer lost 18 of 7,713 requests (HTTP 503), and a rollback left 1 ready pod | At promotion and rollback, Argo Rollouts switched which pods the stable and canary Services select. The load balancer then had to register healthy pods again | Switched to Rollouts' ping-pong mode: two fixed Services take turns being stable, so running pods stay registered. Repeat run: 0 of 9,174 failed, never fewer than 4 ready pods |
| The signature policy would not have been enforced | Kyverno 1.20 no longer enforces the older `ClusterPolicy` kind | Wrote the policies as `ImageValidatingPolicy` and `ValidatingPolicy`, with 33 tests that run in CI |
| A signature check alone would still admit any public image | It only looks at images from our own ECR repository | Added `restrict-image-sources`: only that repository, plus the load generator's image pinned by digest |
| Allowing the VPC range in the NetworkPolicy would have allowed every pod | With the VPC CNI, pods get addresses from the VPC range too | Allowed only the public subnets, where the load balancer sits and no pods run |
| Argo CD showed the policies application as Degraded | Kyverno's reports controller had no permission to read `pods/ephemeralcontainers`, which the policies cover | Added that one read permission in the Helm values |
| An IP allowlist for Grafana would have locked the public app too | Both share one load balancer, and the controller's `inbound-cidrs` setting applies to a whole listener port, not to one host | Put a source-IP condition on Grafana's own listener rule. Other addresses get a 404, and the app stays public |
| The `loki` chart from Grafana's repository was no longer the open-source one | That chart is now for Grafana Enterprise Logs | Switched to the `grafana-community/loki` chart, pinned by version |
| The alert test reported "no alert was sent" and left the slow release live about 35 minutes too long | The alert had been delivered on time. The script looked for a log wording that Alertmanager 0.35 doesn't use | It now matches the real log line, gives up 5 minutes after the alert fires, and always reverts the fault |
| The canary promoted a release that was 800 ms slower | Its analysis checks only the share of failed requests | By design for this test; the latency SLO caught it. A latency check in the analysis would stop such a release earlier |
| The 07:00 orbit data refresh failed on 2026-12-20 and two alerts fired | `ReadTimeout`: most likely CelesTrak didn't answer within the job's 30 s limit. An earlier run that night had already taken 29 s. The job makes one attempt only, because repeated downloads get an address blocked. No user impact: all pods kept serving the 05:00 data | Recovered by itself when the 09:00 run succeeded. **Changed in phase 5:** 90 s limit, runs at 17 minutes past instead of on the hour, and the log names the call that failed. See the [postmortem](docs/postmortems/2026-12-20-tle-refresh-timeout.md) |

| `restrict-pod-exec` was enforced but never Ready, and Argo CD showed the policies as Degraded | With background scanning on, Kyverno's reports controller wanted `get` on `pods/exec`, which is the right to open a shell | Turned background scanning off for this policy: a shell is a request, not a stored object, so there is nothing to scan. Ready in seconds |
| An admin could open a shell in an app pod and read the admin key (game day 5) | No rule stood between cluster admin and `exec` | Rotated the key, then added `restrict-pod-exec`: no `exec` or `attach` in app pods except for the `orbitwatch-break-glass` group. Re-tested. See the [postmortem](docs/postmortems/2026-12-20-gd5-unauthorised-change.md) |
| A revert didn't finish syncing in game day 4 | Argo CD calls a CronJob Degraded while its last run is failed, and a sync waits for Healthy before its PostSync hook | A run by hand fixes it; in the runbook and the runner now. A custom health check is still open. See the [postmortem](docs/postmortems/2026-12-20-gd4-celestrak-unreachable.md) |
| The Spot interruption lost 10 requests and left 2 of 4 pods ready (game day 2) | All four app pods were on one node; the zone spread is only a preference | Open: a required spread across nodes, to be proven by running game day 2 again. See the [postmortem](docs/postmortems/2026-12-20-gd2-spot-interruption.md) |
| The game day runner first printed 0 load balancer 5xx for game day 2 | CloudWatch had not yet published that minute | It waits for a later data point now; the real count was 10 |
| `scripts/timeline.sh` stopped on some Kubernetes events | Events about a whole cluster have no object name | Read them without one; a test covers it |
| ShellCheck flagged `cmd \| grep -q` under `pipefail` 9 times (SC2337) | `grep -q` exits at the first match, the writer gets SIGPIPE, and `pipefail` turns a match into a failure | Used `grep -q ... <<< "$(cmd)"` |
| Phase 5 teardown, the rerun stopped at step 1: kubectl had no cluster to reach | The first run had already deleted the EKS cluster before the destroy failed | `teardown.sh` asks EKS first and skips the kubectl steps when the cluster is gone; any other error, such as an expired login, still stops it |
| Phase 5 teardown: `terraform destroy` failed with `DependencyViolation` on two private subnets and the node security group | Two network interfaces the VPC CNI had attached to Spot nodes from game day 2 stayed behind, detached, after Karpenter terminated the nodes. Nothing deletes those | Deleted them (both tagged for this cluster, owner `amazon-vpc-cni`), then reran. `teardown.sh` now waits for Karpenter's instances to terminate and deletes such interfaces, and if the destroy still fails it cleans up once more and retries. The leftovers check lists them too |
| Phase 6 model: shifted copies were flagged no more often than untouched objects (recall 1.1% at 1.1% FPR) | On orbit values alone, a satellite moved 5 degrees lands where other satellites already fly | Features relative to the object's own launch (deviation from its siblings' median): recall 80%, FPR 1%. The experiments are in `ml/orbitwatch_ml/features.py` |
| Phase 6 restore: MLflow refused to register a version from another run's artifacts | `create_model_version` only accepts a source inside the run it names | `restore.py` copies each version's files, byte for byte, into a new run; same digests, same signed manifest. Later fixed to skip the duplicate manifests that copy creates and to follow renumbering |
| Phase 6 Checkov `CKV_AWS_300` on the model bucket | The abort-incomplete-uploads rule was per prefix | One rule for the whole bucket |
| Phase 6 `ml-ci` would fail on `main` while the platform is down (found before the first run) | Its push permission comes with the platform, so ECR answers AccessDenied, not RepositoryNotFound | Both mean "platform is down": a warning, built and scanned only |
| Phase 6 MLflow was OOMKilled at its 1 GiB limit, again and again | MLflow 3.18 starts a job executor: eight worker processes of about 240 MiB for GenAI features this project doesn't use (1.9 GiB measured) | `MLFLOW_SERVER_ENABLE_JOB_EXECUTION=false`: about 370 MiB. `p6.sh gitops` now waits for MLflow itself, because Argo CD had reported Healthy before the Deployment had a status |
| Phase 6 first model release: signed and verified, but never pinned | A Python one-liner in the step's summary had escaped quotes that YAML passed through, so the step failed after the upload | The summary is written with `jq`; `promote` reruns a half-finished release with `workflow_dispatch` |
| Phase 6 the champion alias was "set", but MLflow had answered "version 1 not found" | A change to the ML pods' environment also restarted MLflow, whose registry is on an emptyDir; the runner didn't check MLflow's answer | Ran `scripts/mlflow-restore.sh` (registry back, champion → 1). The runner now stops on an MLflow error and names the restore script |
| Phase 7 OpenCost crash-looped after the rebuild | The chart's `clusterName` is the cluster DNS domain, not a label: the Prometheus URL became `kps-prometheus.monitoring.svc.orbitwatch` | `clusterName = "cluster.local"`; the cluster ID stays `orbitwatch` (`defaultClusterId`) |
| Phase 7 `ml-ci` failed its dependency audit on the rebuild | CVE-2026-137940 (GHSA-rr9w-vmjp-9cg9) in pillow 13.0.0, published 2026-12-22, no fixed release; pillow comes in via mlflow > matplotlib | A documented, time-limited `--ignore-vuln` in `ml-ci` (ImageMath is never used; Trivy still scans the image). Review by 2027-01-22; removed as soon as a fixed pillow ships |
| Phase 7 `velero backup create --from-schedule orbitwatch-daily`: not found | The chart prefixes schedule names with the release name | `velero-orbitwatch-daily` in the runner, runbooks and alert tests |
| Phase 7 steady failed after a fresh rebuild: `VeleroBackupMissing` | Correct: Velero had run 15 minutes with no backup (`absent`) | `rebuild-apply` ends with a first backup |
| Phase 7 steady failed after right-sizing: `KubeletTooManyPods` | Velero, OpenCost and VPA added 8 pods; a system t3.medium reached its 17-pod limit | 4 system nodes. The EKS module ignores `desired_size` after creation, so the live group was scaled with `update-nodegroup-config` |
| Phase 7 DR2 stalled 18 minutes after the restore | The restored Ingress named the old cluster's certificate (no ALB), and the restored API pods kept the old target group's readiness gate | The app's Application is applied right after the restore; pods with a stale gate are recreated (`fix_stale_gates`) |
| Phase 7 restores ended `PartiallyFailed`: "node-agent pod is not running" | Karpenter launched a node for the restored pods seconds before its node-agent started; the volume restore still completed | Wait for every node-agent before, and for every volume restore after; restore MLflow alone if one fails |
| Phase 7 DR2's backup held an empty MLflow registry | Right-sizing gave MLflow new requests, so a new pod started with an empty SQLite on its emptyDir | `mlflow-restore.sh` rebuilt it from S3; drills refuse an empty registry; `rightsize-after` rebuilds it. The lasting fix is a database that outlives the pod |

## Cost

The whole project cost about $30 in AWS, $16 of it the domain: see the [cost report](docs/cost-report.md) for the Spot,
right-sizing, consolidation, idle-cost and whole-project numbers. While the cluster is up it costs about $0.36/h before
traffic (EKS control plane, NAT gateway, load balancer, four t3.medium system nodes), plus Spot app nodes. It was torn down
between sessions, which was the largest saving. The data stack (backups, replica, images, models) costs cents a day and is
removed at the end.
