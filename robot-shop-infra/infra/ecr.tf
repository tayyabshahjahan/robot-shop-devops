###############################################################################
# ECR — one repository per Robot Shop service
###############################################################################

resource "aws_ecr_repository" "services" {
  for_each = toset(var.ecr_repositories)

  name                 = "${var.project_name}/${each.value}"
  image_tag_mutability = var.ecr_image_tag_mutability

  # Allows `terraform destroy` to remove repositories that still hold images.
  force_delete = var.ecr_force_delete

  # Basic scanning on every push. Findings surface in the ECR console and via
  # ecr:DescribeImageScanFindings, which is what a pipeline gate would query
  # to fail a build on a critical CVE.
  image_scanning_configuration {
    scan_on_push = true
  }

  # AES256 with an AWS-owned key. Sufficient here and free; a customer-managed
  # KMS key would add per-request charges and key management for no meaningful
  # gain on public application images.
  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Name    = "${var.project_name}/${each.value}"
    Service = each.value
  }
}

###############################################################################
# Lifecycle policies
#
# Rules are evaluated in ascending priority order, and an image is acted on by
# the FIRST rule that matches it. Ordering therefore matters:
#
#   1. Untagged images expire N days after push. These are almost always
#      superseded layers left behind when a tag was moved to a newer build.
#   2. Of the tagged images, keep only the most recent N. tagPatternList ["*"]
#      is required because a `tagged` rule must state which tags it applies to;
#      ECR rejects a tagged rule with no tag filter.
#
# Together these bound per-repository storage without human intervention while
# leaving a rollback window of the last N releases.
###############################################################################

resource "aws_ecr_lifecycle_policy" "services" {
  for_each = aws_ecr_repository.services

  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after ${var.ecr_untagged_expire_days} days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = var.ecr_untagged_expire_days
        }
        action = {
          type = "expire"
        }
      },
      {
        rulePriority = 2
        description  = "Retain only the most recent ${var.ecr_max_tagged_images} tagged images"
        selection = {
          tagStatus      = "tagged"
          tagPatternList = ["*"]
          countType      = "imageCountMoreThan"
          countNumber    = var.ecr_max_tagged_images
        }
        action = {
          type = "expire"
        }
      },
    ]
  })
}
