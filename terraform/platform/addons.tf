###############################################################################
# Delivery add-ons: Argo CD (Git -> cluster), Argo Rollouts (canary releases) and a
# minimal Prometheus (the canary's error rate). One replica each on the system nodes:
# a lab, not HA. Public chart repositories, so no registry login is involved.
# The Argo CD Application itself is applied by scripts/p2.sh gitops.
###############################################################################

locals {
  system_nodes = { workload = "system" }
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_chart_version
  timeout          = 600

  values = [yamlencode({
    global = { nodeSelector = local.system_nodes }

    configs = {
      cm = {
        # Poll Git every minute (default: 2-3 min). A webhook would need a public endpoint.
        "timeout.reconciliation"        = "60s"
        "timeout.reconciliation.jitter" = "0s"
      }
    }

    # Not used here: SSO, notifications, ApplicationSets
    dex            = { enabled = false }
    notifications  = { enabled = false }
    applicationSet = { replicas = 0 }

    controller = { resources = { requests = { cpu = "100m", memory = "256Mi" }, limits = { memory = "768Mi" } } }
    repoServer = { resources = { requests = { cpu = "50m", memory = "128Mi" }, limits = { memory = "512Mi" } } }
    server     = { resources = { requests = { cpu = "50m", memory = "96Mi" }, limits = { memory = "256Mi" } } }
    redis      = { resources = { requests = { cpu = "25m", memory = "32Mi" }, limits = { memory = "128Mi" } } }
  })]

  depends_on = [module.eks]
}

resource "helm_release" "argo_rollouts" {
  name             = "argo-rollouts"
  namespace        = "argo-rollouts"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-rollouts"
  version          = var.argo_rollouts_chart_version

  values = [yamlencode({
    controller = {
      replicas     = 1
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "50m", memory = "96Mi" }, limits = { memory = "256Mi" } }
      # Ask AWS whether ALB weights and targets are live before moving on (edge.tf)
      extraArgs = ["--aws-verify-target-group"]
      extraEnv  = [{ name = "AWS_REGION", value = var.region }]
    }
    # No login on this dashboard: read-only, ClusterIP only, reached by port-forward
    dashboard = {
      enabled      = true
      readonly     = true
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "25m", memory = "64Mi" }, limits = { memory = "256Mi" } }
    }
  })]

  depends_on = [module.eks, module.argo_rollouts_pod_identity]
}

resource "helm_release" "prometheus" {
  name             = "prometheus"
  namespace        = "monitoring"
  create_namespace = true
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "prometheus"
  version          = var.prometheus_chart_version

  values = [yamlencode({
    server = {
      nodeSelector     = local.system_nodes
      retention        = "2h"
      persistentVolume = { enabled = false } # short-lived data; phase 4 adds real storage
      global           = { scrape_interval = "10s", scrape_timeout = "5s" }
      resources        = { requests = { cpu = "100m", memory = "256Mi" }, limits = { memory = "768Mi" } }
    }

    # Only pods annotated prometheus.io/scrape. The chart's kubernetes-pods job also copies
    # pod labels, including the rollouts-pod-template-hash the canary analysis filters on.
    scrapeConfigs = {
      for job in [
        "kubernetes-api-servers", "kubernetes-nodes", "kubernetes-nodes-cadvisor",
        "kubernetes-service-endpoints", "kubernetes-service-endpoints-slow",
        "prometheus-pushgateway", "kubernetes-services", "kubernetes-pods-slow",
      ] : job => { enabled = false }
    }

    alertmanager             = { enabled = false }
    kube-state-metrics       = { enabled = false }
    prometheus-node-exporter = { enabled = false }
    prometheus-pushgateway   = { enabled = false }
  })]

  depends_on = [module.eks]
}
