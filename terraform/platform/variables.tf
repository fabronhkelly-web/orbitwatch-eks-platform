variable "region" {
  description = "AWS region. Must match the backend block in versions.tf."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Cluster name and prefix for everything in this stack."
  type        = string
  default     = "orbitwatch"
}

variable "domain_name" {
  description = "Domain registered in Route 53, e.g. example.com. Its public hosted zone must exist; the app gets app.<domain_name>."
  type        = string
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Check it is supported by your karpenter_version (karpenter.sh/docs/upgrading/compatibility)."
  type        = string
  default     = "1.35"
}

variable "karpenter_version" {
  description = "Karpenter Helm chart version, e.g. from: helm show chart oci://public.ecr.aws/karpenter/karpenter"
  type        = string
}

variable "vpc_cidr" {
  type    = string
  default = "10.42.0.0/16"
}

variable "api_allowed_cidrs" {
  description = "Who may reach the public EKS API endpoint. Set to your home IP as x.x.x.x/32."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "system_node_instance_type" {
  description = "Managed node group for cluster add-ons and Karpenter itself (Karpenter can't run on nodes it manages)."
  type        = string
  default     = "t3.medium"
}

variable "system_node_count" {
  description = "Four since phase 7: a t3.medium runs at most 17 pods; Velero, OpenCost and VPA filled three (51 of 51 slots on one node)."
  type        = number
  default     = 4
}

variable "alert_email" {
  description = "Where alerts are sent. AWS sends a confirmation e-mail first. Set it in terraform.tfvars, which is git-ignored."
  type        = string
  sensitive   = true
}

variable "availability_zones" {
  description = "Three AZs pinned by name so the subnet layout never shifts when AWS adds a zone"
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b", "us-east-1c"]

  validation {
    condition     = length(var.availability_zones) == 3
    error_message = "Provide exactly three Availability Zones."
  }
}

# Add-on chart versions (addons.tf). Newest at the time of phase 2; check with `helm search repo`.
variable "argocd_chart_version" {
  description = "argo/argo-cd chart version (10.20.12 = Argo CD v3.6.6)."
  type        = string
  default     = "10.20.12"
}

variable "argo_rollouts_chart_version" {
  description = "argo/argo-rollouts chart version (2.44.1 = Argo Rollouts v1.11.0)."
  type        = string
  default     = "2.44.1"
}

variable "kube_prometheus_stack_chart_version" {
  description = "prometheus-community/kube-prometheus-stack chart version (96.9.1 = Prometheus Operator v0.96.0, Prometheus v3.17.0)."
  type        = string
  default     = "96.9.1"
}

variable "loki_chart_version" {
  description = "grafana-community/loki chart version (22.6.0 = Loki 3.7.11)."
  type        = string
  default     = "22.6.0"
}

variable "alloy_chart_version" {
  description = "grafana/alloy chart version (1.17.0 = Alloy v1.23.0)."
  type        = string
  default     = "1.17.0"
}

variable "lb_controller_chart_version" {
  description = "eks/aws-load-balancer-controller chart version (3.8.0 = controller v3.8.0)."
  type        = string
  default     = "3.8.0"
}

variable "external_dns_chart_version" {
  description = "external-dns/external-dns chart version (1.24.0 = ExternalDNS 0.24.0)."
  type        = string
  default     = "1.24.0"
}

variable "external_secrets_chart_version" {
  description = "external-secrets/external-secrets chart version (3.0.0 = External Secrets Operator v3.0.0)."
  type        = string
  default     = "3.0.0"
}

variable "kyverno_chart_version" {
  description = "kyverno/kyverno chart version (3.10.0 = Kyverno v1.20.0, which only runs policies.kyverno.io policies)."
  type        = string
  default     = "3.10.0"
}

# Phase 7: backup and cost (backup.tf, cost.tf). Newest at the time of phase 7
variable "velero_chart_version" {
  description = "vmware-tanzu/velero chart version (12.2.6 = Velero 1.18.x)."
  type        = string
  default     = "12.2.6"
}

variable "velero_version" {
  description = "Velero image tag: the newest patch of the chart's minor (12.2.6 ships v1.18.2)."
  type        = string
  default     = "v1.18.5"
}

variable "velero_image_digest" {
  description = "Digest of docker.io/velero/velero:<velero_version> (multi-arch index). Also the restore helper's image, which Kyverno allows by this exact reference."
  type        = string
  default     = "sha256:cb6211a50cc2e14392399b071ff2346585edf5f93a5039b61a5f3f7f88aab71e"
}

variable "velero_aws_plugin_image" {
  description = "velero-plugin-for-aws: v1.14.x is the line for Velero 1.18.x (the plugin's compatibility table)."
  type        = string
  default     = "docker.io/velero/velero-plugin-for-aws:v1.14.5@sha256:10e721576fcdad8b3cf2824015f8bab859d86282bb70f4492be80bec00ff5d84"
}

variable "kubectl_image_tag" {
  description = "registry.k8s.io/kubectl for Velero's CRD upgrade hook; match kubernetes_version's minor."
  type        = string
  default     = "v1.37.4"
}

variable "opencost_chart_version" {
  description = "opencost/opencost chart version (2.5.37 = OpenCost 1.122.0, images pinned by digest in the chart)."
  type        = string
  default     = "2.5.37"
}

variable "vpa_chart_version" {
  description = "fairwinds-stable/vpa chart version (5.2.2 = VPA 1.7.1, with metrics-server as a subchart)."
  type        = string
  default     = "5.2.2"
}
