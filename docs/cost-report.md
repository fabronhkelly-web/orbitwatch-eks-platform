# Cost report

Real numbers from the lab, collected by `scripts/p7.sh cost` on 2026-12-23:
- **Prices:** the AWS Price List API (on-demand) and EC2 Spot price history (the price in effect, averaged over the window).
- **Usage:** Prometheus (kube-state-metrics) and OpenCost.
- **Spend:** Cost Explorer.

Everything is in us-east-1. The account is a lab account, so account-level spend is the project's spend (see the last section). The account ID is masked.

## Spot vs on-demand

Karpenter's `apps` NodePool may launch Spot only: t3/t3a, medium and up, generation 3 or newer. The system node group (add-ons and Karpenter itself) is on-demand. Karpenter can't run on nodes it manages.

| Run | App node-hours | Paid (Spot) | Same hours on demand | Saved |
|---|---|---|---|---|
| Cluster 1, first hour (before DR2) | 1.06 | $0.0188 | $0.0403 | **53.3%** |
| Cluster 2, its first hour (after DR2) | 1.05 | $0.0187 | $0.0436 | **57.1%** |

| Instance | Spot paid (zone-averaged) | On demand |
|---|---|---|
| t3.medium | $0.0169–0.0179/h | $0.0416/h |
| t3a.medium | $0.0171–0.0179/h | $0.0376/h |

Spot ran at 41–48% of the on-demand price. The app pool is small (one node most of the time), so the savings in dollars are cents per hour. The percentage is what carries over to a real fleet.

A measurement bug was found here and fixed: OpenCost also exports copies of `kube_node_labels` and `kube_pod_container_resource_requests`, which doubled every node-hour and node count. OpenCost now emits only what kube-state-metrics doesn't (`emitKsmV1Metrics: false`). The queries in the runner and the dashboards also select `job="kube-state-metrics"`, which keeps older data right. Cluster 1's hours above are halved for that reason. Its savings percentage was never affected.

## Right-sizing

