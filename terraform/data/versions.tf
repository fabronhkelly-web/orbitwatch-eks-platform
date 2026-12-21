###############################################################################
# Phase 7: the data stack. Everything that has to outlive a cluster lives here, apart from the
# platform stack that builds and destroys the cluster:
#   backup.tf    Velero's backup bucket (Object Lock), its us-west-2 replica, keys, the kopia key
#   audit.tf     CloudTrail data events for the backup bucket (DR3's evidence)
#   registry.tf  the three ECR repositories (signed images the restored pods name by digest)
#   models.tf    the model bucket (every model, MLflow artifact and catalog snapshot)
# Before phase 7 the last two were in the platform stack and died with every teardown. A full
# cluster loss (docs/dr, DR2) destroys the platform stack only. This stack goes at the very end
# of the project (scripts/p7.sh down).
###############################################################################

terraform {
  required_version = ">= 1.11" # write-only arguments (backup.tf)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.100"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7" # ephemeral random_password
    }
  }

  # Same state bucket as the platform, another key. The bucket name (it contains the account ID)
  # is passed at init: terraform init -backend-config="bucket=$(terraform -chdir=../bootstrap output -raw state_bucket)"
  backend "s3" {
    key          = "orbitwatch/data.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
}
