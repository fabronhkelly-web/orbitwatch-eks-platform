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
  value = aws_ecr_repository.app.repository_url
}

output "karpenter_node_role" {
  value = module.karpenter.node_iam_role_name
}

output "kubernetes_version" {
  value = module.eks.cluster_version
}
