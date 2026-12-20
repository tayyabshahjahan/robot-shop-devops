# IRSA roles for the two in-cluster controllers that write DNS records.
#
# The hosted zone itself lives in ../shared (it must survive teardowns); it
# is looked up here by name. Both roles can change records in that one zone
# only. Route 53 has no finer resource than a zone, so record-level limits
# are enforced by the controllers' own configuration (ExternalDNS ownership
# TXT records, cert-manager's _acme-challenge names).
#
#   external-dns   creates the alias record robot-shop.app -> the NLB
#   cert-manager   writes _acme-challenge TXT records for Let's Encrypt
#                  DNS-01 validation. DNS-01 rather than HTTP-01: the HTTP
#                  solver needs a temporary pod that the default-deny
#                  NetworkPolicies would block, and it can't run before the
#                  site itself is reachable.

data "aws_route53_zone" "public" {
  count        = var.dns_zone_name == "" ? 0 : 1
  name         = var.dns_zone_name
  private_zone = false
}

locals {
  dns_enabled = var.dns_zone_name != ""
  dns_controllers = local.dns_enabled ? {
    external-dns = { namespace = "external-dns", service_account = "external-dns" }
    cert-manager = { namespace = "cert-manager", service_account = "cert-manager" }
  } : {}
}

data "aws_iam_policy_document" "dns_assume_role" {
  for_each = local.dns_controllers

  statement {
    sid     = "AllowServiceAccountWebIdentity"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:sub"
      values   = ["system:serviceaccount:${each.value.namespace}:${each.value.service_account}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "dns_records" {
  count = local.dns_enabled ? 1 : 0

  statement {
    sid       = "ChangeRecordsInThisZoneOnly"
    effect    = "Allow"
    actions   = ["route53:ChangeResourceRecordSets", "route53:ListResourceRecordSets"]
    resources = [data.aws_route53_zone.public[0].arn]
  }

  # Polling a change until it is INSYNC; change IDs have no zone in the ARN.
  statement {
    sid       = "ReadChangeStatus"
    effect    = "Allow"
    actions   = ["route53:GetChange"]
    resources = ["arn:${local.partition}:route53:::change/*"]
  }

  # Zone discovery. These actions cannot be resource-scoped.
  statement {
    sid       = "DiscoverZones"
    effect    = "Allow"
    actions   = ["route53:ListHostedZones", "route53:ListHostedZonesByName", "route53:ListTagsForResource"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "dns" {
  for_each = local.dns_controllers

  name               = "${local.name_prefix}-${each.key}-irsa"
  description        = "IRSA role for ${each.key}: manage records in the ${var.dns_zone_name} hosted zone only"
  assume_role_policy = data.aws_iam_policy_document.dns_assume_role[each.key].json

  tags = {
    Name           = "${local.name_prefix}-${each.key}-irsa"
    Service        = each.key
    ServiceAccount = "${each.value.namespace}/${each.value.service_account}"
  }
}

resource "aws_iam_role_policy" "dns" {
  for_each = local.dns_controllers

  name   = "route53-${replace(var.dns_zone_name, ".", "-")}"
  role   = aws_iam_role.dns[each.key].id
  policy = data.aws_iam_policy_document.dns_records[0].json
}
