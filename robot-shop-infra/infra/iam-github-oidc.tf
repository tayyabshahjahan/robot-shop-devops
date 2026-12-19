###############################################################################
# GitHub Actions OIDC federation
#
# READ THIS FIRST — what is and is not applying this configuration:
#
#   Everything in this file is provisioned FOR FUTURE USE. The initial apply of
#   this project runs locally under a long-lived IAM admin user, because OIDC
#   federation cannot be the thing that creates itself: there is no role to
#   assume until this file has been applied at least once.
#
#   So the role below is an OUTPUT of the bootstrap process, not a participant
#   in it. Nothing in this project assumes it, no provider block references it,
#   and it will sit entirely unused until a GitHub Actions workflow is wired up
#   to assume it. That is expected, not an oversight.
#
#   Once CI does take over, the long-lived admin access keys used for the first
#   apply should be deleted — replacing them is the entire point of this file.
#   Short-lived, repo-scoped, branch-scoped credentials with no stored secret
#   beat an access key in a GitHub secret on every axis.
#
#   TWO THINGS ARE STILL NEEDED BEFORE CI CAN APPLY (see README.md):
#     1. An EKS access entry for this role. Cluster admin access was granted to
#        the CREATOR identity (the local admin user) via
#        enable_cluster_creator_admin_permissions in eks.tf. The CI role does
#        not inherit it and cannot run kubectl until it is added.
#     2. Verification of the IAM policies below against a real plan/apply.
#        They are written from the known resource set, but a least-privilege
#        IaC policy is arrived at iteratively, not guessed correctly first time.
###############################################################################

# -----------------------------------------------------------------------------
# OIDC identity provider
# -----------------------------------------------------------------------------

# GitHub's OIDC issuer certificate, fetched at plan time so no thumbprint is
# hardcoded. AWS rotates these, and a stale hardcoded value is a slow-burning
# failure that only shows up when the certificate changes.
data "tls_certificate" "github_oidc" {
  count = var.enable_github_oidc && var.create_github_oidc_provider ? 1 : 0

  url = "https://token.actions.githubusercontent.com"
}

resource "aws_iam_openid_connect_provider" "github" {
  count = var.enable_github_oidc && var.create_github_oidc_provider ? 1 : 0

  url = "https://token.actions.githubusercontent.com"

  # The audience GitHub requests when a workflow calls for a token with
  # `aws-actions/configure-aws-credentials`. Pinned in the trust policy too.
  client_id_list = ["sts.amazonaws.com"]

  # Taken from the END of the chain — the root CA, which is what an IdP
  # thumbprint is meant to identify (the chain is returned leaf-first).
  #
  # In practice AWS stopped validating thumbprints for well-known IdPs
  # including GitHub, and relies on its own trust store instead. The API still
  # requires the field, so it is computed rather than invented.
  thumbprint_list = [
    data.tls_certificate.github_oidc[0].certificates[length(data.tls_certificate.github_oidc[0].certificates) - 1].sha1_fingerprint
  ]

  tags = {
    Name = "github-actions-oidc"
  }
}

# An AWS account may hold only ONE identity provider per issuer URL. If another
# project already created this one, creation fails with EntityAlreadyExists —
# set create_github_oidc_provider = false and it is looked up instead.
data "aws_iam_openid_connect_provider" "github_existing" {
  count = var.enable_github_oidc && !var.create_github_oidc_provider ? 1 : 0

  url = "https://token.actions.githubusercontent.com"
}

locals {
  github_oidc_provider_arn = (
    var.enable_github_oidc
    ? (
      var.create_github_oidc_provider
      ? one(aws_iam_openid_connect_provider.github[*].arn)
      : one(data.aws_iam_openid_connect_provider.github_existing[*].arn)
    )
    : null
  )

  # State backend resources the CI role must be able to read and write. Falls
  # back to a name pattern when the exact bucket name has not been supplied, so
  # the bootstrap outputs do not have to be pasted in two places to get started.
  state_bucket_arn = (
    var.state_bucket_name != ""
    ? "arn:${local.partition}:s3:::${var.state_bucket_name}"
    : "arn:${local.partition}:s3:::${var.project_name}-tfstate-*"
  )

  state_lock_table_arn = "arn:${local.partition}:dynamodb:${var.aws_region}:${local.account_id}:table/${var.state_lock_table_name}"

  # Name patterns used to scope the CI role's IAM permissions. Every IAM role
  # this project creates is named with one of these prefixes.
  project_iam_role_patterns = distinct([
    "arn:${local.partition}:iam::${local.account_id}:role/${var.project_name}-*",
    "arn:${local.partition}:iam::${local.account_id}:role/${var.cluster_name}-*",
  ])
}

