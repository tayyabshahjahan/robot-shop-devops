output "ecr_registry_url" {
  description = "Registry hostname: <account>.dkr.ecr.<region>.amazonaws.com"
  value       = local.registry_url
}

output "ecr_repository_urls" {
  description = "Image name -> repository URL."
  value       = { for name, r in aws_ecr_repository.services : name => r.repository_url }
}

output "github_oidc_provider_arn" {
  description = "The account's GitHub OIDC provider (infra/ looks it up by URL)."
  value       = aws_iam_openid_connect_provider.github.arn
}

output "ci_push_role_arn" {
  description = "Set as the AWS_PUSH_ROLE_ARN repository variable in GitHub."
  value       = aws_iam_role.ci_push.arn
}

output "dns_zone_id" {
  description = "Route 53 hosted zone ID, or null when no domain is configured."
  value       = one(aws_route53_zone.public[*].zone_id)
}

output "dns_name_servers" {
  description = "Set these four as the domain's nameservers at the registrar."
  value       = one(aws_route53_zone.public[*].name_servers)
}
