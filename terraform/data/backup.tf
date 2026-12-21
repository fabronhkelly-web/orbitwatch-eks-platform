###############################################################################
# Velero's backups (docs/dr/README.md).
#
#   cluster --Velero role--> orbitwatch-velero-<acct> (us-east-1) --CRR--> orbitwatch-velero-replica-<acct> (us-west-2)
#
# Three layers keep a backup from being destroyed by whoever holds the cluster's credentials:
#   1. IAM: the Velero role (platform stack, backup.tf) may write and delete objects, but not
#      object versions, retention or bucket settings. Deleting an object only adds a delete marker.
#   2. Object Lock, governance mode: no version can be deleted or overwritten for backup_lock_days,
#      by anyone, unless they hold s3:BypassGovernanceRetention and ask for the bypass.
#   3. This bucket policy: only the account's administrators may bypass, or change the lock,
#      lifecycle, replication, versioning or the policy itself, whatever an IAM policy says.
# Governance and not compliance mode: compliance can't be shortened or removed by anyone, the
# root user included, so the lab could never be torn down before the retention ends. The same
# choice, for the same reason, as AWS Backup Vault Lock in the earlier project
# (github.com/fabronhkelly-web/aws-backup-dr-vault-lock). Production: compliance mode, set once
# the retention is agreed, so that even a compromised administrator can't delete backups.
###############################################################################

locals {
  backup_bucket  = "${var.name}-velero-${local.account_id}"
  replica_bucket = "${var.name}-velero-replica-${local.account_id}"
  # Who may change how the backups are protected: the SSO administrators, and root (break-glass)
  backup_admins = ["arn:aws:iam::${local.account_id}:${var.backup_admin_role_pattern}", "arn:aws:iam::${local.account_id}:root"]
  # Bucket and object settings that weaken the protection, and the bypass itself
  protection_actions = [
    "s3:BypassGovernanceRetention",
    "s3:PutBucketObjectLockConfiguration",
    "s3:PutLifecycleConfiguration",
    "s3:PutReplicationConfiguration",
    "s3:PutBucketVersioning",
    "s3:PutBucketPolicy",
    "s3:DeleteBucketPolicy",
  ]
}

# --- Keys: one per region (a KMS key can't be used outside its region) -----------
data "aws_iam_policy_document" "backup_kms" {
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

resource "aws_kms_key" "backup" {
  description             = "${var.name}: Velero backups and the kopia repository key"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy                  = data.aws_iam_policy_document.backup_kms.json
}

resource "aws_kms_alias" "backup" {
  name          = "alias/${var.name}-backup" # the platform stack finds the key by this alias
  target_key_id = aws_kms_key.backup.key_id
}

resource "aws_kms_key" "replica" {
  provider                = aws.replica
  description             = "${var.name}: Velero backup replica"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy                  = data.aws_iam_policy_document.backup_kms.json
}

resource "aws_kms_alias" "replica" {
  provider      = aws.replica
  name          = "alias/${var.name}-backup-replica"
  target_key_id = aws_kms_key.replica.key_id
}

# --- The backup bucket -------------------------------------------------------------
resource "aws_s3_bucket" "backup" {
  #checkov:skip=CKV_AWS_18:Every write, delete and retention change is recorded by CloudTrail data events (audit.tf) instead
  #checkov:skip=CKV2_AWS_62:Nothing reacts to new objects; Velero's own metrics alert on failed and missing backups
  bucket              = local.backup_bucket
  object_lock_enabled = true # only possible when the bucket is created
  force_destroy       = true # lab: scripts/p7.sh down empties it first, with the governance bypass
}

resource "aws_s3_bucket_versioning" "backup" {
  bucket = aws_s3_bucket.backup.id
  versioning_configuration {
    status = "Enabled" # required by Object Lock and by replication
  }
}

resource "aws_s3_bucket_object_lock_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    default_retention {
      mode = "GOVERNANCE"
      days = var.backup_lock_days
    }
  }
  depends_on = [aws_s3_bucket_versioning.backup]
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.backup.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "backup" {
  bucket                  = aws_s3_bucket.backup.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# Velero deletes a backup when its TTL (7 days, the schedule) ends: S3 only adds a delete marker.
# The versions underneath stay locked until their retention ends, then this rule removes them.
resource "aws_s3_bucket_lifecycle_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    id     = "expire-deleted-backups"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = var.backup_lock_days + 1
    }
    expiration {
      expired_object_delete_marker = true
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
  depends_on = [aws_s3_bucket_versioning.backup]
}

