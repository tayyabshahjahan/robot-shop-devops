###############################################################################
# IRSA — IAM Roles for Service Accounts
#
# HOW THIS WORKS, and why the trust policy is the security boundary:
#   The EKS cluster publishes an OIDC discovery document. enable_irsa in eks.tf
#   registers that issuer as an IAM identity provider, so IAM will accept
#   ServiceAccount tokens minted by this cluster as proof of identity.
#
#   A pod's projected ServiceAccount token carries a `sub` claim of the form
#   system:serviceaccount:<namespace>:<name>. Every trust policy below pins that
#   claim with StringEquals to one exact value.
#
#   That condition is the ONLY thing standing between one service and another's
#   permissions. Without it — or with a wildcard in it — any pod anywhere in the
#   cluster could assume any of these roles, and the per-service scoping below
#   would be decorative.
#
#   The `aud` claim is also pinned to sts.amazonaws.com. This is not optional
#   boilerplate: a token issued for a different audience must not be replayable
#   against STS.
#
# WHAT IS NOT CREATED HERE:
#   The Kubernetes ServiceAccounts themselves. They belong to the Kubernetes
#   layer in Phase 4, and each needs an annotation pointing back at its role:
#
#     apiVersion: v1
#     kind: ServiceAccount
#     metadata:
#       name: shipping-sa
#       namespace: robot-shop
#       annotations:
#         eks.amazonaws.com/role-arn: <irsa_role_arns["shipping"]>
#
#   The names below and the names in those manifests must match exactly. A
#   typo produces an AccessDenied at runtime with nothing obviously wrong in
#   either place, so the ARNs are exported as the irsa_role_arns output to be
#   copied rather than retyped.
###############################################################################

locals {
  # Derived from var.rds_iam_db_users so the service list, the ServiceAccount
  # names, and the in-database usernames stay in one place.
  #   shipping -> system:serviceaccount:robot-shop:shipping-sa -> shipping_svc
  #   ratings  -> system:serviceaccount:robot-shop:ratings-sa  -> ratings_svc
  rds_irsa_services = {
    for svc, db_username in var.rds_iam_db_users : svc => {
      namespace       = var.app_namespace
      service_account = "${svc}-sa"
      db_username     = db_username
    }
  }
}

# -----------------------------------------------------------------------------
# Trust policies for the RDS-connecting services
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "rds_irsa_assume_role" {
  for_each = local.rds_irsa_services

  statement {
    sid     = "AllowServiceAccountWebIdentity"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }

    # Exactly one ServiceAccount in exactly one namespace.
    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:sub"
      values   = ["system:serviceaccount:${each.value.namespace}:${each.value.service_account}"]
    }

    # Reject tokens minted for any other audience.
    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

# -----------------------------------------------------------------------------
# Permission policies — rds-db:connect, and nothing else
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "rds_connect" {
  for_each = local.rds_irsa_services

  statement {
    sid     = "AllowIAMDatabaseAuthentication"
    effect  = "Allow"
    actions = ["rds-db:connect"]

    # The resource ARN for IAM database authentication identifies a specific
    # DATABASE USER on a specific instance:
    #
    #   arn:aws:rds-db:<region>:<account>:dbuser:<db-resource-id>/<db-username>
    #
    # db-resource-id is the instance's immutable resource ID (db-XXXX...), not
    # its identifier — using the identifier here silently produces a policy that
    # never matches, and the failure appears as an authentication error inside
    # MySQL rather than as an IAM denial.
    #
    # Because the username is part of the ARN, the shipping role can only obtain
    # a token for shipping_svc, and the ratings role only for ratings_svc. Their
    # actual table-level permissions are then whatever was GRANTed to that user
    # inside MySQL — IAM controls who may connect as whom; SQL grants control
    # what they can do once connected.
    resources = [
      "arn:${local.partition}:rds-db:${var.aws_region}:${local.account_id}:dbuser:${aws_db_instance.mysql.resource_id}/${each.value.db_username}",
    ]
  }
}

resource "aws_iam_role" "rds_irsa" {
  for_each = local.rds_irsa_services

  name        = "${local.name_prefix}-${each.key}-irsa"
  description = "IRSA role for the ${each.key} service - IAM database authentication to MySQL as ${each.value.db_username}"

  assume_role_policy = data.aws_iam_policy_document.rds_irsa_assume_role[each.key].json

  tags = {
    Name           = "${local.name_prefix}-${each.key}-irsa"
    Service        = each.key
    ServiceAccount = "${each.value.namespace}/${each.value.service_account}"
  }
}

