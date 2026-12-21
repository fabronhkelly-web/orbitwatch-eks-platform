locals {
  tags = {
    Project   = "orbitwatch-eks-platform"
    ManagedBy = "terraform"
    Stack     = "data"
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = local.tags
  }
}

# The backup replica's region: a copy outside the blast radius of the cluster's region
provider "aws" {
  alias  = "replica"
  region = var.replica_region
  default_tags {
    tags = local.tags
  }
}

data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
}
