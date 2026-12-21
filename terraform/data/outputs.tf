# Bucket names and URLs contain the account ID: scripts/p7.sh masks them on screen
output "backup_bucket" {
  value = aws_s3_bucket.backup.bucket
}

output "replica_bucket" {
  value = aws_s3_bucket.replica.bucket
}

output "replica_region" {
  value = var.replica_region
}

output "backup_lock_days" {
  value = var.backup_lock_days
}

output "audit_bucket" {
  value = aws_s3_bucket.audit.bucket
}

output "audit_log_group" {
  value = aws_cloudwatch_log_group.audit.name
}

output "trail_name" {
  value = aws_cloudtrail.backup.name
}

output "kopia_secret" {
  value = aws_secretsmanager_secret.kopia.name
}

output "ml_bucket" {
  value = aws_s3_bucket.ml.bucket
}

output "ecr_repository_urls" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}
