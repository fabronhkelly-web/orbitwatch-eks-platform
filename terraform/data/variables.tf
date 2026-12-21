variable "region" {
  description = "The cluster's region. Must match the backend block in versions.tf."
  type        = string
  default     = "us-east-1"
}

variable "replica_region" {
  description = "Where the backup bucket is replicated to (S3 Cross-Region Replication)."
  type        = string
  default     = "us-west-2"
}

variable "name" {
  description = "Prefix for everything in this stack; the platform stack's var.name."
  type        = string
  default     = "orbitwatch"
}

variable "backup_lock_days" {
  description = <<-EOT
    Object Lock retention (governance mode) for every backup object version. Long enough to notice
    a deletion over a weekend and restore; short so stale backups don't pile up. A version can't be
    deleted or overwritten before then, except by a principal with s3:BypassGovernanceRetention
    (only the account's administrators: see the bucket policy in backup.tf).
  EOT
  type        = number
  default     = 7
}

variable "backup_admin_role_pattern" {
  description = "IAM role ARN pattern (IAM Identity Center admin role) that may bypass governance retention and change the backup buckets' protection. Everyone else is denied by the bucket policy."
  type        = string
  default     = "role/aws-reserved/sso.amazonaws.com/*AWSReservedSSO_AdministratorAccess_*"
}
