###############################################################################
# Who wrote, deleted or tried to delete a backup: CloudTrail data events for the backup bucket.
# The account had no trail before phase 7 (checked 2026-12-21: describe-trails is empty). This
# one records only write calls on the backup bucket's objects, the refused ones included, so it
# costs cents ($0.10 per 100,000 events). It goes to S3 (the record) and CloudWatch Logs (to
# query: scripts/p7.sh dr3). It lives in this stack so the evidence outlives the cluster.
# Account-wide management events belong to a landing zone's organization trail
# (github.com/fabronhkelly-web/aws-landing-zone-nist), not to one workload.
###############################################################################

locals {
  trail_name     = "${var.name}-backup-audit"
  trail_arn      = "arn:aws:cloudtrail:${var.region}:${local.account_id}:trail/${local.trail_name}"
  audit_bucket   = "${var.name}-audit-${local.account_id}"
  audit_log_name = "/${var.name}/backup-audit"
}

# --- Key: CloudTrail and CloudWatch Logs encrypt with it ----------------------------
data "aws_iam_policy_document" "audit_kms" {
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
  statement {
    sid       = "CloudTrailEncryptsThisTrailsLogs"
    actions   = ["kms:GenerateDataKey*"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:aws:cloudtrail:arn"
      values   = ["arn:aws:cloudtrail:*:${local.account_id}:trail/*"]
    }
  }
  statement {
    sid       = "CloudTrailDescribesTheKey"
    actions   = ["kms:DescribeKey"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
  statement {
    sid       = "CloudWatchLogsEncryptsThisLogGroup"
    actions   = ["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["logs.${var.region}.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values   = ["arn:aws:logs:${var.region}:${local.account_id}:log-group:${local.audit_log_name}"]
    }
  }
}

resource "aws_kms_key" "audit" {
  description             = "${var.name}: backup audit trail"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy                  = data.aws_iam_policy_document.audit_kms.json
}

resource "aws_kms_alias" "audit" {
  name          = "alias/${var.name}-audit"
  target_key_id = aws_kms_key.audit.key_id
}

# --- Where CloudTrail delivers --------------------------------------------------------
resource "aws_s3_bucket" "audit" {
  #checkov:skip=CKV_AWS_144:A lab's audit copy; the trail's log file validation detects a changed or deleted file
  #checkov:skip=CKV_AWS_18:This is the log bucket: logging it would log the logging
  #checkov:skip=CKV2_AWS_62:Nothing reacts to new log files; CloudWatch Logs is where they are read
  bucket        = local.audit_bucket
  force_destroy = true # lab: the final teardown removes the record too
}

resource "aws_s3_bucket_versioning" "audit" {
  bucket = aws_s3_bucket.audit.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.audit.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "audit" {
  bucket                  = aws_s3_bucket.audit.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "audit" {
  bucket = aws_s3_bucket.audit.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id
  rule {
    id     = "keep-30-days"
    status = "Enabled"
    filter {}
    expiration {
      days = 30
    }
    noncurrent_version_expiration {
      noncurrent_days = 1
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
  depends_on = [aws_s3_bucket_versioning.audit]
}

resource "aws_s3_bucket_policy" "audit" {
  bucket = aws_s3_bucket.audit.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "CloudTrailChecksTheAcl"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:GetBucketAcl"
        Resource  = aws_s3_bucket.audit.arn
        Condition = { StringEquals = { "aws:SourceArn" = local.trail_arn } }
      },
      {
        Sid       = "CloudTrailWritesThisTrailOnly"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.audit.arn}/AWSLogs/${local.account_id}/*"
        Condition = { StringEquals = { "aws:SourceArn" = local.trail_arn, "s3:x-amz-acl" = "bucket-owner-full-control" } }
      },
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.audit.arn, "${aws_s3_bucket.audit.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
    ]
  })
  depends_on = [aws_s3_bucket_public_access_block.audit]
}

# --- CloudWatch Logs: where the events are queried --------------------------------------
resource "aws_cloudwatch_log_group" "audit" {
  #checkov:skip=CKV_AWS_338:A lab keeps 30 days; the S3 copy is the longer record. Production: a year or more
  name              = local.audit_log_name
  retention_in_days = 30
  kms_key_id        = aws_kms_key.audit.arn
}

data "aws_iam_policy_document" "trail_logs_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }
}

resource "aws_iam_role" "trail_logs" {
  name               = "${var.name}-backup-audit-logs"
  assume_role_policy = data.aws_iam_policy_document.trail_logs_trust.json
}

resource "aws_iam_role_policy" "trail_logs" {
  name = "deliver-to-one-log-group"
  role = aws_iam_role.trail_logs.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "${aws_cloudwatch_log_group.audit.arn}:log-stream:*"
    }]
  })
}

# --- The trail ---------------------------------------------------------------------------
resource "aws_cloudtrail" "backup" {
  #checkov:skip=CKV_AWS_67:Records data events for one us-east-1 bucket only; a multi-region trail is the landing zone's job
  #checkov:skip=CKV_AWS_252:Nobody subscribes to new log files; CloudWatch Logs is where they are read
  name                          = local.trail_name
  s3_bucket_name                = aws_s3_bucket.audit.id
  kms_key_id                    = aws_kms_key.audit.arn
  enable_log_file_validation    = true # a digest file per hour: a changed or deleted log file shows
  is_multi_region_trail         = false
  include_global_service_events = false
  cloud_watch_logs_group_arn    = "${aws_cloudwatch_log_group.audit.arn}:*"
  cloud_watch_logs_role_arn     = aws_iam_role.trail_logs.arn

  # Write calls on the backup bucket's objects (PutObject, DeleteObject, DeleteObjectVersion,
  # PutObjectRetention...), the refused ones included. No management events, no reads
  advanced_event_selector {
    name = "Writes and deletes of backup objects"
    field_selector {
      field  = "eventCategory"
      equals = ["Data"]
    }
    field_selector {
      field  = "resources.type"
      equals = ["AWS::S3::Object"]
    }
    field_selector {
      field       = "resources.ARN"
      starts_with = ["${aws_s3_bucket.backup.arn}/"]
    }
    field_selector {
      field  = "readOnly"
      equals = ["false"]
    }
  }

  depends_on = [aws_s3_bucket_policy.audit, aws_iam_role_policy.trail_logs]
}
