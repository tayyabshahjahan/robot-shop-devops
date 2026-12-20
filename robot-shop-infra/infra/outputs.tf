###############################################################################
# Outputs
#
# Grouped by what consumes them:
#   - Phase 4 Kubernetes work (cluster access, IRSA role ARNs, endpoints)
#   - The CI/CD pipeline (ECR URLs, CI role ARN)
#   - Other Terraform or security groups referencing this network
###############################################################################

# -----------------------------------------------------------------------------
# Networking
# -----------------------------------------------------------------------------

output "aws_region" {
  description = "Region everything was created in. Read by the k8s-platform and setup scripts so the region is never typed twice."
  value       = var.aws_region
}

output "vpc_id" {
  description = "VPC ID."
  value       = module.vpc.vpc_id
}

output "vpc_cidr_block" {
  description = "VPC CIDR block."
  value       = module.vpc.vpc_cidr_block
}

output "private_subnet_ids" {
  description = "Private subnet IDs - worker nodes, RDS, and the MQ broker live here."
  value       = module.vpc.private_subnets
}

output "public_subnet_ids" {
  description = "Public subnet IDs - NAT Gateway and any internet-facing load balancer."
  value       = module.vpc.public_subnets
}

output "availability_zones" {
  description = "Availability Zones spanned by the subnets, in the order the subnet lists follow."
  value       = local.azs
}

output "nat_gateway_public_ips" {
  description = "Public IP(s) of the NAT Gateway. This is the source address all outbound traffic from private subnets appears from - needed for any third-party IP allowlist (a payment provider, MongoDB Atlas network access rules)."
  value       = module.vpc.nat_public_ips
}

# -----------------------------------------------------------------------------
# EKS
# -----------------------------------------------------------------------------

output "eks_cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "eks_cluster_endpoint" {
  description = "EKS API server endpoint."
  value       = module.eks.cluster_endpoint
}

output "eks_cluster_version" {
  description = "Kubernetes version running on the control plane."
  value       = module.eks.cluster_version
}

output "eks_oidc_provider_arn" {
  description = "ARN of the cluster's IAM OIDC identity provider. Every IRSA trust policy federates against this; needed to add further IRSA roles (AWS Load Balancer Controller, cluster-autoscaler, EBS CSI driver) outside this project."
  value       = module.eks.oidc_provider_arn
}

output "eks_oidc_provider_url" {
  description = "Cluster OIDC issuer URL without the https:// scheme - the form used as the condition key prefix in an IRSA trust policy."
  value       = module.eks.oidc_provider
}

output "eks_node_security_group_id" {
  description = "Security group attached to the EKS worker nodes. This is the ID that the RDS and Amazon MQ security group rules reference as their ingress source, and the one to reference when adding any further data store to this cluster."
  value       = module.eks.node_security_group_id
}

output "eks_cluster_security_group_id" {
  description = "Security group of the EKS control plane. Distinct from the node security group - referencing this one for a data store ingress rule would not grant worker node access."
  value       = module.eks.cluster_security_group_id
}

output "eks_cluster_certificate_authority_data" {
  description = "Base64-encoded cluster CA certificate. Only needed when building a kubeconfig by hand; `aws eks update-kubeconfig` handles it automatically."
  value       = module.eks.cluster_certificate_authority_data
  sensitive   = true
}

output "eks_node_group_names" {
  description = "Managed node group names, for kubectl node selection and scaling operations."
  value       = keys(module.eks.eks_managed_node_groups)
}

output "configure_kubectl" {
  description = "Ready-to-run command that writes a kubeconfig entry for this cluster."
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}"
}

# -----------------------------------------------------------------------------
# ECR
# -----------------------------------------------------------------------------

output "ecr_registry_url" {
  description = "Account registry hostname (repositories are managed in shared/)."
  value       = "${local.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
}

output "ecr_docker_login_command" {
  description = "Ready-to-run command that authenticates Docker against this account's ECR registry."
  value       = "aws ecr get-login-password --region ${var.aws_region} | docker login --username AWS --password-stdin ${local.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
}

