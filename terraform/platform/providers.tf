provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "orbitwatch-eks-platform"
      ManagedBy = "terraform"
      Stack     = "platform"
    }
  }
}

# Helm talks to the new cluster with a short-lived token from `aws eks get-token`,
# using whatever AWS_PROFILE you're signed in with (SSO). No kubeconfig needed.
provider "helm" {
  kubernetes {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
    }
  }
}

# Public ECR (where the Karpenter chart lives) is always us-east-1
data "aws_ecrpublic_authorization_token" "token" {}

data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

data "aws_caller_identity" "current" {}