# -----------------------------------------------------------------------------
# Trust policy — the repository and branch restriction
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "github_ci_assume_role" {
  count = var.enable_github_oidc ? 1 : 0

  statement {
    sid     = "AllowGitHubActionsFromSpecificRepoAndBranch"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }

    ###########################################################################
    # The `aud` claim. Pinned because a token minted for a different audience
    # must not be replayable against STS.
    ###########################################################################
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    ###########################################################################
    # The `sub` claim — the actual security boundary of this role.
    #
    # StringEquals against ONE exact value:
    #   repo:<owner>/<repo>:ref:refs/heads/<branch>
    #
    # This is where OIDC setups are most often quietly broken. Every one of
    # these is a real and commonly-copied misconfiguration:
    #
    #   "repo:*"                          any repository on GitHub, worldwide
    #   "repo:my-org/*"                   any repository in the org, including
    #                                     one a compromised account just created
    #   StringLike "repo:org/repo:*"      any ref in the repo AND any pull
    #                                     request context — so a fork's PR can
    #                                     assume the role and read state
    #   omitting the sub condition        anything GitHub will issue a token for
    #
    # The last is the worst: the trust policy still looks scoped because it
    # names GitHub's provider, but GitHub issues tokens to every public
    # repository, so the role becomes assumable by anyone.
    #
    # Consequences of pinning it this tightly, so they are not a surprise:
    #   - Pull request workflows CANNOT assume this role. Their sub claim is
    #     `pull_request`, not `ref:refs/heads/main`. This is correct for a role
    #     that can apply infrastructure: `terraform plan` on untrusted PR code
    #     should not hold credentials. Give PRs a separate read-only role if a
    #     speculative plan is wanted.
    #   - Tag-triggered and workflow_dispatch-from-another-branch runs are also
    #     refused. Add further exact values here if those are needed.
    #   - Consider scoping to a GitHub ENVIRONMENT instead
    #     (`repo:owner/repo:environment:production`), which adds GitHub-side
    #     approval gates on top of the branch restriction.
    ###########################################################################
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:ref:refs/heads/${var.github_branch}"]
    }
  }
}

resource "aws_iam_role" "github_ci" {
  count = var.enable_github_oidc ? 1 : 0

  name        = "${local.name_prefix}-github-actions-ci"
  description = "Assumed by GitHub Actions from ${var.github_repository} on branch ${var.github_branch} to apply this Terraform project. NOT used for the initial local apply."

  assume_role_policy = data.aws_iam_policy_document.github_ci_assume_role[0].json

  # A full apply of this project (EKS ~15 min, RDS ~10 min, MQ ~15 min) can
  # exceed the 1 hour default. Credentials expiring mid-apply leaves state
  # written but resources half-created, which is a genuinely unpleasant recovery.
  max_session_duration = 7200

  # An IaC role must be able to create IAM roles, which means it can in
  # principle create a role more privileged than itself. A permissions boundary
  # is the only hard ceiling on that. Strongly recommended before unattended
  # applies — see var.ci_role_permissions_boundary_arn.
  permissions_boundary = var.ci_role_permissions_boundary_arn

  tags = {
    Name    = "${local.name_prefix}-github-actions-ci"
    Purpose = "future-ci-applies"
    InUse   = "not-yet"
  }
}

