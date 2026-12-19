# Long-lived resources that must survive `terraform destroy` of infra/:
#
#   ECR repositories      images outlive the cluster; CI can push while it is down
#   GitHub OIDC provider  one per account; both CI roles trust it
#   CI image-push role    what GitHub Actions uses to push images (main only)
#
# Cost: cents a month (ECR storage). Apply once after bootstrap/, before infra/.
# Never part of the daily create/destroy cycle.
terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.59.0, < 7.0.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # Same bucket and lock table as infra/ (backend.hcl), different key.
  backend "s3" {
    key     = "shared/terraform.tfstate"
    encrypt = true
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = var.project_name
      Stack     = "shared"
      ManagedBy = "terraform"
    }
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  partition    = data.aws_partition.current.partition
  registry_url = "${local.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
}
