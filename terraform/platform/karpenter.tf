###############################################################################
# Karpenter: launches right-sized nodes (Spot first) when pods are pending and
# removes them when they're empty or underused. Replaces the Cluster Autoscaler
# used in the earlier EKS project.
###############################################################################

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "~> 20.37"

  cluster_name          = module.eks.cluster_name
  enable_v1_permissions = true

  # Controller permissions through EKS Pod Identity (no IRSA annotations)
  enable_pod_identity             = true
  create_pod_identity_association = true

  # Fixed name, referenced by k8s/karpenter/nodeclass.yaml
  node_iam_role_use_name_prefix = false
  node_iam_role_name            = "${var.name}-karpenter-node"
  node_iam_role_additional_policies = {
    ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  # Karpenter 1.15 keeps its instance profiles under the karpenter/ IAM path and
  # lists them to clean up. The v20 module policy predates that, so EC2NodeClass
  # deletion hung on AccessDenied during the first teardown.
  iam_policy_statements = [{
    sid       = "AllowListKarpenterInstanceProfiles"
    actions   = ["iam:ListInstanceProfiles"]
    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:instance-profile/karpenter/*"]
  }]
}

resource "helm_release" "karpenter" {
  namespace = "kube-system"
  name      = "karpenter"
  # Public chart, pulled anonymously: logging in makes Helm save a token that is too
  # long for Windows Credential Manager ("The stub received bad data")
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter"
  version    = var.karpenter_version
  wait       = true

  values = [yamlencode({
    settings = {
      clusterName       = module.eks.cluster_name
      clusterEndpoint   = module.eks.cluster_endpoint
      interruptionQueue = module.karpenter.queue_name # Spot interruption warnings -> graceful drain
    }
    serviceAccount = {
      name = module.karpenter.service_account
    }
    # Karpenter must never run on nodes it manages
    nodeSelector = {
      workload = "system"
    }
    # Phase 7: what consolidation did (karpenter_nodeclaims_disrupted_total), for the cost report
    serviceMonitor = { enabled = true }
    controller = {
      resources = {
        requests = { cpu = "200m", memory = "256Mi" }
        limits   = { memory = "512Mi" }
      }
    }
  })]

  depends_on = [module.eks]
}
