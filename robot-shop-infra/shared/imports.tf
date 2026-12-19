###############################################################################
# One-time adoption of resources first created by infra/ (before this stack
# existed). infra/ has matching `removed` blocks, so neither stack destroys
# them during the move. Safe to delete this file once the move is applied;
# kept for the record and harmless afterwards (import of an already-managed
# address is a no-op).
###############################################################################

import {
  for_each = toset([
    "web", "catalogue", "user", "cart", "payment",
    "shipping", "ratings", "dispatch", "db-seed",
  ])
  to = aws_ecr_repository.services[each.value]
  id = "${var.project_name}/${each.value}"
}

import {
  for_each = toset([
    "web", "catalogue", "user", "cart", "payment",
    "shipping", "ratings", "dispatch", "db-seed",
  ])
  to = aws_ecr_lifecycle_policy.services[each.value]
  id = "${var.project_name}/${each.value}"
}

import {
  to = aws_iam_openid_connect_provider.github
  id = "arn:${local.partition}:iam::${local.account_id}:oidc-provider/token.actions.githubusercontent.com"
}
