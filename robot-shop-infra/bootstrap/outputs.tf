###############################################################################
# Outputs
#
# These are the values to copy into the MAIN infrastructure project's backend
# block. Retrieve them at any time with:
#
#   terraform output                     # all values
#   terraform output -raw state_bucket_name
#   terraform output -raw backend_config_snippet
###############################################################################

output "state_bucket_name" {
  description = "S3 BUCKET NAME — copy into the main project's backend block as `bucket`."
  value       = aws_s3_bucket.tfstate.id
}

output "state_lock_table_name" {
  description = "DYNAMODB TABLE NAME — copy into the main project's backend block as `dynamodb_table`."
  value       = aws_dynamodb_table.tflock.name
}

output "state_bucket_region" {
  description = "AWS REGION — copy into the main project's backend block as `region`. Must match the bucket's region or init will fail."
  value       = var.aws_region
}

output "state_bucket_arn" {
  description = "ARN of the state bucket. Needed when writing the IAM policy that grants the CI/CD pipeline role access to remote state."
  value       = aws_s3_bucket.tfstate.arn
}

output "state_lock_table_arn" {
  description = "ARN of the lock table. Needed alongside state_bucket_arn in the pipeline's IAM policy."
  value       = aws_dynamodb_table.tflock.arn
}

###############################################################################
# Ready-to-paste backend configuration
###############################################################################

output "backend_config_snippet" {
  description = "The complete backend block for the main infrastructure project, using the DynamoDB lock table. Run `terraform output -raw backend_config_snippet` and paste the result into the main project's backend.tf (or the terraform{} block in its root module), then run `terraform init` there."

  value = <<-EOT
    terraform {
      backend "s3" {
        bucket = "${aws_s3_bucket.tfstate.id}"
        key    = "infra/terraform.tfstate"
        region = "${var.aws_region}"

        # DynamoDB-based state locking. Terraform 1.11+ prints a
        # "Deprecated Parameter" warning for this argument and suggests
        # use_lockfile instead. The warning is harmless — locking works
        # exactly as before. See backend_config_snippet_lockfile output
        # for the newer, DynamoDB-free alternative.
        dynamodb_table = "${aws_dynamodb_table.tflock.name}"

        encrypt = true
      }
    }
  EOT
}

output "backend_config_snippet_lockfile" {
  description = "Alternative backend block using Terraform's native S3 locking (1.10+) instead of DynamoDB. Warning-free, and makes the lock table redundant. Provided for reference — use backend_config_snippet unless you specifically want to drop DynamoDB."

  value = <<-EOT
    terraform {
      backend "s3" {
        bucket = "${aws_s3_bucket.tfstate.id}"
        key    = "infra/terraform.tfstate"
        region = "${var.aws_region}"

        # Native S3 locking via a lock object in the bucket.
        # Requires Terraform >= 1.10. If you adopt this, the DynamoDB
        # table created by this bootstrap is no longer used.
        use_lockfile = true

        encrypt = true
      }
    }
  EOT
}
