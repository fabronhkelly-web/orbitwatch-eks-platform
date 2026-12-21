###############################################################################
# The model bucket (phase 6; until phase 7 in the platform stack's ml.tf):
#   data/    catalog snapshots, read by training and the scorer
#   mlflow/  MLflow's artifacts: every run's model, reference, card and signed manifest
# Git pins a model by its path and manifest digest here. Velero restores MLflow's registry
# (SQLite), which points at these artifacts: both have to survive a cluster loss together.
# Who may read and write which prefix is in the platform stack (ml.tf), next to the pods.
###############################################################################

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
      identifiers = ["arn:aws:iam::${local.account_id}:root"]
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
  name          = "alias/${var.name}-ml" # the platform stack finds the key by this alias
  target_key_id = aws_kms_key.ml.key_id
}

resource "aws_s3_bucket" "ml" {
  #checkov:skip=CKV_AWS_144:Not replicated: every model can be retrained from public data, and the pinned one is re-released by Git
  #checkov:skip=CKV_AWS_18:Access logging for a single-user lab bucket; the scorer's digest check is what detects a changed object
  #checkov:skip=CKV2_AWS_62:Nothing reacts to new objects; the scorer reads only what Git pins
  bucket        = "${var.name}-mlflow-${local.account_id}"
  force_destroy = true # lab: the final teardown empties it, every version included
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
