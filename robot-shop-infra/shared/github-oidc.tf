###############################################################################
# GitHub Actions -> AWS without stored keys
#
# GitHub issues each workflow run a short-lived OIDC token naming the repo,
# branch and event. AWS trusts that token only for the roles below, and only
# when the claims match. Nothing long-lived is stored in GitHub.
###############################################################################

data "tls_certificate" "github" {
  url = "https://token.actions.githubusercontent.com"
}

# One per account. infra/ looks this up instead of creating it.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  thumbprint_list = [
    data.tls_certificate.github.certificates[length(data.tls_certificate.github.certificates) - 1].sha1_fingerprint
  ]

  tags = {
    Name = "github-actions-oidc"
  }
}

###############################################################################
# Image-push role
#
# Separate from infra/'s Terraform CI role on purpose: building an image needs
# to push to ECR and nothing else. If a workflow or a dependency in it were
# compromised, this role cannot touch the cluster, the databases, IAM or state.
#
# Trust: only runs on the push branch of this one repository. Pull requests -
# including ones from forks - get no AWS credentials at all; they build and
# scan locally on the runner.
###############################################################################

data "aws_iam_policy_document" "ci_push_trust" {
  statement {
    sid     = "GitHubActionsPushBranchOnly"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Exact match, never a wildcard: "repo:owner/*" would let every repository
    # of the owner push images here.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${local.github_sub_prefix}:ref:refs/heads/${var.github_push_branch}"]
    }
  }
}

resource "aws_iam_role" "ci_push" {
  name                 = "${var.project_name}-ci-image-push"
  description          = "GitHub Actions on ${var.github_repository}@${var.github_push_branch}: push images to this project's ECR repositories only."
  assume_role_policy   = data.aws_iam_policy_document.ci_push_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "ci_push" {
  # Account-wide by design: the login token has no resource scope.
  statement {
    sid       = "EcrLogin"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Push, plus the reads needed to check whether a tag already exists.
  # No delete, no repository or policy changes.
  statement {
    sid    = "PushThisProjectsImages"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
    ]
    resources = [for r in aws_ecr_repository.services : r.arn]
  }
}

resource "aws_iam_role_policy" "ci_push" {
  name   = "ecr-push"
  role   = aws_iam_role.ci_push.id
  policy = data.aws_iam_policy_document.ci_push.json
}

locals {
  github_sub_prefix = var.github_oidc_sub_prefix != "" ? var.github_oidc_sub_prefix : "repo:${var.github_repository}"
}
