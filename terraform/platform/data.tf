###############################################################################
# What this stack uses from the data stack (terraform/data), found by name. The data stack
# holds what must outlive a cluster: images, models, backups and their keys. Apply it first:
#   scripts/p7.sh rebuild plans both. Until phase 6 the images and the model bucket were here,
#   and every teardown deleted them.
###############################################################################

data "aws_ecr_repository" "app" {
  name = var.name
}

data "aws_ecr_repository" "ml" {
  for_each = toset(["${var.name}-ml", "${var.name}-anomaly"]) # training + MLflow, the scorer
  name     = each.value
}

data "aws_s3_bucket" "ml" {
  bucket = "${var.name}-mlflow-${data.aws_caller_identity.current.account_id}"
}

data "aws_kms_alias" "ml" {
  name = "alias/${var.name}-ml"
}

data "aws_s3_bucket" "backup" {
  bucket = "${var.name}-velero-${data.aws_caller_identity.current.account_id}"
}

data "aws_kms_alias" "backup" {
  name = "alias/${var.name}-backup"
}

data "aws_secretsmanager_secret" "kopia" {
  name = "${var.name}/velero-repository-password"
}