data "aws_iam_policy_document" "backup_bucket" {
  for_each = { primary = local.backup_bucket, replica = local.replica_bucket }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = ["arn:aws:s3:::${each.value}", "arn:aws:s3:::${each.value}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # Layer 3: holds even if someone widens the Velero role's policy, or any other role's
  statement {
    sid       = "OnlyAdministratorsWeakenTheProtection"
    effect    = "Deny"
    actions   = local.protection_actions
    resources = ["arn:aws:s3:::${each.value}", "arn:aws:s3:::${each.value}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "ArnNotLike"
      variable = "aws:PrincipalArn"
      values   = local.backup_admins
    }
  }
}

resource "aws_s3_bucket_policy" "backup" {
  bucket     = aws_s3_bucket.backup.id
  policy     = data.aws_iam_policy_document.backup_bucket["primary"].json
  depends_on = [aws_s3_bucket_public_access_block.backup]
}

# --- The replica in us-west-2 --------------------------------------------------------
resource "aws_s3_bucket" "replica" {
  #checkov:skip=CKV_AWS_144:This is the replica: copying it a third time adds cost, not resilience
  #checkov:skip=CKV_AWS_18:A copy nobody writes to but S3 replication; the source's writes are in CloudTrail
  #checkov:skip=CKV2_AWS_62:Nothing reacts to new objects in the replica
  provider            = aws.replica
  bucket              = local.replica_bucket
  object_lock_enabled = true # required to receive locked objects
  force_destroy       = true
}

resource "aws_s3_bucket_versioning" "replica" {
  provider = aws.replica
  bucket   = aws_s3_bucket.replica.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_object_lock_configuration" "replica" {
  provider = aws.replica
  bucket   = aws_s3_bucket.replica.id
  rule {
    default_retention {
      mode = "GOVERNANCE"
      days = var.backup_lock_days # replicated versions keep the source's retention; this covers anything else
    }
  }
  depends_on = [aws_s3_bucket_versioning.replica]
}

resource "aws_s3_bucket_server_side_encryption_configuration" "replica" {
  provider = aws.replica
  bucket   = aws_s3_bucket.replica.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.replica.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "replica" {
  provider                = aws.replica
  bucket                  = aws_s3_bucket.replica.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "replica" {
  provider = aws.replica
  bucket   = aws_s3_bucket.replica.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "replica" {
  provider = aws.replica
  bucket   = aws_s3_bucket.replica.id
  rule {
    id     = "expire-old-versions"
    status = "Enabled"
    filter {}
    # Delete markers are not replicated (below), so a replica version only becomes noncurrent
    # when Velero rewrites the same key; backups the source has deleted stay here until the
    # final teardown. Kept short: the replica is for losing us-east-1, not for history.
    noncurrent_version_expiration {
      noncurrent_days = var.backup_lock_days + 1
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
  depends_on = [aws_s3_bucket_versioning.replica]
}

resource "aws_s3_bucket_policy" "replica" {
  provider   = aws.replica
  bucket     = aws_s3_bucket.replica.id
  policy     = data.aws_iam_policy_document.backup_bucket["replica"].json
  depends_on = [aws_s3_bucket_public_access_block.replica]
}

# --- Replication ---------------------------------------------------------------------
data "aws_iam_policy_document" "replication_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

data "aws_iam_policy_document" "replication" {
  statement {
    sid       = "ReadTheSourceConfiguration"
    actions   = ["s3:GetReplicationConfiguration", "s3:ListBucket"]
    resources = [aws_s3_bucket.backup.arn]
  }
  statement {
    sid = "ReadEachVersionWithItsLock"
    actions = [
      "s3:GetObjectVersionForReplication",
      "s3:GetObjectVersionAcl",
      "s3:GetObjectVersionTagging",
      "s3:GetObjectRetention",
      "s3:GetObjectLegalHold",
    ]
    resources = ["${aws_s3_bucket.backup.arn}/*"]
  }
  statement {
    sid       = "WriteTheReplica" # no ReplicateDelete: delete markers stay in the source
    actions   = ["s3:ReplicateObject", "s3:ReplicateTags"]
    resources = ["${aws_s3_bucket.replica.arn}/*"]
  }
  statement {
    sid       = "DecryptTheSource"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.backup.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${var.region}.amazonaws.com"]
    }
  }
  statement {
    sid       = "EncryptTheReplica"
    actions   = ["kms:Encrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.replica.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${var.replica_region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "replication" {
  name               = "${var.name}-backup-replication"
  assume_role_policy = data.aws_iam_policy_document.replication_trust.json
}

resource "aws_iam_role_policy" "replication" {
  name   = "replicate-backups"
  role   = aws_iam_role.replication.id
  policy = data.aws_iam_policy_document.replication.json
}

resource "aws_s3_bucket_replication_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id
  role   = aws_iam_role.replication.arn

  rule {
    id     = "everything-to-${var.replica_region}"
    status = "Enabled"
    filter {}

    # An attacker's (or Velero's) delete marker in the source doesn't hide the replica's copy
    delete_marker_replication {
      status = "Disabled"
    }

    source_selection_criteria {
      sse_kms_encrypted_objects {
        status = "Enabled"
      }
    }

    destination {
      bucket        = aws_s3_bucket.replica.arn
      storage_class = "STANDARD"
      encryption_configuration {
        replica_kms_key_id = aws_kms_key.replica.arn
      }
    }
  }

  depends_on = [aws_s3_bucket_versioning.backup, aws_s3_bucket_versioning.replica, aws_iam_role_policy.replication]
}

# --- The kopia repository key ---------------------------------------------------------
# Velero's file-system backups (kopia) are encrypted with this password before they leave the
# node. Velero's default is a fixed, public one. This key lives here, outside the cluster: a
# rebuilt cluster needs the same one to read the old repository. External Secrets copies it to
# velero/velero-repo-credentials (platform stack, backup.tf).
resource "aws_secretsmanager_secret" "kopia" {
  #checkov:skip=CKV2_AWS_57:Not rotated: kopia encrypts its repository with it, so a new value would lock Velero out of every existing backup
  name                    = "${var.name}/velero-repository-password" # External Secrets may read orbitwatch/*
  description             = "kopia repository password for Velero's file-system backups"
  kms_key_id              = aws_kms_key.backup.arn
  recovery_window_in_days = 0 # lab: the final teardown deletes it at once
}

ephemeral "random_password" "kopia" {
  length  = 48
  special = false
}

# Write-only: the value never reaches the plan or the state
resource "aws_secretsmanager_secret_version" "kopia" {
  secret_id                = aws_secretsmanager_secret.kopia.id
  secret_string_wo         = ephemeral.random_password.kopia.result
  secret_string_wo_version = 1
}
