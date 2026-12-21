###############################################################################
# The image registries (until phase 6 in the platform stack: ecr.tf and ml.tf).
# Restored pods name their images by digest (Kyverno pins every pod to the digest it verified),
# and the signatures are OCI referrers next to them. A rebuild from Git would produce new
# digests: the backups would point at images that no longer exist. So the images outlive the cluster.
###############################################################################

locals {
  # The API; training and MLflow; the scorer. The platform stack finds them by these names
  repositories = toset([var.name, "${var.name}-ml", "${var.name}-anomaly"])
}

resource "aws_ecr_repository" "this" {
  for_each             = local.repositories
  name                 = each.value
  image_tag_mutability = "IMMUTABLE" # a tag (git SHA) always means the same image
  force_delete         = true        # lab: the final teardown removes images too

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS" # AWS-managed key for ECR
  }
}

resource "aws_ecr_lifecycle_policy" "this" {
  for_each   = aws_ecr_repository.this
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
