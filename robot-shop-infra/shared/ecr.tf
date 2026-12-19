###############################################################################
# Container registry
#
# IMMUTABLE tags: a tag is the git commit it was built from, so it must always
# mean exactly one image. Overwriting cart:abc123 with a different build would
# make "what is running?" unanswerable and a rollback untrustworthy. CI skips
# images whose tag already exists instead of pushing over them.
#
# No force_delete: these repositories are meant to outlive every cluster, so
# deleting one that still holds images should fail loudly.
###############################################################################

resource "aws_ecr_repository" "services" {
  for_each = toset(var.ecr_repositories)

  name                 = "${var.project_name}/${each.value}"
  image_tag_mutability = "IMMUTABLE"

  # Basic scanning on push, in addition to the Trivy gate in CI: ECR re-reports
  # when new CVEs are published for an image that is already stored.
  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = {
    Name    = "${var.project_name}/${each.value}"
    Service = each.value
  }
}

resource "aws_ecr_lifecycle_policy" "services" {
  for_each   = aws_ecr_repository.services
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
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the most recent ${var.ecr_max_tagged_images} tagged images"
        selection = {
          tagStatus      = "tagged"
          tagPatternList = ["*"]
          countType      = "imageCountMoreThan"
          countNumber    = var.ecr_max_tagged_images
        }
        action = { type = "expire" }
      },
    ]
  })
}