# -----------------------------------------------------------------------------
# RDS
# -----------------------------------------------------------------------------

output "rds_endpoint" {
  description = "RDS endpoint in host:port form."
  value       = aws_db_instance.mysql.endpoint
}

output "rds_address" {
  description = "RDS hostname without the port - the form most application connection strings and the IAM auth token generator expect."
  value       = aws_db_instance.mysql.address
}

output "rds_port" {
  description = "RDS port."
  value       = aws_db_instance.mysql.port
}

output "rds_database_name" {
  description = "Initial database name."
  value       = aws_db_instance.mysql.db_name
}

output "rds_resource_id" {
  description = "RDS instance resource ID (db-XXXX...). Part of every rds-db:connect ARN, so it is needed to grant IAM database authentication to any further service."
  value       = aws_db_instance.mysql.resource_id
}

output "rds_master_user_secret_arn" {
  description = "ARN of the RDS-managed Secrets Manager secret holding the master password. Managed by RDS, not by this project, and deliberately NOT readable by the External Secrets IRSA role. Retrieve with: aws secretsmanager get-secret-value --secret-id <this arn>"
  value       = try(aws_db_instance.mysql.master_user_secret[0].secret_arn, null)
}

output "rds_security_group_id" {
  description = "Security group protecting the RDS instance."
  value       = aws_security_group.rds.id
}

# -----------------------------------------------------------------------------
# Amazon MQ
# -----------------------------------------------------------------------------

output "mq_broker_id" {
  description = "Amazon MQ broker ID."
  value       = aws_mq_broker.rabbitmq.id
}

output "mq_host" {
  description = "Broker hostname alone (no scheme or port): AMQP_HOST for payment and dispatch (AMQPS on 5671), and the management API host (443)."
  value       = try(regex("^https://([^/:]+)", aws_mq_broker.rabbitmq.instances[0].console_url)[0], null)
}

output "mq_broker_endpoints" {
  description = "Broker AMQPS endpoint(s), e.g. amqps://b-xxxx.mq.us-east-1.amazonaws.com:5671. This is the connection URL for payment, dispatch, and KEDA."
  value       = aws_mq_broker.rabbitmq.instances[*].endpoints
}

output "mq_console_url" {
  description = "RabbitMQ management console/API URL (port 443, reachable only from the EKS nodes). scripts/setup-mq-users.sh uses it from an in-cluster pod to create the payment, dispatch and keda users."
  value       = try(aws_mq_broker.rabbitmq.instances[0].console_url, null)
}

output "mq_admin_username" {
  description = "Initial RabbitMQ admin username."
  value       = var.mq_admin_username
}

output "mq_admin_password" {
  description = "Initial RabbitMQ admin password. Retrieve with `terraform output -raw mq_admin_password`. Held in state - see the note in mq.tf."
  value       = local.mq_admin_password
  sensitive   = true
}

output "mq_security_group_id" {
  description = "Security group protecting the Amazon MQ broker."
  value       = aws_security_group.mq.id
}

# -----------------------------------------------------------------------------
# IAM — IRSA roles
# -----------------------------------------------------------------------------

output "irsa_role_arns" {
  description = "Map of service name to IRSA role ARN. Copy each into the eks.amazonaws.com/role-arn annotation on the matching Kubernetes ServiceAccount in Phase 4."
  value = merge(
    { for svc, role in aws_iam_role.rds_irsa : svc => role.arn },
    {
      external-secrets   = aws_iam_role.external_secrets.arn
      aws-ebs-csi-driver = aws_iam_role.ebs_csi.arn
    },
    { for name, role in aws_iam_role.dns : name => role.arn },
  )
}

output "irsa_service_account_bindings" {
  description = "The exact namespace/ServiceAccount each IRSA role trusts. A mismatch between these and the Phase 4 manifests produces an AccessDenied at runtime with nothing visibly wrong at either end, so treat this as the reference."
  value = merge(
    {
      for svc, cfg in local.rds_irsa_services :
      svc => "system:serviceaccount:${cfg.namespace}:${cfg.service_account}"
    },
    {
      external-secrets   = "system:serviceaccount:${var.external_secrets_namespace}:${var.external_secrets_service_account}"
      aws-ebs-csi-driver = "system:serviceaccount:kube-system:ebs-csi-controller-sa"
    },
  )
}

