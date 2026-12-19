locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 3)
}

# 3 AZs so Karpenter can find Spot capacity; one NAT gateway to keep the lab cheap
# (production: one NAT per AZ).
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.21"

  name = "${var.name}-vpc"
  cidr = var.vpc_cidr
  azs  = local.azs

  public_subnets  = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 8, i)]     # /24s for load balancers
  private_subnets = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i + 1)] # /20s for nodes and pods

  enable_nat_gateway   = true
  single_nat_gateway   = true
  enable_dns_hostnames = true

  # Flow logs for the network (AU-12); short retention for a lab
  enable_flow_log                                 = true
  create_flow_log_cloudwatch_log_group            = true
  create_flow_log_cloudwatch_iam_role             = true
  flow_log_cloudwatch_log_group_retention_in_days = 7
  flow_log_max_aggregation_interval               = 600

  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1 # where the AWS Load Balancer Controller puts internet-facing ALBs (phase 3)
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
    "karpenter.sh/discovery"          = var.name # where Karpenter launches nodes
  }
}
