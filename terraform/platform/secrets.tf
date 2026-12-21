###############################################################################
# Secrets: the admin key lives in AWS Secrets Manager under its own KMS key.
# External Secrets Operator copies it into the cluster and keeps it up to date.
###############################################################################

data "aws_iam_policy_document" "secrets_kms" {
  #checkov:skip=CKV_AWS_109:Key policy: "*" means this key only, and access is delegated to IAM in this account
  #checkov:skip=CKV_AWS_111:Key policy: "*" means this key only, and access is delegated to IAM in this account
  #checkov:skip=CKV_AWS_356:Key policy: "*" means this key only, and access is delegated to IAM in this account
  statement {
    sid       = "AccountAdministersTheKeyThroughIAM"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
}

resource "aws_kms_key" "secrets" {
  description             = "${var.name}: Secrets Manager"
  enable_key_rotation     = true
  deletion_window_in_days = 7 # the minimum; a key waiting for deletion costs nothing
  policy                  = data.aws_iam_policy_document.secrets_kms.json
}

resource "aws_kms_alias" "secrets" {
  name          = "alias/${var.name}-secrets"
  target_key_id = aws_kms_key.secrets.key_id
}

resource "aws_secretsmanager_secret" "admin_key" {
  #checkov:skip=CKV2_AWS_57:Rotated with scripts/p3.sh secret-rotate; a rotation Lambda is out of scope for the lab
  name        = "${var.name}/admin-key"
  description = "X-API-Key for POST /admin/refresh"
  kms_key_id  = aws_kms_key.secrets.arn

  # Trade-off: 0 deletes the secret at once, with no way back. The default (30 days) protects
  # against mistakes but keeps the name reserved, so the next `apply` after a teardown would
  # fail. Production should keep the recovery window.
  recovery_window_in_days = 0
}

# Ephemeral + write-only: the value goes to Secrets Manager and never into the state or plan
ephemeral "random_password" "admin_key" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret_version" "admin_key" {
  secret_id                = aws_secretsmanager_secret.admin_key.id
  secret_string_wo         = ephemeral.random_password.admin_key.result
  secret_string_wo_version = 1 # only a change here writes again, so later rotations are left alone
}

module "external_secrets_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12"

  name                 = "${var.name}-external-secrets"
  attach_custom_policy = true # the module's ready-made policy can list every secret in the account

  policy_statements = [
    {
      sid     = "ReadOrbitwatchSecrets"
      actions = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      resources = [
        "arn:aws:secretsmanager:${var.region}:${data.aws_caller_identity.current.account_id}:secret:${var.name}/*",
      ]
    },
    {
      sid       = "DecryptThem" # the platform's secrets, and Velero's kopia key (data stack, kept between clusters)
      actions   = ["kms:Decrypt"]
      resources = [aws_kms_key.secrets.arn, data.aws_kms_alias.backup.target_key_arn]
      condition = [{
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["secretsmanager.${var.region}.amazonaws.com"]
      }]
    },
  ]

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "external-secrets"
      service_account = "external-secrets"
    }
  }
}

resource "helm_release" "external_secrets" {
  name             = "external-secrets"
  namespace        = "external-secrets"
  create_namespace = true
  repository       = "https://charts.external-secrets.io"
  chart            = "external-secrets"
  version          = var.external_secrets_chart_version

  values = [yamlencode({
    serviceAccount = { name = "external-secrets" }
    nodeSelector   = local.system_nodes
    resources      = { requests = { cpu = "25m", memory = "64Mi" }, limits = { memory = "256Mi" } }

    webhook = {
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "10m", memory = "48Mi" }, limits = { memory = "128Mi" } }
    }
    certController = {
      nodeSelector = local.system_nodes
      resources    = { requests = { cpu = "10m", memory = "64Mi" }, limits = { memory = "256Mi" } }
    }
  })]

  depends_on = [module.eks, module.external_secrets_pod_identity]
}
