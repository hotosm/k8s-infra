module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.0"

  name               = "k8s-infra-${var.environment}"
  cidr               = local.vpc_cidr
  enable_nat_gateway = true
  single_nat_gateway = true

  azs             = local.azs
  private_subnets = [for k, v in local.azs : cidrsubnet(local.vpc_cidr, 4, k)]
  public_subnets  = [for k, v in local.azs : cidrsubnet(local.vpc_cidr, 8, k + 64)]

  # Tagging required for Karpenter and EKS discovery
  tags = {
    "karpenter.sh/discovery"                                = "${local.cluster_prefix}-cluster"
    "kubernetes.io/cluster/${local.cluster_prefix}-cluster" = "owned"
  }

  private_subnet_tags = {
    "karpenter.sh/discovery"                                = "${local.cluster_prefix}-cluster"
    "kubernetes.io/role/internal-elb"                       = "1"
    "kubernetes.io/cluster/${local.cluster_prefix}-cluster" = "owned"
  }

  public_subnet_tags = {
    "karpenter.sh/discovery"                                = "${local.cluster_prefix}-cluster"
    "kubernetes.io/role/elb"                                = "1"
    "kubernetes.io/cluster/${local.cluster_prefix}-cluster" = "owned"
  }
}

# Send S3 traffic through this endpoint instead of the NAT
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = {
    Name = "k8s-infra-${var.environment}-s3"
  }
}
