terraform {
  # 1.11+ because the rds module keeps the password write-only (out of state).
  required_version = ">= 1.11.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0, < 7.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.7"
    }
  }

  # Sandbox default: local state. For shared use, switch to an S3 backend with locking.
  # backend "s3" {}
}

provider "aws" {
  region = var.region

  default_tags {
    tags = merge({
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
      Purpose     = "observability-training"
    }, var.tags)
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_availability_zones" "available" {
  state = "available"
  # Zones where EKS can't place its control plane (e.g. use1-az3 in us-east-1).
  exclude_zone_ids = var.network.exclude_zone_ids
}
