locals {
  name       = var.project
  eks_name   = "${var.project}-eks"
  account    = data.aws_caller_identity.current.account_id
  azs        = slice(data.aws_availability_zones.available.names, 0, var.network.az_count)
  metric_ns  = var.observability.metric_namespace
  retention  = var.observability.log_retention_days
  partition  = data.aws_partition.current.partition
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy"
}

# One sandbox VPC shared by both applications, built from your modules.
#   public subnets : NAT gateway only (nothing else is public)
#   private subnets: EKS nodes, RDS, EC2 monolith
module "vpc" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/vpc?ref=v1.3.0"

  vpc_name = "${local.name}-vpc"
  vpc_cidr = var.network.vpc_cidr
}

module "internet_gateway" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/internet-gateway?ref=v1.3.0"

  name   = "${local.name}-igw"
  vpc_id = module.vpc.vpc_id
}

module "public_subnets" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/subnet?ref=v1.3.0"

  name                    = "${local.name}-public"
  vpc_id                  = module.vpc.vpc_id
  cidr_blocks             = var.network.public_subnet_cidrs
  azs                     = local.azs
  map_public_ip_on_launch = false
  subnet_tags             = { "kubernetes.io/role/elb" = "1" }
}

module "private_subnets" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/subnet?ref=v1.3.0"

  name        = "${local.name}-private"
  vpc_id      = module.vpc.vpc_id
  cidr_blocks = var.network.private_subnet_cidrs
  azs         = local.azs
  subnet_tags = { "kubernetes.io/role/internal-elb" = "1" }
}

module "nat_eip" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/elastic-ip?ref=v1.3.0"

  name = "${local.name}-nat"
}

module "nat_gateway" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/nat-gateway?ref=v1.3.0"

  name          = "${local.name}-nat"
  allocation_id = module.nat_eip.allocation_id
  subnet_id     = module.public_subnets.subnet_ids[0]

  depends_on = [module.internet_gateway]
}

module "public_route_table" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/route-table?ref=v1.3.0"

  name       = "${local.name}-public"
  vpc_id     = module.vpc.vpc_id
  routes     = [{ cidr_block = "0.0.0.0/0", gateway_id = module.internet_gateway.internet_gateway_id }]
  subnet_ids = module.public_subnets.subnet_ids
}

module "private_route_table" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/route-table?ref=v1.3.0"

  name       = "${local.name}-private"
  vpc_id     = module.vpc.vpc_id
  routes     = [{ cidr_block = "0.0.0.0/0", nat_gateway_id = module.nat_gateway.nat_gateway_id }]
  subnet_ids = module.private_subnets.subnet_ids
}
