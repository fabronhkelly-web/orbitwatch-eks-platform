###############################################################################
# Observability: metrics and alerts (kube-prometheus-stack), logs (Loki + Alloy), and
# alert e-mails through SNS. What is specific to the app (scrape config, SLO rules,
# dashboards, Grafana's address and password) is in deploy/helm/monitoring, synced by Argo CD.
#
# Nothing here uses a PersistentVolume: an EBS volume made by a claim is not in the Terraform
# state, so a teardown would leave it behind, billing. Data lives in emptyDir for 24 hours and
# is lost with the pod. Production: volumes, or S3 behind Loki and Thanos or Mimir.
###############################################################################

locals {
  grafana_host = "grafana.${var.domain_name}"

  alert_title = "[{{ .Status | toUpper }}] {{ .CommonLabels.alertname }}{{ with .CommonLabels.severity }} ({{ . }}){{ end }}"
  alert_body  = <<-EOT
    {{ range .Alerts }}{{ .Status | toUpper }}: {{ .Labels.alertname }} (severity {{ .Labels.severity }})
    {{ .Annotations.summary }}
    {{ .Annotations.description }}

    Started:  {{ .StartsAt.UTC.Format "2006-01-02 15:04:05" }} UTC
    {{ if eq .Status "resolved" }}Resolved: {{ .EndsAt.UTC.Format "2006-01-02 15:04:05" }} UTC
    {{ end }}{{ with .Annotations.runbook_url }}Runbook:  {{ . }}
    {{ end }}
    {{ end }}Dashboards: https://${local.grafana_host}/dashboards
  EOT
}

# --- Alert delivery -----------------------------------------------------------
resource "aws_sns_topic" "alerts" {
  name              = "${var.name}-alerts"
  kms_master_key_id = "alias/aws/sns" # AWS-managed key: usable by whoever may publish to the topic
}

# AWS sends a confirmation e-mail; nothing is delivered until its link is clicked
resource "aws_sns_topic_subscription" "alert_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

module "alertmanager_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12"

  name                 = "${var.name}-alertmanager"
  attach_custom_policy = true

  policy_statements = [{
    sid       = "PublishToTheAlertTopicOnly"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }]

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "monitoring"
      service_account = "alertmanager"
    }
  }
}

# --- Grafana admin password (same pattern as the admin key in secrets.tf) -------
resource "aws_secretsmanager_secret" "grafana_admin" {
  #checkov:skip=CKV2_AWS_57:Created fresh with every platform build; a rotation Lambda is out of scope for the lab
  name                    = "${var.name}/grafana-admin"
  description             = "Password of Grafana's admin user"
  kms_key_id              = aws_kms_key.secrets.arn
  recovery_window_in_days = 0 # see admin_key
}

ephemeral "random_password" "grafana_admin" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret_version" "grafana_admin" {
  secret_id                = aws_secretsmanager_secret.grafana_admin.id
  secret_string_wo         = ephemeral.random_password.grafana_admin.result
  secret_string_wo_version = 1
}