###############################################################################
# CI role permissions
#
# HONEST FRAMING, because "least privilege" for an IaC role is not what it is
# for an application role:
#
#   This role must be able to CREATE, MODIFY, and DELETE a VPC, an EKS cluster,
#   node groups, IAM roles, an RDS instance, a broker, repositories, and secrets.
#   Many AWS create-shaped actions cannot be resource-scoped at all — there is
#   no ARN for a VPC that does not exist yet, so ec2:CreateVpc can only ever be
#   granted on "*". That is a property of the AWS IAM model, not a shortcut.
#
#   So the scoping that IS achievable, and is applied below:
#     - Split by service, with no ec2:* / iam:* / rds:* blanket grants.
#     - Region-locked via aws:RequestedRegion on every regional statement, so a
#       compromised role cannot quietly build in another region.
#     - Resource-scoped wherever an ARN can be known: the state bucket and lock
#       table, the eight ECR repositories, this cluster, this database, the
#       project's secrets, and IAM roles matching this project's name prefixes.
#     - iam:PassRole narrowed to this project's roles, which is the control that
#       stops the role attaching an arbitrary existing role to a new resource.
#
#   What this is NOT: AdministratorAccess. The role cannot touch Organizations,
#   billing, IAM users or groups, other regions, other projects' resources, or
#   any service not listed here.
#
#   What it still IS: powerful. It can delete this entire environment. That is
#   inherent — an IaC role that cannot destroy also cannot converge. The
#   mitigations that matter are the branch restriction in the trust policy
#   above, a permissions boundary, and requiring review on the branch.
#
#   Split across several policies because a single IAM policy document is capped
#   at 6,144 characters.
###############################################################################

# -----------------------------------------------------------------------------
# 1. Remote state access
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_state" {
  count = var.enable_github_oidc ? 1 : 0

  statement {
    sid    = "TerraformStateBucket"
    effect = "Allow"
    actions = [
      "s3:ListBucket",
      "s3:GetBucketVersioning",
      "s3:GetBucketLocation",
    ]
    resources = [local.state_bucket_arn]
  }

  statement {
    sid    = "TerraformStateObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:GetObjectVersion",
    ]
    resources = ["${local.state_bucket_arn}/*"]
  }

  # Only the four item-level operations the S3 backend actually performs for
  # locking. Notably not DeleteTable or UpdateTable.
  statement {
    sid    = "TerraformStateLock"
    effect = "Allow"
    actions = [
      "dynamodb:DescribeTable",
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:DeleteItem",
    ]
    resources = [local.state_lock_table_arn]
  }
}

