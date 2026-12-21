###############################################################################
# Kyverno: admission policies (deploy/policies, synced by Argo CD).
# Its webhooks only cover the orbitwatch namespace. There it fails closed: if Kyverno is
# down, no unverified pod gets in. Every other namespace, kube-system included, never
# calls Kyverno, so an outage can't block the cluster itself.
###############################################################################

module "kyverno_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12"

  name                 = "${var.name}-kyverno"
  attach_custom_policy = true

  policy_statements = [
    {
      sid = "ReadImagesAndSignatures"
      actions = [
        "ecr:BatchCheckLayerAvailability",
        "ecr:BatchGetImage",
        "ecr:GetDownloadUrlForLayer",
        "ecr:ListImageReferrers", # signatures are stored as OCI referrers of the image
      ]
      resources = concat([data.aws_ecr_repository.app.arn], [for r in data.aws_ecr_repository.ml : r.arn]) # terraform/data/registry.tf
    },
    {
      sid       = "RegistryLogin" # has no resource-level permissions
      actions   = ["ecr:GetAuthorizationToken"]
      resources = ["*"]
    },
  ]

  # The admission controller checks new pods, the reports controller scans running ones
  associations = {
    for sa in ["kyverno-admission-controller", "kyverno-reports-controller"] : sa => {
      cluster_name    = module.eks.cluster_name
      namespace       = "kyverno"
      service_account = sa
    }
  }
}

resource "helm_release" "kyverno" {
  name             = "kyverno"
  namespace        = "kyverno"
  create_namespace = true
  repository       = "https://kyverno.github.io/kyverno"
  chart            = "kyverno"
  version          = var.kyverno_chart_version
  timeout          = 600

  values = [yamlencode({
    config = {
      webhooks = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "kubernetes.io/metadata.name"
            operator = "In"
            values   = ["orbitwatch"]
          }]
        }
      }
    }

    # The chart drops the namespace from this metric. OrbitWatchPolicyDenied needs it
    metricsConfig = {
      metricsExposure = { kyverno_admission_requests_total = { disabledLabelDimensions = [] } }
    }

    # A cluster-wide webhook that guards generated resources; there are no generate policies
    features = { protectGenerationLabels = { enabled = false } }

    admissionController = {
      replicas     = 1 # lab; production: 3
      nodeSelector = local.system_nodes
      container = {
        resources = { requests = { cpu = "100m", memory = "192Mi" }, limits = { memory = "512Mi" } }
      }
    }
    reportsController = {
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "50m", memory = "96Mi" }, limits = { memory = "256Mi" } }
      # Read access to what the policies match. Pods are covered by the built-in "view" role,
      # this sub-resource is not, and without it the policies never report Ready.
      rbac = {
        clusterRole = { extraResources = [{ apiGroups = [""], resources = ["pods/ephemeralcontainers"] }] }
      }
    }

    # Only needed for generate, mutate-existing and cleanup policies; there are none
    backgroundController = { enabled = false }
    cleanupController    = { enabled = false }

    # No pre-delete jobs. They pull an image from ghcr.io, and terraform destroy may already have
    # removed the NAT gateway by then, so the uninstall times out. teardown.sh removes the webhooks.
    webhooksCleanup = { enabled = false }
  })]

  depends_on = [module.eks, module.kyverno_pod_identity]
}
