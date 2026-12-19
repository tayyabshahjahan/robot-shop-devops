###############################################################################
# Terraform Remote State Bootstrap  —  Robot Shop
#
# WHAT THIS IS
#   A standalone, one-time-use configuration that creates the two resources the
#   main infrastructure project needs before it can initialise its S3 backend:
#
#     1. An S3 bucket   -> stores terraform.tfstate (versioned + encrypted)
#     2. A DynamoDB tbl -> holds the state lock, preventing concurrent applies
#
# WHY IT IS SEPARATE
#   This is the classic chicken-and-egg problem: the main project's backend
#   cannot store its state in a bucket that does not exist yet. So this config
#   deliberately uses LOCAL state (there is no `backend` block below) and must
#   be applied FIRST. See README.md for the full ordering and the rules around
#   keeping this directory's own state file safe.
#
#   Do not add a backend block here. Doing so would point this config at the
#   very bucket it is responsible for creating.
###############################################################################

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  # NOTE: intentionally no `backend` block — this config uses local state.
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project_name
      Environment = var.environment
      Component   = "terraform-remote-state"
      ManagedBy   = "terraform"
      Bootstrap   = "true"
    }
  }
}

###############################################################################
# Unique suffix
#
# S3 bucket names are globally unique across ALL AWS accounts, so a plain
# "robot-shop-tfstate" would very likely collide. random_id generates the
# suffix once and then persists it in state, so the bucket name stays stable
# across subsequent plans/applies (it is NOT regenerated each run).
###############################################################################

resource "random_id" "suffix" {
  byte_length = 4 # -> 8 lowercase hex characters, e.g. "a17f3c9d"
}

locals {
  # e.g. "robot-shop-tfstate-a17f3c9d"
  bucket_name = "${var.project_name}-tfstate-${random_id.suffix.hex}"
}

###############################################################################
# S3 bucket — Terraform state storage
###############################################################################

resource "aws_s3_bucket" "tfstate" {
  bucket = local.bucket_name

  tags = {
    Name        = local.bucket_name
    Description = "Terraform remote state for the ${var.project_name} infrastructure project"
  }

  # OPTIONAL HARDENING — uncomment for anything longer-lived than a lab.
  # This blocks `terraform destroy` from deleting the bucket that holds every
  # other project's state. Left commented so teardown at the end of the project
  # does not require editing this file under pressure.
  #
  # lifecycle {
  #   prevent_destroy = true
  # }
}

# Versioning: keeps every prior revision of terraform.tfstate. This is the
# single most important setting here — it is the recovery path when a state
# file is corrupted, truncated, or a destructive apply needs to be rolled back.
resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  versioning_configuration {
    status = "Enabled"
  }
}

# Server-side encryption at rest.
# Defaults to AES256 (SSE-S3): no extra cost, no key management, and adequate
# for state files. Set var.kms_key_arn to switch to SSE-KMS if a compliance
# requirement calls for a customer-managed key and audited key usage.
resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.kms_key_arn == null ? "AES256" : "aws:kms"
      kms_master_key_id = var.kms_key_arn
    }

    # Reduces KMS request charges by caching a bucket-level data key.
    # Irrelevant (and unsupported) for AES256, so only enabled with KMS.
    bucket_key_enabled = var.kms_key_arn != null
  }
}

# Block ALL public access. State files enumerate every resource, ID, and
# subnet in the estate, and can contain sensitive values in plaintext, so this
# bucket must never be reachable anonymously. All four switches are set
# explicitly rather than relying on the account-level default.
resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Disable ACLs entirely — the bucket owner owns every object and access is
# governed by IAM policy alone. This is the modern AWS-recommended posture and
# removes ACLs as a possible misconfiguration route to public exposure.
resource "aws_s3_bucket_ownership_controls" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# Belt-and-braces: deny any request that arrives over plain HTTP.
resource "aws_s3_bucket_policy" "tfstate_tls_only" {
  bucket = aws_s3_bucket.tfstate.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyNonTLSRequests"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.tfstate.arn,
          "${aws_s3_bucket.tfstate.arn}/*",
        ]
        Condition = {
          Bool = {
            "aws:SecureTransport" = "false"
          }
        }
      },
    ]
  })

  # A bucket policy is rejected while block_public_policy is still settling,
  # so make the ordering explicit.
  depends_on = [aws_s3_bucket_public_access_block.tfstate]
}

# Cost control. Versioning is unbounded by default: every apply writes a new
# state revision and the old ones are kept forever. On a busy pipeline that
# quietly accumulates storage charges. Expiring non-current versions after a
# retention window keeps the recovery path intact while bounding the bill —
# which matters given this project's stated tight budget ceiling.
resource "aws_s3_bucket_lifecycle_configuration" "tfstate" {
  count = var.noncurrent_version_retention_days > 0 ? 1 : 0

  bucket = aws_s3_bucket.tfstate.id

  rule {
    id     = "expire-noncurrent-state-versions"
    status = "Enabled"

    filter {} # applies to all objects in the bucket

    noncurrent_version_expiration {
      noncurrent_days = var.noncurrent_version_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # Lifecycle rules for non-current versions only make sense once versioning
  # is actually on, so pin the ordering.
  depends_on = [aws_s3_bucket_versioning.tfstate]
}

###############################################################################
# DynamoDB table — Terraform state locking
###############################################################################

resource "aws_dynamodb_table" "tflock" {
  name = var.lock_table_name

  # On-demand billing. This table sees a couple of tiny writes per terraform
  # run and nothing in between, so provisioned capacity would mean paying a
  # fixed hourly rate for idle throughput. PAY_PER_REQUEST costs effectively
  # nothing at this volume.
  billing_mode = "PAY_PER_REQUEST"

  # "LockID" is not a free choice — it is the exact partition key name the
  # Terraform S3 backend writes to. Renaming it breaks locking entirely.
  hash_key = "LockID"

  attribute {
    name = "LockID"
    type = "S" # String
  }

  server_side_encryption {
    enabled = true
  }

  # Lock rows are transient — written at the start of an apply and deleted at
  # the end — so there is nothing here worth restoring to a point in time.
  # Left off deliberately rather than by omission.
  point_in_time_recovery {
    enabled = false
  }

  tags = {
    Name        = var.lock_table_name
    Description = "Terraform state lock table for the ${var.project_name} infrastructure project"
  }

  # OPTIONAL HARDENING — see the matching note on the S3 bucket above.
  # lifecycle {
  #   prevent_destroy = true
  # }
}
