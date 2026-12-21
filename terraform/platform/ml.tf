###############################################################################
# Phase 6: the orbit-anomaly model: who may read and write which prefix of the model bucket.
# The bucket, its key and the image registries are in the data stack (terraform/data/models.tf
# and registry.tf) since phase 7, so a model and the images outlive the cluster. Here:
#   data/    catalog snapshots (CronJob orbitwatch-ml-data), read by training and the scorer
#   mlflow/  MLflow's artifacts: every run's model, reference, card and signed manifest
# MLflow's own database is SQLite on an emptyDir: Velero backs it up (file-system backup,
# docs/dr), and scripts/mlflow-restore.sh can still rebuild it from the manifests in mlflow/.
###############################################################################

# --- Who may do what -----------------------------------------------------------
# Per ServiceAccount in the orbitwatch namespace: the prefixes it reads, the prefixes it writes
locals {
  ml_access = {
    mlflow              = { read = ["mlflow"], write = ["mlflow"] } # the artifact proxy; also the restore Job
    orbitwatch-ml-train = { read = ["data"], write = [] }           # models go through MLflow, never straight to S3
    orbitwatch-ml-data  = { read = ["data"], write = ["data"] }
    orbitwatch-anomaly  = { read = ["mlflow", "data"], write = [] } # the pinned model and the catalog
  }
}

module "ml_pod_identity" {
  source   = "terraform-aws-modules/eks-pod-identity/aws"
  version  = "~> 1.12"
  for_each = local.ml_access

  name                 = "${var.name}-${trimprefix(each.key, "orbitwatch-")}"
  attach_custom_policy = true

  policy_statements = concat(
    [
      {
        sid       = "ListOwnPrefixes"
        actions   = ["s3:ListBucket"]
        resources = [data.aws_s3_bucket.ml.arn]
        condition = [{
          test     = "StringLike"
          variable = "s3:prefix"
          values   = flatten([for p in each.value.read : [p, "${p}/*"]])
        }]
      },
      {
        sid       = "ReadObjects"
        actions   = ["s3:GetObject", "s3:GetObjectVersion"]
        resources = [for p in each.value.read : "${data.aws_s3_bucket.ml.arn}/${p}/*"]
      },
      {
        sid       = "UseTheKey"
        actions   = length(each.value.write) > 0 ? ["kms:Decrypt", "kms:GenerateDataKey"] : ["kms:Decrypt"]
        resources = [data.aws_kms_alias.ml.target_key_arn]
        condition = [{
          test     = "StringEquals"
          variable = "kms:ViaService"
          values   = ["s3.${var.region}.amazonaws.com"]
        }]
      },
    ],
    length(each.value.write) == 0 ? [] : [{
      sid       = "WriteObjects"
      actions   = ["s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
      resources = [for p in each.value.write : "${data.aws_s3_bucket.ml.arn}/${p}/*"]
    }],
  )

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "orbitwatch"
      service_account = each.key
    }
  }
}

# --- CI ----------------------------------------------------------------------
# The bootstrap stack's CI role may push only the API image. While the platform is up it may
# also push the two ML images (ml-ci.yml) and, for model-release.yml, read the models and write
# one thing: the signature bundle next to a manifest. It can't change a model or a manifest.
# Removed with the platform; the bootstrap stack's own policy is untouched.
data "aws_iam_role" "github_ci" {
  name = "${var.name}-github-ci"
}

resource "aws_iam_role_policy" "github_ci_ml" {
  name = "${var.name}-ml"
  role = data.aws_iam_role.github_ci.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EcrPushPullMlImages"
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:CompleteLayerUpload",
          "ecr:DescribeImages",
          "ecr:GetDownloadUrlForLayer",
          "ecr:InitiateLayerUpload",
          "ecr:PutImage",
          "ecr:UploadLayerPart",
        ]
        Resource = [for r in data.aws_ecr_repository.ml : r.arn]
      },
      {
        Sid      = "ReadModels"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${data.aws_s3_bucket.ml.arn}/mlflow/*"
      },
      {
        Sid      = "WriteSignatureBundlesOnly"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${data.aws_s3_bucket.ml.arn}/mlflow/*/serving/manifest.sigstore.json"
      },
      {
        Sid      = "UseTheKey"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = data.aws_kms_alias.ml.target_key_arn
        Condition = {
          StringEquals = { "kms:ViaService" = "s3.${var.region}.amazonaws.com" }
        }
      },
    ]
  })
}
