###############################################################################
# Phase 7: cost visibility (docs/cost-report.md).
#   OpenCost       cost per namespace and workload, from the existing Prometheus and AWS's
#                  public price list. The Grafana "Cost" dashboard is in deploy/helm/monitoring.
#   VPA            the recommender only: it suggests requests and changes nothing. No updater, no
#                  admission webhook: requests change through Git (scripts/p7.sh rightsize).
#   metrics-server what the recommender reads (none was installed before phase 7).
# All on the system nodes. None of it needs AWS credentials.
###############################################################################

resource "helm_release" "opencost" {
  name             = "opencost"
  namespace        = "opencost"
  create_namespace = true
  repository       = "https://opencost.github.io/opencost-helm-chart"
  chart            = "opencost"
  version          = var.opencost_chart_version
  timeout          = 600

  values = [yamlencode({
    clusterName = "cluster.local" # the cluster DNS domain: the chart builds the Prometheus URL from it
    opencost = {
      exporter = {
        defaultClusterId = var.name
        # The AWS price list it reads at start is large: give it room
        resources = { requests = { cpu = "25m", memory = "192Mi" }, limits = { memory = "1Gi" } }
      }
      prometheus = {
        internal = { enabled = true, serviceName = "kps-prometheus", namespaceName = "monitoring", port = 9090 }
      }
      ui = {
        enabled   = true # reached by port-forward only (scripts/p7.sh ui)
        resources = { requests = { cpu = "10m", memory = "32Mi" }, limits = { memory = "128Mi" } }
      }
      metrics = {
        serviceMonitor = { enabled = true, honorLabels = true } # node and allocation costs into Prometheus
        # kube-state-metrics already exports kube_node_labels, kube_pod_container_resource_requests and
        # the like: OpenCost's copies doubled every count. Only what KSM 2 doesn't have (pod labels)
        kubeStateMetrics = { emitKsmV1Metrics = false, emitKsmV1MetricsOnly = true }
      }
      nodeSelector = local.system_nodes
    }
  })]

  depends_on = [module.eks, helm_release.kube_prometheus_stack]
}

resource "helm_release" "vpa" {
  name             = "vpa"
  namespace        = "vpa"
  create_namespace = true
  repository       = "https://charts.fairwinds.com/stable"
  chart            = "vpa"
  version          = var.vpa_chart_version
  timeout          = 600

  values = [yamlencode({
    recommender = {
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "25m", memory = "128Mi" }, limits = { memory = "512Mi" } }
      extraArgs = {
        v                                       = "2"
        "pod-recommendation-min-cpu-millicores" = 5  # the chart's 15 would hide the small sidecars
        "pod-recommendation-min-memory-mb"      = 16 # and its 100 would round every small pod up
      }
    }
    updater             = { enabled = false } # recommendation only: nothing is evicted
    admissionController = { enabled = false } # and nothing is rewritten at admission
    "metrics-server" = {
      enabled      = true
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "25m", memory = "64Mi" }, limits = { memory = "256Mi" } }
    }
  })]

  depends_on = [module.eks]
}
