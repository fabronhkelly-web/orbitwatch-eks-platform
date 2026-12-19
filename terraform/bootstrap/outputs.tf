output "state_bucket" {
  description = "Pass to the platform stack: terraform init -backend-config=\"bucket=<this>\""
  value       = aws_s3_bucket.state.id
}

output "github_ci_role_arn" {
  description = "Set as the GitHub Actions repository variable AWS_ROLE_ARN."
  value       = aws_iam_role.github_ci.arn
}