# -----------------------------------------------------------------------------
# 2. Networking and compute primitives
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_network" {
  count = var.enable_github_oidc ? 1 : 0

  # Read-only. Terraform refreshes every resource on every plan, so broad
  # Describe access is unavoidable and comparatively low risk.
  statement {
    sid       = "Ec2Read"
    effect    = "Allow"
    actions   = ["ec2:Describe*", "ec2:GetSecurityGroupsForVpc"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  # Mutating VPC operations. Resource "*" because none of these have a target
  # ARN at call time; constrained instead to a single region.
  statement {
    sid    = "Ec2VpcLifecycle"
    effect = "Allow"
    actions = [
      "ec2:CreateTags",
      "ec2:DeleteTags",
      "ec2:CreateVpc",
      "ec2:DeleteVpc",
      "ec2:ModifyVpcAttribute",
      "ec2:CreateSubnet",
      "ec2:DeleteSubnet",
      "ec2:ModifySubnetAttribute",
      "ec2:CreateRouteTable",
      "ec2:DeleteRouteTable",
      "ec2:CreateRoute",
      "ec2:DeleteRoute",
      "ec2:ReplaceRoute",
      "ec2:AssociateRouteTable",
      "ec2:DisassociateRouteTable",
      "ec2:CreateInternetGateway",
      "ec2:DeleteInternetGateway",
      "ec2:AttachInternetGateway",
      "ec2:DetachInternetGateway",
      "ec2:CreateNatGateway",
      "ec2:DeleteNatGateway",
      "ec2:AllocateAddress",
      "ec2:ReleaseAddress",
      "ec2:CreateVpcEndpoint",
      "ec2:DeleteVpcEndpoints",
      "ec2:ModifyVpcEndpoint",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  statement {
    sid    = "Ec2SecurityGroups"
    effect = "Allow"
    actions = [
      "ec2:CreateSecurityGroup",
      "ec2:DeleteSecurityGroup",
      "ec2:AuthorizeSecurityGroupIngress",
      "ec2:AuthorizeSecurityGroupEgress",
      "ec2:RevokeSecurityGroupIngress",
      "ec2:RevokeSecurityGroupEgress",
      "ec2:ModifySecurityGroupRules",
      "ec2:UpdateSecurityGroupRuleDescriptionsIngress",
      "ec2:UpdateSecurityGroupRuleDescriptionsEgress",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  # EKS managed node groups are backed by launch templates that the EKS module
  # creates, and by Auto Scaling groups that the EKS service manages on its own
  # behalf. Tag operations are needed so node groups can carry project tags.
  statement {
    sid    = "LaunchTemplatesAndAutoscaling"
    effect = "Allow"
    actions = [
      "ec2:CreateLaunchTemplate",
      "ec2:CreateLaunchTemplateVersion",
      "ec2:DeleteLaunchTemplate",
      "ec2:DeleteLaunchTemplateVersions",
      "ec2:ModifyLaunchTemplate",
      "ec2:GetLaunchTemplateData",
      "autoscaling:Describe*",
      "autoscaling:CreateOrUpdateTags",
      "autoscaling:DeleteTags",
      "autoscaling:UpdateAutoScalingGroup",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }
}

# -----------------------------------------------------------------------------
# 3. EKS and ECR
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_eks_ecr" {
  count = var.enable_github_oidc ? 1 : 0

  # Version and addon discovery has no meaningful resource to scope to.
  statement {
    sid    = "EksRead"
    effect = "Allow"
    actions = [
      "eks:List*",
      "eks:Describe*",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  # Mutating EKS operations, scoped to this cluster and its sub-resources only.
  # A different cluster in the same account and region is untouchable.
  statement {
    sid    = "EksManageThisClusterOnly"
    effect = "Allow"
    actions = [
      "eks:CreateCluster",
      "eks:DeleteCluster",
      "eks:UpdateClusterConfig",
      "eks:UpdateClusterVersion",
      "eks:TagResource",
      "eks:UntagResource",
      "eks:CreateNodegroup",
      "eks:DeleteNodegroup",
      "eks:UpdateNodegroupConfig",
      "eks:UpdateNodegroupVersion",
      "eks:CreateAddon",
      "eks:DeleteAddon",
      "eks:UpdateAddon",
      "eks:CreateAccessEntry",
      "eks:DeleteAccessEntry",
      "eks:UpdateAccessEntry",
      "eks:AssociateAccessPolicy",
      "eks:DisassociateAccessPolicy",
    ]
    resources = [
      "arn:${local.partition}:eks:${var.aws_region}:${local.account_id}:cluster/${var.cluster_name}",
      "arn:${local.partition}:eks:${var.aws_region}:${local.account_id}:nodegroup/${var.cluster_name}/*/*",
      "arn:${local.partition}:eks:${var.aws_region}:${local.account_id}:addon/${var.cluster_name}/*/*",
      "arn:${local.partition}:eks:${var.aws_region}:${local.account_id}:access-entry/${var.cluster_name}/*",
    ]
  }

  # ecr:GetAuthorizationToken is account-scoped by design and has no resource.
  statement {
    sid       = "EcrAuth"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Everything else in ECR is scoped to this project's repository namespace, so
  # the role cannot read or push to another team's images in the same account.
  statement {
    sid    = "EcrProjectRepositories"
    effect = "Allow"
    actions = [
      "ecr:CreateRepository",
      "ecr:DeleteRepository",
      "ecr:DescribeRepositories",
      "ecr:ListTagsForResource",
      "ecr:TagResource",
      "ecr:UntagResource",
      "ecr:PutLifecyclePolicy",
      "ecr:GetLifecyclePolicy",
      "ecr:DeleteLifecyclePolicy",
      "ecr:PutImageScanningConfiguration",
      "ecr:PutImageTagMutability",
      "ecr:SetRepositoryPolicy",
      "ecr:GetRepositoryPolicy",
      "ecr:DeleteRepositoryPolicy",
      # Push/pull, so the same role can also build and publish images.
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchDeleteImage",
      "ecr:DescribeImages",
      "ecr:DescribeImageScanFindings",
    ]
    resources = [
      "arn:${local.partition}:ecr:${var.aws_region}:${local.account_id}:repository/${var.project_name}/*",
    ]
  }
}

# -----------------------------------------------------------------------------
# 4. Data services, secrets, and identity
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "ci_data_identity" {
  count = var.enable_github_oidc ? 1 : 0

  statement {
    sid    = "RdsRead"
    effect = "Allow"
    actions = [
      "rds:Describe*",
      "rds:ListTagsForResource",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  statement {
    sid    = "RdsManageProjectInstance"
    effect = "Allow"
    actions = [
      "rds:CreateDBInstance",
      "rds:DeleteDBInstance",
      "rds:ModifyDBInstance",
      "rds:CreateDBSubnetGroup",
      "rds:DeleteDBSubnetGroup",
      "rds:ModifyDBSubnetGroup",
      "rds:CreateDBSnapshot",
      "rds:AddTagsToResource",
      "rds:RemoveTagsFromResource",
    ]
    resources = [
      "arn:${local.partition}:rds:${var.aws_region}:${local.account_id}:db:${local.name_prefix}-mysql",
      "arn:${local.partition}:rds:${var.aws_region}:${local.account_id}:subgrp:${local.name_prefix}-mysql",
      "arn:${local.partition}:rds:${var.aws_region}:${local.account_id}:snapshot:${local.name_prefix}-mysql-*",
    ]
  }

  # Amazon MQ broker ARNs embed a server-generated broker ID, so a broker
  # cannot be named in a policy before it exists. Region-locked instead.
  statement {
    sid    = "AmazonMqRegionScoped"
    effect = "Allow"
    actions = [
      "mq:CreateBroker",
      "mq:DeleteBroker",
      "mq:UpdateBroker",
      "mq:RebootBroker",
      "mq:DescribeBroker",
      "mq:DescribeBrokerEngineTypes",
      "mq:DescribeBrokerInstanceOptions",
      "mq:ListBrokers",
      "mq:ListTags",
      "mq:CreateTags",
      "mq:DeleteTags",
      "mq:CreateUser",
      "mq:DeleteUser",
      "mq:UpdateUser",
      "mq:DescribeUser",
      "mq:ListUsers",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  # CreateSecret has no target ARN; every other action is scoped to this
  # project's secret namespace plus the RDS-managed master user secret, which
  # AWS names with a fixed `rds!` prefix.
  statement {
    sid       = "SecretsManagerCreate"
    effect    = "Allow"
    actions   = ["secretsmanager:CreateSecret", "secretsmanager:ListSecrets"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  statement {
    sid    = "SecretsManagerManageProjectSecrets"
    effect = "Allow"
    actions = [
      "secretsmanager:DescribeSecret",
      "secretsmanager:GetSecretValue",
      "secretsmanager:PutSecretValue",
      "secretsmanager:UpdateSecret",
      "secretsmanager:DeleteSecret",
      "secretsmanager:RestoreSecret",
      "secretsmanager:TagResource",
      "secretsmanager:UntagResource",
      "secretsmanager:GetResourcePolicy",
      "secretsmanager:PutResourcePolicy",
      "secretsmanager:DeleteResourcePolicy",
    ]
    resources = [
      "arn:${local.partition}:secretsmanager:${var.aws_region}:${local.account_id}:secret:${var.project_name}/*",
      "arn:${local.partition}:secretsmanager:${var.aws_region}:${local.account_id}:secret:rds!*",
    ]
  }

  # IAM is a global service and does not honour aws:RequestedRegion, so these
  # statements are scoped by resource name pattern instead. Read actions are
  # broad because Terraform refreshes existing roles and policies on every plan.
  statement {
    sid    = "IamRead"
    effect = "Allow"
    actions = [
      "iam:Get*",
      "iam:List*",
    ]
    resources = ["*"]
  }

  # Mutating IAM, limited to roles whose names start with this project's
  # prefixes. The role cannot create or alter an unrelated role, and cannot
  # touch IAM users or groups at all.
  statement {
    sid    = "IamManageProjectRoles"
    effect = "Allow"
    actions = [
      "iam:CreateRole",
      "iam:DeleteRole",
      "iam:UpdateRole",
      "iam:UpdateRoleDescription",
      "iam:UpdateAssumeRolePolicy",
      "iam:AttachRolePolicy",
      "iam:DetachRolePolicy",
      "iam:PutRolePolicy",
      "iam:DeleteRolePolicy",
      "iam:TagRole",
      "iam:UntagRole",
    ]
    resources = local.project_iam_role_patterns
  }

  statement {
    sid    = "IamManageProjectPolicies"
    effect = "Allow"
    actions = [
      "iam:CreatePolicy",
      "iam:DeletePolicy",
      "iam:CreatePolicyVersion",
      "iam:DeletePolicyVersion",
      "iam:TagPolicy",
      "iam:UntagPolicy",
    ]
    resources = [
      "arn:${local.partition}:iam::${local.account_id}:policy/${var.project_name}-*",
    ]
  }

  # PassRole is the action that lets a caller hand an existing role to an AWS
  # service. Unscoped, it is a privilege escalation path: pass any role in the
  # account to a service that will act as it. Restricted here to this project's
  # own roles, and further to the services that legitimately receive them.
  statement {
    sid       = "IamPassProjectRolesToServices"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = local.project_iam_role_patterns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values = [
        "eks.amazonaws.com",
        "eks-nodegroup.amazonaws.com",
        "ec2.amazonaws.com",
      ]
    }
  }

  # Needed the first time EKS, NAT Gateway, RDS, or Amazon MQ is used in an
  # account — each creates a service-linked role on first use. Constrained to
  # AWS service principals, so no arbitrary role can be created this way.
  statement {
    sid       = "IamServiceLinkedRoles"
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]

    condition {
      test     = "StringLike"
      variable = "iam:AWSServiceName"
      values = [
        "eks.amazonaws.com",
        "eks-nodegroup.amazonaws.com",
        "rds.amazonaws.com",
        "mq.amazonaws.com",
        "spot.amazonaws.com",
      ]
    }
  }

  # The OIDC identity provider this file manages. Scoped to the provider
  # resource type; the role cannot create IAM users or alter account settings.
  statement {
    sid    = "IamOidcProvider"
    effect = "Allow"
    actions = [
      "iam:CreateOpenIDConnectProvider",
      "iam:DeleteOpenIDConnectProvider",
      "iam:UpdateOpenIDConnectProviderThumbprint",
      "iam:AddClientIDToOpenIDConnectProvider",
      "iam:TagOpenIDConnectProvider",
    ]
    resources = [
      "arn:${local.partition}:iam::${local.account_id}:oidc-provider/*",
    ]
  }

  # KMS keys backing EKS secret envelope encryption and RDS storage encryption.
  # Key ARNs contain generated UUIDs and cannot be predicted, so this is
  # region-locked rather than resource-scoped.
  statement {
    sid    = "KmsForEksAndRds"
    effect = "Allow"
    actions = [
      "kms:CreateKey",
      "kms:CreateAlias",
      "kms:DeleteAlias",
      "kms:DescribeKey",
      "kms:GetKeyPolicy",
      "kms:GetKeyRotationStatus",
      "kms:PutKeyPolicy",
      "kms:EnableKeyRotation",
      "kms:DisableKeyRotation",
      "kms:ScheduleKeyDeletion",
      "kms:CancelKeyDeletion",
      "kms:TagResource",
      "kms:UntagResource",
      "kms:ListAliases",
      "kms:ListResourceTags",
      "kms:CreateGrant",
      "kms:ListGrants",
      "kms:RetireGrant",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }
  }

  # CloudWatch log groups for the EKS control plane and the MQ broker, scoped to
  # those two log group paths.
  statement {
    sid    = "CloudWatchLogGroups"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:DeleteLogGroup",
      "logs:DescribeLogGroups",
      "logs:PutRetentionPolicy",
      "logs:DeleteRetentionPolicy",
      "logs:TagResource",
      "logs:UntagResource",
      "logs:ListTagsForResource",
    ]
    resources = [
      "arn:${local.partition}:logs:${var.aws_region}:${local.account_id}:log-group:/aws/eks/${var.cluster_name}/*",
      "arn:${local.partition}:logs:${var.aws_region}:${local.account_id}:log-group:/aws/amazonmq/*",
    ]
  }
}

# -----------------------------------------------------------------------------
# Attach the policies
# -----------------------------------------------------------------------------

locals {
  ci_policies = var.enable_github_oidc ? {
    state         = data.aws_iam_policy_document.ci_state[0].json
    network       = data.aws_iam_policy_document.ci_network[0].json
    eks-ecr       = data.aws_iam_policy_document.ci_eks_ecr[0].json
    data-identity = data.aws_iam_policy_document.ci_data_identity[0].json
  } : {}
}

resource "aws_iam_policy" "ci" {
  for_each = local.ci_policies

  name        = "${var.project_name}-ci-${each.key}"
  description = "GitHub Actions CI permissions for ${var.project_name} — ${each.key}"
  policy      = each.value

  tags = {
    Name = "${var.project_name}-ci-${each.key}"
  }
}

resource "aws_iam_role_policy_attachment" "ci" {
  for_each = local.ci_policies

  role       = aws_iam_role.github_ci[0].name
  policy_arn = aws_iam_policy.ci[each.key].arn
}
