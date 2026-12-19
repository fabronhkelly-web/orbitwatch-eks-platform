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

variable "availability_zones" {
  description = "Three AZs pinned by name so the subnet layout never shifts when AWS adds a zone"
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b", "us-east-1c"]

  validation {
    condition     = length(var.availability_zones) == 3
    error_message = "Provide exactly three Availability Zones."
  }
}
