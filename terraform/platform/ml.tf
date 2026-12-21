###############################################################################
# Phase 6: the orbit-anomaly model.
# One S3 bucket holds everything the model needs and nothing else:
#   data/    catalog snapshots (CronJob orbitwatch-ml-data), read by training and the scorer
#   mlflow/  MLflow's artifacts: every run's model, reference, card and signed manifest
# MLflow's own database is SQLite on an emptyDir (no PersistentVolume): it can be rebuilt from
# the manifests in mlflow/ (scripts/mlflow-restore.sh). Each pod gets only the prefix it needs.
###############################################################################

locals {
  ml_bucket = "${var.name}-mlflow-${data.aws_caller_identity.current.account_id}"
  ml_repos  = ["${var.name}-ml", "${var.name}-anomaly"] # training + MLflow, the scorer
}

# --- Images ------------------------------------------------------------------
resource "aws_ecr_repository" "ml" {
  for_each             = toset(local.ml_repos)
  name                 = each.value
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true # lab: teardown removes images too

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
  }
}

resource "aws_ecr_lifecycle_policy" "ml" {
  for_each   = aws_ecr_repository.ml
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the 30 most recent images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 30 }
      action       = { type = "expire" }
    }]
  })
}

# --- Key ---------------------------------------------------------------------
data "aws_iam_policy_document" "ml_kms" {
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

resource "aws_kms_key" "ml" {
  description             = "${var.name}: model bucket"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy                  = data.aws_iam_policy_document.ml_kms.json
}

resource "aws_kms_alias" "ml" {
  name          = "alias/${var.name}-ml"
  target_key_id = aws_kms_key.ml.key_id
}

# --- Bucket ------------------------------------------------------------------
resource "aws_s3_bucket" "ml" {
  #checkov:skip=CKV_AWS_144:Cross-region replication is not worth it for a lab: every model can be retrained from public data
  #checkov:skip=CKV_AWS_18:Access logging for a single-user lab bucket; the scorer's digest check is what detects a changed object
  #checkov:skip=CKV2_AWS_62:Nothing reacts to new objects; the scorer reads only what Git pins
  bucket        = local.ml_bucket
  force_destroy = true # lab: teardown empties it, every version included (scripts/teardown.sh checks it is gone)
}

resource "aws_s3_bucket_versioning" "ml" {
  bucket = aws_s3_bucket.ml.id
  versioning_configuration {
    status = "Enabled" # a changed or deleted model can be put back (scripts/p6.sh tamper)
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "ml" {
  bucket = aws_s3_bucket.ml.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.ml.arn
    }
    bucket_key_enabled = true # one KMS call per object per session, not per request
  }
}

resource "aws_s3_bucket_public_access_block" "ml" {
  bucket                  = aws_s3_bucket.ml.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "ml" {
  bucket = aws_s3_bucket.ml.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "ml" {
  bucket = aws_s3_bucket.ml.id

  rule {
    id     = "abort-incomplete-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  # Catalog snapshots: a week is enough to retrain and to compare
  rule {
    id     = "data-snapshots"
    status = "Enabled"
    filter {
      prefix = "data/"
    }
    expiration {
      days = 7
    }
    noncurrent_version_expiration {
      noncurrent_days = 1
    }
  }

  # Models are kept; replaced or deleted copies for 30 days, long enough to notice and restore
  rule {
    id     = "mlflow-versions"
    status = "Enabled"
    filter {
      prefix = "mlflow/"
    }
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
}

resource "aws_s3_bucket_policy" "ml" {
  bucket = aws_s3_bucket.ml.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.ml.arn, "${aws_s3_bucket.ml.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.ml]
}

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
        resources = [aws_s3_bucket.ml.arn]
        condition = [{
          test     = "StringLike"
          variable = "s3:prefix"
          values   = flatten([for p in each.value.read : [p, "${p}/*"]])
        }]
      },
      {
        sid       = "ReadObjects"
        actions   = ["s3:GetObject", "s3:GetObjectVersion"]
        resources = [for p in each.value.read : "${aws_s3_bucket.ml.arn}/${p}/*"]
      },
      {
        sid       = "UseTheKey"
        actions   = length(each.value.write) > 0 ? ["kms:Decrypt", "kms:GenerateDataKey"] : ["kms:Decrypt"]
        resources = [aws_kms_key.ml.arn]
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
      resources = [for p in each.value.write : "${aws_s3_bucket.ml.arn}/${p}/*"]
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
        Resource = [for r in aws_ecr_repository.ml : r.arn]
      },
      {
        Sid      = "ReadModels"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${aws_s3_bucket.ml.arn}/mlflow/*"
      },
      {
        Sid      = "WriteSignatureBundlesOnly"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${aws_s3_bucket.ml.arn}/mlflow/*/serving/manifest.sigstore.json"
      },
      {
        Sid      = "UseTheKey"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.ml.arn
        Condition = {
          StringEquals = { "kms:ViaService" = "s3.${var.region}.amazonaws.com" }
        }
      },
    ]
  })
}
