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
  description = "Three since phase 4: a t3.medium runs at most 17 pods, and two would be full with the monitoring stack."
  type        = number
  default     = 3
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