output "rds_iam_db_usernames" {
  description = "Map of service to the in-database username its IRSA role may connect as. These MySQL users still have to be created inside the database with AWSAuthenticationPlugin - see README.md."
  value       = var.rds_iam_db_users
}

# -----------------------------------------------------------------------------
# Secrets Manager
# -----------------------------------------------------------------------------

output "mq_secret_arns" {
  description = "Map of placeholder secret name to ARN. Created empty; populate after the RabbitMQ users exist. Together with app_secret_names, exactly what the External Secrets IRSA role can read."
  value       = { for name, secret in aws_secretsmanager_secret.mq_credentials : name => secret.arn }
}

output "app_secret_names" {
  description = "Full Secrets Manager names of the non-RabbitMQ application secrets (Atlas URI, Redis password). Created empty; scripts/setup-secrets.sh fills them."
  value       = { for name, secret in aws_secretsmanager_secret.app : name => secret.name }
}

output "mq_secret_names" {
  description = "Full Secrets Manager names of the placeholder secrets, for use as secret-id in the AWS CLI and as remoteRef.key in an ExternalSecret manifest."
  value       = { for name, secret in aws_secretsmanager_secret.mq_credentials : name => secret.name }
}

# -----------------------------------------------------------------------------
# IAM — CI federation
# -----------------------------------------------------------------------------

output "ci_role_arn" {
  description = "ARN of the GitHub Actions CI role. Set this as role-to-assume in aws-actions/configure-aws-credentials. Provisioned but UNUSED - the initial apply runs locally under an IAM admin user. Null when enable_github_oidc is false."
  value       = one(aws_iam_role.github_ci[*].arn)
}

output "ci_role_name" {
  description = "Name of the GitHub Actions CI role."
  value       = one(aws_iam_role.github_ci[*].name)
}

output "github_oidc_provider_arn" {
  description = "ARN of the GitHub Actions IAM OIDC identity provider, whether created here or looked up as pre-existing."
  value       = local.github_oidc_provider_arn
}

output "ci_trusted_subject" {
  description = "The exact OIDC subject claim the CI role trusts. A workflow run whose claim differs - a pull request, a tag, another branch - is refused by design."
  value       = var.enable_github_oidc ? "repo:${var.github_repository}:ref:refs/heads/${var.github_branch}" : null
}

output "ci_workflow_snippet" {
  description = "Minimal GitHub Actions job configuration for assuming the CI role. The id-token: write permission is mandatory - without it no OIDC token is issued and the assume-role step fails with a confusing credentials error."
  value       = var.enable_github_oidc ? local.ci_workflow_snippet : null
}

# HCL does not accept a heredoc as the true branch of a conditional, so the
# snippet is built here and selected above. coalesce guards the interpolation:
# one() returns null when the role is not created, and interpolating null into a
# template is an error rather than an empty string.
locals {
  ci_workflow_snippet = <<-EOT
    permissions:
      id-token: write   # REQUIRED - mints the OIDC token
      contents: read

    steps:
      - uses: actions/checkout@v4

      - uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${coalesce(one(aws_iam_role.github_ci[*].arn), "")}
          aws-region: ${var.aws_region}
  EOT
}

output "dns_zone_name" {
  description = "Public domain served by the ingress, or empty when none is configured."
  value       = var.dns_zone_name
}

output "dns_zone_id" {
  description = "Route 53 hosted zone ID the DNS controllers write to, or null."
  value       = one(data.aws_route53_zone.public[*].zone_id)
}

output "karpenter_node_role_name" {
  description = "IAM role for nodes Karpenter launches (EC2NodeClass spec.role)."
  value       = module.karpenter.node_iam_role_name
}

output "karpenter_interruption_queue" {
  description = "SQS queue carrying Spot interruption and rebalance events to Karpenter."
  value       = module.karpenter.queue_name
}