resource "aws_iam_role_policy" "rds_connect" {
  for_each = local.rds_irsa_services

  name   = "rds-db-connect"
  role   = aws_iam_role.rds_irsa[each.key].id
  policy = data.aws_iam_policy_document.rds_connect[each.key].json
}

###############################################################################
# External Secrets Operator
#
# Reads the placeholder secrets from Secrets Manager and projects them into
# Kubernetes Secrets, so no credential is ever committed to a manifest.
###############################################################################

data "aws_iam_policy_document" "external_secrets_assume_role" {
  statement {
    sid     = "AllowExternalSecretsServiceAccountWebIdentity"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:sub"
      values   = ["system:serviceaccount:${var.external_secrets_namespace}:${var.external_secrets_service_account}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "external_secrets_read" {
  statement {
    sid     = "AllowReadingProjectAppSecretsOnly"
    effect  = "Allow"
    actions = ["secretsmanager:GetSecretValue"]

    # Enumerated ARNs, not secretsmanager:* and not a path wildcard.
    #
    # This matters more than it looks: External Secrets Operator is a
    # cluster-wide controller that any tenant with permission to create an
    # ExternalSecret can ask to fetch a secret. Its IAM role is therefore an
    # ambient capability for the whole cluster — whatever this role can read,
    # anyone who can create an ExternalSecret can read.
    #
    # Listing exact ARNs means that capability covers the three RabbitMQ
    # credentials, the Atlas connection string and the Redis password, and
    # nothing else. Notably it does NOT include the RDS master
    # user secret, so the database admin password cannot be extracted into the
    # cluster through this path.
    #
    # Secret ARNs carry a random six-character suffix, so these are taken from
    # the resources themselves rather than constructed by hand.
    resources = concat(
      [for name in local.mq_secret_names : aws_secretsmanager_secret.mq_credentials[name].arn],
      [for name in local.app_secret_names : aws_secretsmanager_secret.app[name].arn],
      [aws_secretsmanager_secret.endpoints.arn],
    )
  }

  # NOTE IF PHASE 4 HITS AccessDenied: GetSecretValue alone is enough for an
  # ExternalSecret that names a specific key. Some configurations also call
  # secretsmanager:DescribeSecret — `dataFrom` with `find`, or discovery by tag.
  # Add DescribeSecret to the action list above (same resources) if that
  # is the pattern used. It is omitted here to keep the grant minimal.
}

resource "aws_iam_role" "external_secrets" {
  name        = "${local.name_prefix}-external-secrets-irsa"
  description = "IRSA role for External Secrets Operator - read-only on this project's application secrets"

  assume_role_policy = data.aws_iam_policy_document.external_secrets_assume_role.json

  tags = {
    Name           = "${local.name_prefix}-external-secrets-irsa"
    Service        = "external-secrets"
    ServiceAccount = "${var.external_secrets_namespace}/${var.external_secrets_service_account}"
  }
}

resource "aws_iam_role_policy" "external_secrets_read" {
  name   = "read-app-secrets"
  role   = aws_iam_role.external_secrets.id
  policy = data.aws_iam_policy_document.external_secrets_read.json
}

###############################################################################
# EBS CSI driver
#
# The controller creates, attaches and deletes EBS volumes on behalf of PVCs —
# today only the Redis StatefulSet. The AWS managed policy is used as-is: it is
# maintained alongside the driver, and hand-copying it would mean tracking every
# new API call the driver starts making.
#
# The trust policy pins the controller's ServiceAccount, which the EKS addon
# always creates as kube-system/ebs-csi-controller-sa. The node DaemonSet needs
# no AWS credentials (it only mounts already-attached devices), so it gets none.
###############################################################################

data "aws_iam_policy_document" "ebs_csi_assume_role" {
  statement {
    sid     = "AllowEbsCsiControllerWebIdentity"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:sub"
      values   = ["system:serviceaccount:kube-system:ebs-csi-controller-sa"]
    }

    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ebs_csi" {
  name        = "${local.name_prefix}-ebs-csi-irsa"
  description = "IRSA role for the EBS CSI controller - provisions and attaches EBS volumes for PVCs"

  assume_role_policy = data.aws_iam_policy_document.ebs_csi_assume_role.json

  tags = {
    Name           = "${local.name_prefix}-ebs-csi-irsa"
    Service        = "aws-ebs-csi-driver"
    ServiceAccount = "kube-system/ebs-csi-controller-sa"
  }
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}
