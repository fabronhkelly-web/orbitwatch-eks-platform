module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.37"

  cluster_name    = var.name
  cluster_version = var.kubernetes_version

  # Public endpoint so you can run kubectl from home, limited to api_allowed_cidrs.
  # Nodes talk to the API over the private endpoint.
  cluster_endpoint_public_access       = true
  cluster_endpoint_public_access_cidrs = var.api_allowed_cidrs
  cluster_endpoint_private_access      = true

  # The SSO role running `terraform apply` becomes cluster admin (EKS access entries,
  # no aws-auth ConfigMap).
  enable_cluster_creator_admin_permissions = true
  authentication_mode                      = "API"

  # Control plane audit logs to CloudWatch (AU-2/AU-12); secrets envelope-encrypted
  # with a KMS key the module creates (SC-28).
  cluster_enabled_log_types              = ["api", "audit", "authenticator"]
  cloudwatch_log_group_retention_in_days = 7

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  cluster_addons = {
    coredns    = {}
    kube-proxy = {}
    vpc-cni = {
      before_compute = true
      # Without this, NetworkPolicy objects are accepted but nothing enforces them
      configuration_values = jsonencode({ enableNetworkPolicy = "true" })
    }
    # Pod Identity: how Karpenter, the LB controller, External Secrets etc.
    # get AWS permissions, one IAM role per service account.
    eks-pod-identity-agent = {
      before_compute = true
    }
  }

  # A small fixed node group for add-ons and Karpenter. Application pods run on
  # nodes Karpenter launches on demand.
  eks_managed_node_groups = {
    system = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [var.system_node_instance_type]
      capacity_type  = "ON_DEMAND"

      min_size     = 2
      max_size     = 4
      desired_size = var.system_node_count

      labels = {
        workload = "system"
      }

      # IMDSv2 only, and hop limit 1 so pods can't reach node credentials
      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
      }

      iam_role_additional_policies = {
        ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" # break-glass access without SSH
      }
    }
  }

  # Karpenter finds the node security group by this tag
  node_security_group_tags = {
    "karpenter.sh/discovery" = var.name
  }
}