# --- Metrics, alerts, dashboards -------------------------------------------------
resource "helm_release" "kube_prometheus_stack" {
  name             = "kps"
  namespace        = "monitoring"
  create_namespace = true
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = var.kube_prometheus_stack_chart_version
  timeout          = 600

  # Grafana can't start before Argo CD has created its password secret, which happens after
  # this apply. scripts/p4.sh connect and gitops wait for the pods instead.
  wait = false

  values = [yamlencode({
    fullnameOverride = "kps"

    # AWS runs the control plane: these can't be scraped on EKS, or are AWS's to watch
    kubeControllerManager = { enabled = false }
    kubeScheduler         = { enabled = false }
    kubeEtcd              = { enabled = false }
    kubeProxy             = { enabled = false }
    kubeApiServer         = { enabled = false }
    defaultRules = {
      rules = {
        etcd                      = false
        kubeApiserverAvailability = false
        kubeApiserverBurnrate     = false
        kubeApiserverHistogram    = false
        kubeApiserverSlos         = false
        kubeControllerManager     = false
        kubeSchedulerAlerting     = false
        kubeSchedulerRecording    = false
        kubeProxy                 = false
      }
    }

    prometheusOperator = {
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "15m", memory = "48Mi" }, limits = { memory = "256Mi" } } # Phase 7 VPA
      admissionWebhooks = {
        patch = { nodeSelector = local.system_nodes }
      }
    }

    prometheus = {
      prometheusSpec = {
        nodeSelector       = local.system_nodes
        retention          = "24h"
        scrapeInterval     = "30s"
        evaluationInterval = "15s"
        resources          = { requests = { cpu = "100m", memory = "512Mi" }, limits = { memory = "1536Mi" } }
        # Accept the app's ServiceMonitor and rules, which are not part of this Helm release
        serviceMonitorSelectorNilUsesHelmValues = false
        ruleSelectorNilUsesHelmValues           = false
      }
    }

    alertmanager = {
      serviceAccount = { name = "alertmanager" }
      alertmanagerSpec = {
        nodeSelector = local.system_nodes
        retention    = "24h"
        logLevel     = "debug" # logs the SNS message ID of every e-mail sent
        resources    = { requests = { cpu = "10m", memory = "48Mi" }, limits = { memory = "128Mi" } }
      }
      config = {
        route = {
          receiver        = "nobody" # severity info and none, e.g. the always-firing Watchdog
          group_by        = ["alertname", "slo", "namespace"]
          group_wait      = "30s"
          group_interval  = "5m"
          repeat_interval = "12h"
          routes = [
            {
              # A page: someone has to act now
              matchers        = ["severity=\"critical\""]
              receiver        = "email"
              group_wait      = "10s"
              group_interval  = "1m"
              repeat_interval = "1h"
            },
            {
              # A ticket: look at it during working hours
              matchers = ["severity=\"warning\""]
              receiver = "email"
            },
          ]
        }
        inhibit_rules = [
          {
            # While an SLO pages, don't also send its ticket
            source_matchers = ["severity=\"critical\"", "slo=~\".+\""]
            target_matchers = ["severity=\"warning\""]
            equal           = ["slo"]
          },
          {
            source_matchers = ["severity=\"critical\""]
            target_matchers = ["severity=~\"warning|info\""]
            equal           = ["namespace", "alertname"]
          },
        ]
        receivers = [
          { name = "nobody" },
          {
            name = "email"
            sns_configs = [{
              topic_arn     = aws_sns_topic.alerts.arn
              sigv4         = { region = var.region } # credentials: EKS Pod Identity
              subject       = local.alert_title
              message       = local.alert_body
              send_resolved = true
            }]
          },
        ]
      }
    }

    "kube-state-metrics" = {
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "10m", memory = "48Mi" }, limits = { memory = "192Mi" } }
      # Node labels are off by default. The dashboard counts Spot nodes with the capacity type;
      # scripts/p7.sh cost adds up node-hours per instance type and zone for the cost report
      metricLabelsAllowlist = ["nodes=[karpenter.sh/capacity-type,workload,node.kubernetes.io/instance-type,topology.kubernetes.io/zone]"]
    }

    # On every node, the app's included
    "prometheus-node-exporter" = {
      resources = { requests = { cpu = "10m", memory = "24Mi" }, limits = { memory = "64Mi" } }
    }

    grafana = {
      fullnameOverride   = "grafana"
      nodeSelector       = local.system_nodes
      deploymentStrategy = { type = "Recreate" }
      resources          = { requests = { cpu = "30m", memory = "448Mi" }, limits = { memory = "512Mi" } } # Phase 7 VPA: about 380Mi used
      testFramework      = { enabled = false }
      admin              = { existingSecret = "grafana-admin" }
      rbac               = { namespaced = true }
      sidecar = {
        resources = { requests = { cpu = "10m", memory = "112Mi" }, limits = { memory = "192Mi" } } # Phase 7 VPA: about 90Mi used
        # The chart's default can read every Secret in the cluster
        dashboards  = { resource = "configmap", searchNamespace = "monitoring" }
        datasources = { resource = "configmap", searchNamespace = "monitoring" }
      }
      "grafana.ini" = {
        server           = { domain = local.grafana_host, root_url = "https://${local.grafana_host}" }
        "auth.anonymous" = { enabled = false }
        users            = { allow_sign_up = false }
        security         = { cookie_secure = true, disable_gravatar = true }
        analytics        = { reporting_enabled = false, check_for_updates = false, check_for_plugin_updates = false }
      }
      additionalDataSources = [{
        name   = "Loki"
        uid    = "loki"
        type   = "loki"
        access = "proxy"
        url    = "http://loki.monitoring.svc.cluster.local:3100"
      }]
    }
  })]

  depends_on = [module.eks, module.alertmanager_pod_identity]
}