The VPA recommender ran in recommendation-only mode (`updateMode: "Off"`) for every workload in `orbitwatch` and `monitoring`, under the load generator. Its targets were checked against `kubectl top`, because about an hour of history is a short sample. Changes went through a pull request ([#1](https://github.com/fabronhkelly-web/orbitwatch-eks-platform/pull/1)). The rules:
- No request above its limit.
- Limits, PDBs and replica counts untouched.
- Nothing cut below what the SLOs need. The API keeps 10 times the CPU it used; CPU has no limit, so bursts are free.

| Workload | Before (CPU / memory) | Used | VPA target | After |
|---|---|---|---|---|
| API (x4) | 250m / 256Mi | ~8m / 50Mi | 23m / 61Mi | **100m / 128Mi** |
| Scorer (x3) | 100m / 384Mi | 40–96m / 230Mi | 126m / 283Mi | 100m / **320Mi** |
| MLflow | 100m / 384Mi | 3m / **402Mi** | 11m / 488Mi | **50m / 512Mi** (it was under-requested) |
| Load generator | 50m / 32Mi | **135m** / 2Mi | 224m / 16Mi | **150m** / 32Mi (it overcommitted its node) |
| Grafana | 50m / 192Mi | 15m / **381Mi** | 23m / 454Mi | **30m / 448Mi** (under-requested) |
| Grafana sidecars (x2) | 10m / 64Mi | 1m / 90Mi | 11m / 121Mi | 10m / **112Mi** |
| Loki | 50m / 256Mi | 6m / 78Mi | 11m / 121Mi | **25m / 160Mi** |
| Prometheus operator | 25m / 64Mi | 3m / 25Mi | 11m / 35Mi | **15m / 48Mi** |
| Others | | | | Unchanged: within about 25% of the target |

App pool requests, summed over replicas:
- CPU: **1450m → 900m (−38%)**.
- Memory: **2592 → 2016 MiB (−22%)**.

Three workloads were *under*-requested: MLflow, the load generator and Grafana. They were using more than they had reserved, which is how a node gets overcommitted and a pod gets OOM-killed under pressure. Raising them was as much the point as the cuts.

**Effect on bin-packing** (the app pool's requests vs allocatable, including DaemonSets):

| | Nodes | CPU requested | Memory requested |
|---|---|---|---|
| Before | 1 t3.medium Spot | 1.66 of 1.93 cores (86%) | 2.71 of 3.22 GiB (84%) |
| After | 2 t3.medium Spot | 1.32 of 3.86 (34%) | 2.33 of 6.43 GiB (36%) |
| After DR2 (fresh cluster, same requests) | **1** t3.medium Spot | fits on one node | |

The node count went *up* right after the change. Karpenter reported "Can't remove without creating 2 candidates", for two reasons:
- The canaries had launched a second node.
- The API and scorer prefer to spread across zones, and Karpenter keeps that preference when it consolidates.

The 1-node "before" was itself an outlier: after DR1, every restored pod had landed on one node in one zone. On the rebuilt cluster, the same requests run on a single app node. That is the honest result. In this lab, right-sizing removed the overcommit and made room on the node, but no node: the pool is already at its floor of one.

**What it exposed instead:** the system pool ran out of *pod slots*, not CPU. A t3.medium runs at most 17 pods. Velero, its node-agent, OpenCost, the VPA recommender and metrics-server added 8 system pods, one node reached 17/17, and `KubeletTooManyPods` fired. The system group went from 3 to 4 nodes (+$0.0416/h). The alternative, VPC CNI prefix delegation (110 pods per node), replaces every node and was left for later.

Right-sizing also restarted MLflow, and with it went the registry on its emptyDir (see [docs/dr](dr/README.md)). The runner now rebuilds the registry after a right-sizing change.

## Consolidation

The NodePool uses `consolidationPolicy: WhenEmptyOrUnderutilized` with `consolidateAfter: 1m`, and lets 10% of nodes be disrupted at a time.

- **Over cluster 2's first hour, the app pool ran 1.05 nodes on average, with a minimum of 1 and a peak of 3.** The peak came from the restore and the canaries. Karpenter removed 2 empty nodes. A fixed pool sized for that peak would have cost **$0.035 more in that hour**, about double the app pool's whole bill.
- **During DR1,** Karpenter removed the app node within minutes of the namespace emptying it, then launched a new one for the restored pods.
- **The same holds at every scale:** a fleet sized for its peak pays the peak around the clock, and consolidation pays for the average.

## OpenCost, per namespace

Cost allocated over cluster 2's first hour (nodes, by requests), in dollars:

| Namespace | $ | | Namespace | $ |
|---|---|---|---|---|
| kube-system | 0.0235 | | velero | 0.0034 |
| orbitwatch | 0.0173 | | kyverno | 0.0028 |
| monitoring | 0.0098 | | argo-rollouts | 0.0014 |
| argocd | 0.0043 | | vpa, external-secrets, opencost, external-dns | 0.0005–0.0011 each |

The platform costs more than the app: kube-system, monitoring, Argo and the controllers are about three quarters of the allocated cost (the app namespace is 26%). OpenCost leaves out the control plane, NAT and load balancer, which are the larger part of the bill (next section). Its "idle" share (allocatable nobody requested) was 64% when screenshot 61 was taken: four system nodes sized for pod slots, not CPU.

## The idle floor

What an empty cluster costs per hour, from the price list and what was running:

| Item | $/h |
|---|---|
| EKS control plane | 0.1000 |
| NAT gateway (one, shared by the three zones) | 0.0450 |
| ALB (before LCUs) | 0.0225 |
| Public IPv4 x4 (NAT EIP, ALB nodes) | 0.0200 |
| System nodes, t3.medium on demand x4 | 0.1664 |
| Node root volumes, gp3 4 x 20 GiB | 0.0088 |
| **Total** | **0.3627** (**$264.75 a month** if left running) |

Add NAT data processing, Route 53, KMS keys ($1 per key per month) and S3. All of it is small at lab traffic.

**Tearing down between sessions was the biggest saving by far.** Cost Explorer bills $2.47 of EKS control plane up to 2026-12-21. At $0.10/h, that is about **25 cluster-hours** for phases 1 to 6. The cluster existed only while it was used. Over the same three billed days (2026-12-19 to 21, 72 hours), a cluster left up would have cost about $23–26 at the idle floor. What was actually billed for compute, NAT and EBS, EKS and the load balancer was $9.89. A month left on is $265. What made teardown cheap to do was making it boring: `p*.sh down` removes Karpenter's nodes, the load balancer and DNS first, and checks for orphans. Phase 7's separate data stack means images, models and backups survive a teardown too.

**What production would change:**
- **Compute Savings Plans or reserved capacity for the system nodes.** They run around the clock at a fixed size, which is exactly the use those discount.
- **Graviton.** A t4g.medium is $0.0336/h against $0.0416 for a t3.medium: 19% less, for the same 2 vCPU and 4 GiB. Every image here would need an arm64 build (multi-arch in CI).
- **VPC endpoints vs NAT.** ECR, S3, STS and CloudWatch traffic goes through the NAT gateway and pays its per-GB processing. Interface endpoints are billed per hour per zone, so they pay off once image pulls and log shipping are large. A gateway endpoint for S3 is free and the first to add.
- **More pods per node** (prefix delegation) before more system nodes.
- **Cost allocation tags.** Activate `Project` and `Stack` in Billing, so spend can be split by project instead of read at account level.

## Whole-project spend

Cost Explorer, the whole account, from the first commit (2026-12-19) to today, by service (unblended):

| Service | $ |
|---|---|
| Amazon Registrar (the domain, one year) | 16.00 |
| EC2 compute (nodes) | 3.48 |
| EC2 other (NAT gateway, EBS, public IPv4) | 3.44 |
| EKS (control plane) | 2.47 |
| Route 53 | 0.51 |
| Elastic Load Balancing | 0.50 |
| VPC | 0.43 |
| KMS | 0.06 |
| Secrets Manager | 0.03 |
| Tax | 0.04 |
| **Total** | **$26.96** |

By day: 2026-12-19 $1.00, 2026-12-20 $24.85 (the domain and the longest session), 2026-12-21 $1.11. Cost Explorer had not yet posted 2026-12-22 and 23, so Phase 7 is missing. It ran two clusters for about 6 hours at the idle floor plus Spot nodes, which comes to about **$2.50** (estimated, not billed yet). It also added the data stack: 4 KMS keys at $1 a month, prorated, plus a few MB of S3 in two regions.

**All seven phases cost about $30, and $16 of that is the domain.** Without the domain, the platform cost about $14 to build, break, restore and measure. The account is lab-only. The `Project` cost tag is not activated, so this is account-level spend, and the account ID is masked in every screenshot.
