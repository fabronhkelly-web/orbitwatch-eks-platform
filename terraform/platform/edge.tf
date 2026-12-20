###############################################################################
# Edge: HTTPS for app.<domain> and grafana.<domain>, on one ALB.
#   ACM certificate -> AWS Load Balancer Controller builds the ALB from the Ingress
#   -> ExternalDNS writes the DNS record from the same Ingress.
# The domain and its hosted zone belong to the owner's account, not to this stack:
# they are looked up, never managed, so teardown can't delete them.
###############################################################################

locals {
  app_host = "app.${var.domain_name}"
}

data "aws_route53_zone" "main" {
  name         = var.domain_name
  private_zone = false
}

# --- Certificate (renews itself while the validation record exists) ----------
resource "aws_acm_certificate" "app" {
  domain_name               = local.app_host
  subject_alternative_names = [local.grafana_host]
  validation_method         = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "app_cert_validation" {
  for_each = {
    for o in aws_acm_certificate.app.domain_validation_options : o.domain_name => o
  }

  zone_id         = data.aws_route53_zone.main.zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  records         = [each.value.resource_record_value]
  ttl             = 60
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "app" {
  certificate_arn         = aws_acm_certificate.app.arn
  validation_record_fqdns = [for r in aws_route53_record.app_cert_validation : r.fqdn]
}

# --- AWS Load Balancer Controller --------------------------------------------
module "lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12" # 2.x needs AWS provider 6; this stack's EKS module is on 5

  name                            = "${var.name}-lb-controller"
  attach_aws_lb_controller_policy = true

  # In the controller's own policy since v3, but not yet in the module's 1.x copy
  policy_statements = [{
    sid       = "ValidateSecurityGroupQuotas"
    actions   = ["ec2:ValidateSecurityGroupQuotasForInterface"]
    resources = ["*"]
  }]

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

resource "helm_release" "lb_controller" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = var.lb_controller_chart_version

  values = [yamlencode({
    clusterName = module.eks.cluster_name
    # Given explicitly: pods can't ask the instance metadata service (hop limit 1)
    region = var.region
    vpcId  = module.vpc.vpc_id

    serviceAccount = { name = "aws-load-balancer-controller" }
    replicaCount   = 1 # lab
    nodeSelector   = local.system_nodes
    resources      = { requests = { cpu = "50m", memory = "96Mi" }, limits = { memory = "256Mi" } }

    # This webhook intercepts every new Service in the cluster and fails closed while the
    # controller starts. Nothing here uses Services of type LoadBalancer.
    enableServiceMutatorWebhook = false

    enableShield = false
    enableWaf    = false
    enableWafv2  = false
  })]

  depends_on = [module.eks, module.lb_controller_pod_identity]
}

# --- ExternalDNS --------------------------------------------------------------
module "external_dns_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12"

  name                 = "${var.name}-external-dns"
  attach_custom_policy = true # the module's ready-made policy can read every zone in the account

  policy_statements = [
    {
      sid       = "ChangeOnlyOurTwoHosts"
      actions   = ["route53:ChangeResourceRecordSets"]
      resources = [data.aws_route53_zone.main.arn]
      # The app's and Grafana's records plus the TXT ownership records ExternalDNS keeps next to it.
      # The zone's NS, SOA and any other record are out of reach.
      condition = [{
        test     = "ForAllValues:StringLike"
        variable = "route53:ChangeResourceRecordSetsNormalizedRecordNames"
        values   = [local.app_host, "*-${local.app_host}", local.grafana_host, "*-${local.grafana_host}"]
      }]
    },
    {
      sid       = "ReadThisZone"
      actions   = ["route53:ListResourceRecordSets", "route53:ListTagsForResources"]
      resources = [data.aws_route53_zone.main.arn]
    },
    {
      sid       = "FindTheZone" # has no resource-level permissions
      actions   = ["route53:ListHostedZones"]
      resources = ["*"]
    },
  ]

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "external-dns"
      service_account = "external-dns"
    }
  }
}

resource "helm_release" "external_dns" {
  name             = "external-dns"
  namespace        = "external-dns"
  create_namespace = true
  repository       = "https://kubernetes-sigs.github.io/external-dns"
  chart            = "external-dns"
  version          = var.external_dns_chart_version

  values = [yamlencode({
    provider           = { name = "aws" }
    env                = [{ name = "AWS_REGION", value = var.region }]
    sources            = ["ingress"]
    domainFilters      = [var.domain_name]
    policy             = "sync" # also deletes records when the Ingress goes away
    registry           = "txt"  # a TXT record marks what it owns; it never touches the rest
    txtOwnerId         = var.name
    interval           = "1m"
    triggerLoopOnEvent = true
    extraArgs          = ["--zone-id-filter=${data.aws_route53_zone.main.zone_id}"]

    serviceAccount = { name = "external-dns" }
    nodeSelector   = local.system_nodes
    resources      = { requests = { cpu = "25m", memory = "64Mi" }, limits = { memory = "128Mi" } }
  })]

  depends_on = [module.eks, module.external_dns_pod_identity]
}

# --- Argo Rollouts: read-only view of the ALB ----------------------------------
# With --aws-verify-target-group (addons.tf) the controller checks in AWS that a new
# weight or new targets are really live before it removes old pods.
module "argo_rollouts_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12"

  name                 = "${var.name}-argo-rollouts"
  attach_custom_policy = true

  policy_statements = [{
    sid = "VerifyTargetGroups" # Describe calls have no resource-level permissions
    actions = [
      "elasticloadbalancing:DescribeListeners",
      "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeRules",
      "elasticloadbalancing:DescribeTags",
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeTargetHealth",
    ]
    resources = ["*"]
  }]

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "argo-rollouts"
      service_account = "argo-rollouts"
    }
  }
}