# --- Logs ------------------------------------------------------------------------
# Since 2026 Grafana's own "loki" chart is for the Enterprise edition; this is the open-source one
resource "helm_release" "loki" {
  name             = "loki"
  namespace        = "monitoring"
  create_namespace = true
  repository       = "https://grafana-community.github.io/helm-charts"
  chart            = "loki"
  version          = var.loki_chart_version
  timeout          = 600

  values = [yamlencode({
    deploymentMode   = "Monolithic"
    fullnameOverride = "loki"

    loki = {
      auth_enabled = false # one tenant; only reachable inside the cluster
      commonConfig = { replication_factor = 1 }
      storage      = { type = "filesystem" }
      schemaConfig = {
        configs = [{
          from         = "2026-01-01"
          store        = "tsdb"
          object_store = "filesystem"
          schema       = "v13"
          index        = { prefix = "loki_index_", period = "24h" }
        }]
      }
      limits_config = { retention_period = "24h" }
      compactor     = { retention_enabled = true, delete_request_store = "filesystem" }
    }

    singleBinary = {
      replicas     = 1
      nodeSelector = local.system_nodes
      persistence  = { enabled = false }
      resources    = { requests = { cpu = "25m", memory = "160Mi" }, limits = { memory = "768Mi" } } # Phase 7 VPA: about 80Mi used, target 121Mi
    }

    # Everything optional is off: one pod is enough here
    write        = { replicas = 0 }
    read         = { replicas = 0 }
    backend      = { replicas = 0 }
    gateway      = { enabled = false }
    chunksCache  = { enabled = false }
    resultsCache = { enabled = false }
    lokiCanary   = { enabled = false }
    test         = { enabled = false }
    sidecar      = { rules = { enabled = false } }
  })]

  depends_on = [module.eks]
}

resource "helm_release" "alloy" {
  name             = "alloy"
  namespace        = "monitoring"
  create_namespace = true
  repository       = "https://grafana.github.io/helm-charts"
  chart            = "alloy"
  version          = var.alloy_chart_version

  # A DaemonSet on every node, the app's included
  values = [yamlencode({
    crds = { create = false }
    alloy = {
      configMap       = { content = file("${path.module}/files/alloy.alloy") }
      enableReporting = false
      mounts          = { varlog = true }
      extraEnv        = [{ name = "NODE_NAME", valueFrom = { fieldRef = { fieldPath = "spec.nodeName" } } }]
      resources       = { requests = { cpu = "25m", memory = "96Mi" }, limits = { memory = "256Mi" } }
    }
    configReloader = { enabled = false }
    # Finding pods is all it needs; the chart's default can also read every Secret
    rbac = {
      rules        = [{ apiGroups = [""], resources = ["pods"], verbs = ["get", "list", "watch"] }]
      clusterRules = [{ apiGroups = [""], resources = ["namespaces"], verbs = ["get", "list", "watch"] }] # can't be empty
    }
  })]

  depends_on = [module.eks, helm_release.loki]
}
