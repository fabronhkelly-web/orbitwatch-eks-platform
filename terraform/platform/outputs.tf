output "cluster_name" {
  value = module.eks.cluster_name
}

output "region" {
  value = var.region
}

output "configure_kubectl" {
  description = "Run this to point kubectl at the cluster."
  value       = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}"
}

output "ecr_repository_url" {
  value = data.aws_ecr_repository.app.repository_url
}

output "karpenter_node_role" {
  value = module.karpenter.node_iam_role_name
}

output "kubernetes_version" {
  value = module.eks.cluster_version
}

output "app_host" {
  value = local.app_host
}

output "grafana_host" {
  value = local.grafana_host
}

output "alerts_topic" {
  value = aws_sns_topic.alerts.name
}

output "hosted_zone_id" {
  value = data.aws_route53_zone.main.zone_id
}

# From the validation resource, so the ARN is only available once the certificate is issued
output "certificate_arn" {
  value = aws_acm_certificate_validation.app.certificate_arn
}

output "admin_key_secret" {
  value = aws_secretsmanager_secret.admin_key.name
}

output "fis_spot_template" {
  description = "FIS experiment template for game day 2"
  value       = aws_fis_experiment_template.spot_interruption.id
}

output "ml_bucket" {
  description = "Models, MLflow artifacts and catalog snapshots (ml.tf). Contains the account ID."
  value       = data.aws_s3_bucket.ml.bucket
}

output "ml_ecr_repository_urls" {
  value = { for k, r in data.aws_ecr_repository.ml : k => r.repository_url }
}

output "backup_bucket" {
  description = "Velero's backup bucket (data stack). Contains the account ID."
  value       = data.aws_s3_bucket.backup.bucket
}
