###############################################################################
# Terraform + provider version pinning, and the S3 remote state backend.
###############################################################################

terraform {
  # 1.5.7+ required by the EKS module; 1.9+ required for the cross-variable
  # validation rules used in variables.tf.
  required_version = ">= 1.9.0"

  required_providers {
    # EKS module v21 requires >= 6.59; VPC module v6 requires >= 6.28.
    # Upper bound guards against provider v7 breaking changes.
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.59.0, < 7.0.0"
    }
    # Used to derive GitHub's OIDC issuer certificate thumbprint at plan time
    # instead of hardcoding a value that AWS rotates.
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    # Generates the Amazon MQ initial admin password.
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    # Transitive requirement of the EKS module (addon/node group sequencing).
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
  }

  #############################################################################
  # REMOTE STATE BACKEND  —  partial configuration
  #
  # IMPORTANT: Terraform backend blocks CANNOT reference variables, locals, or
  # any interpolation. `bucket = var.state_bucket` is a hard parse error, not a
  # style preference. So the values from the bootstrap project cannot be passed
  # in as ordinary Terraform variables.
  #
  # The supported way to keep them out of version-controlled code is a PARTIAL
  # configuration: declare the static settings here, and supply the rest at
  # init time from a separate file.
  #
  #   1. cp backend.hcl.example backend.hcl
  #   2. paste the bootstrap outputs into backend.hcl
  #   3. terraform init -backend-config=backend.hcl
  #
  # backend.hcl is gitignored. See README.md for the full walkthrough, and for
  # the simpler alternative of hardcoding the three values right here.
  #############################################################################
  backend "s3" {
    # Static — known now, no need to parameterise.
    key     = "infra/terraform.tfstate"
    encrypt = true

    # Supplied via -backend-config=backend.hcl:
    #   bucket         = "robot-shop-tfstate-<suffix>"
    #   region         = "us-east-1"
    #   dynamodb_table = "robot-shop-tfstate-lock"
  }
}
