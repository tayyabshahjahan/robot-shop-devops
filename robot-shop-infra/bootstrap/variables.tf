###############################################################################
# Input variables
#
# Every variable has a working default, so `terraform apply` with no -var flags
# produces a valid setup. Override via terraform.tfvars or -var if needed.
###############################################################################

variable "aws_region" {
  description = "AWS region in which to create the state bucket and lock table. The main project's backend block must specify this same region."
  type        = string
  default     = "us-east-1"

  validation {
    condition     = can(regex("^[a-z]{2}(-gov)?-[a-z]+-[0-9]$", var.aws_region))
    error_message = "aws_region must be a valid AWS region identifier, e.g. \"us-east-1\"."
  }
}

variable "project_name" {
  description = "Project slug used as the prefix for the S3 bucket name. Must be lowercase, since S3 bucket names cannot contain uppercase characters."
  type        = string
  default     = "robot-shop"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,30}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-32 characters, lowercase alphanumeric and hyphens only, and must not start or end with a hyphen."
  }
}

variable "environment" {
  description = "Environment tag applied to the bootstrap resources. These resources are shared across environments, so \"shared\" is usually correct."
  type        = string
  default     = "shared"
}

variable "lock_table_name" {
  description = "Name of the DynamoDB table used for state locking. DynamoDB table names are only unique per-region per-account, so no random suffix is required."
  type        = string
  default     = "robot-shop-tfstate-lock"

  validation {
    condition     = can(regex("^[a-zA-Z0-9_.-]{3,255}$", var.lock_table_name))
    error_message = "lock_table_name must be 3-255 characters using only letters, numbers, underscores, hyphens, and periods."
  }
}

variable "kms_key_arn" {
  description = "ARN of a customer-managed KMS key for bucket encryption. Leave null to use AES256 (SSE-S3), which is free and sufficient for state files. Set this only if a compliance requirement calls for a CMK with audited key usage."
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn == null || can(regex("^arn:aws[a-z-]*:kms:", var.kms_key_arn))
    error_message = "kms_key_arn must be null or a valid KMS key ARN beginning with \"arn:aws:kms:\"."
  }
}

variable "noncurrent_version_retention_days" {
  description = "Days to retain non-current (superseded) state file versions before expiry. Bounds storage cost while preserving the rollback window. Set to 0 to disable the lifecycle rule and keep all versions forever."
  type        = number
  default     = 90

  validation {
    condition     = var.noncurrent_version_retention_days >= 0
    error_message = "noncurrent_version_retention_days must be 0 (disabled) or a positive number of days."
  }
}
