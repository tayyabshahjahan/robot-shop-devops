###############################################################################
# Input variables
#
# Anything environment-specific lives here. Variables WITHOUT a default are
# required — Terraform will refuse to plan until they are supplied, which is
# deliberate for values that must not silently fall back to something insecure
# (see eks_public_access_cidrs).
###############################################################################

# -----------------------------------------------------------------------------
# Core / naming
# -----------------------------------------------------------------------------

variable "aws_region" {
  description = "AWS region for all resources. Must match the region of the state bucket configured in backend.hcl."
  type        = string
  default     = "us-east-1"

  validation {
    condition     = can(regex("^[a-z]{2}(-gov)?-[a-z]+-[0-9]$", var.aws_region))
    error_message = "aws_region must be a valid AWS region identifier, e.g. \"us-east-1\"."
  }
}

variable "project_name" {
  description = "Project slug used as a name prefix for all resources. Also used to scope the CI role's IAM permissions by resource name, so changing it requires re-checking iam-github-oidc.tf."
  type        = string
  default     = "robot-shop"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,30}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-32 characters, lowercase alphanumeric and hyphens only."
  }
}

variable "environment" {
  description = "Environment name, applied as a tag and used in resource names where useful."
  type        = string
  default     = "dev"

  validation {
    condition     = contains(["dev", "staging", "prod", "shared"], var.environment)
    error_message = "environment must be one of: dev, staging, prod, shared."
  }
}

variable "additional_tags" {
  description = "Extra tags merged into the default tag set applied to every resource."
  type        = map(string)
  default     = {}
}

# -----------------------------------------------------------------------------
# Networking
# -----------------------------------------------------------------------------

variable "vpc_cidr" {
  description = "CIDR block for the VPC. Subnet CIDRs are derived from this in locals.tf, so this is the only network range that needs setting."
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0)) && tonumber(split("/", var.vpc_cidr)[1]) <= 20
    error_message = "vpc_cidr must be a valid CIDR block of /20 or larger (smaller prefix number) to leave room for four derived /20 subnets."
  }
}

variable "az_count" {
  description = "Number of Availability Zones to span. One public and one private subnet is created per AZ. Two is the project's documented HA baseline."
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 3
    error_message = "az_count must be 2 or 3. One AZ would not tolerate an AZ-level failure; more than 3 exceeds the derived subnet layout in locals.tf."
  }
}

# -----------------------------------------------------------------------------
# EKS
# -----------------------------------------------------------------------------

variable "cluster_name" {
  description = "Name of the EKS cluster. Also used in the kubernetes.io/cluster/<name> subnet tags required for load balancer subnet discovery."
  type        = string
  default     = "robot-shop"

  validation {
    condition     = can(regex("^[a-zA-Z0-9][a-zA-Z0-9-_]{1,99}$", var.cluster_name))
    error_message = "cluster_name must be 2-100 characters, starting with a letter or digit."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes control plane version, pinned explicitly so an upgrade is always a deliberate code change. 1.36 is the current AWS default (standard support until 2027-08-02). Verify against `aws eks describe-cluster-versions` before changing."
  type        = string
  default     = "1.36"

  validation {
    condition     = can(regex("^1\\.(3[1-9]|[4-9][0-9])$", var.kubernetes_version))
    error_message = "kubernetes_version must be 1.31 or newer, in major.minor form (e.g. \"1.36\"). Patch versions are managed by EKS and must not be specified."
  }
}

variable "eks_public_access_cidrs" {
  description = <<-EOT
    CIDR blocks permitted to reach the EKS public API endpoint. REQUIRED - there
    is deliberately no default, because the only safe default would be your own
    address and Terraform cannot know it.

    Find your current address with:
      curl -s https://checkip.amazonaws.com

    and pass it as a /32, e.g. ["203.0.113.42/32"]. Note that most home ISP
    connections use a dynamic address: if `kubectl` starts timing out after a
    router reboot, this is the first thing to re-check.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.eks_public_access_cidrs) > 0
    error_message = "eks_public_access_cidrs must contain at least one CIDR block. Set it to your own IP as a /32."
  }

  validation {
    condition     = alltrue([for c in var.eks_public_access_cidrs : can(cidrhost(c, 0))])
    error_message = "Every entry in eks_public_access_cidrs must be a valid CIDR block, e.g. \"203.0.113.42/32\"."
  }

  validation {
    condition     = !contains(var.eks_public_access_cidrs, "0.0.0.0/0")
    error_message = "eks_public_access_cidrs must not be 0.0.0.0/0 - that exposes the Kubernetes API server to the entire internet. Use your own IP as a /32. If you genuinely need open access, remove this validation rule deliberately rather than working around it."
  }
}

variable "node_groups" {
  description = <<-EOT
    Managed node group definitions. Both groups are tainted so that workload
    placement is explicit - see the CoreDNS toleration note in eks.tf, which is
    what keeps cluster DNS schedulable given that every node carries a taint.
  EOT

  type = map(object({
    capacity_type  = string
    instance_types = list(string)
    min_size       = number
    desired_size   = number
    max_size       = number
    labels         = optional(map(string), {})
    taints = optional(map(object({
      key    = string
      value  = optional(string)
      effect = string
    })), {})
  }))

  default = {
    # Reserved for interruption-sensitive workloads — payment in particular,
    # where a Spot reclaim mid-checkout costs more than the instance saving.
    ondemand-critical = {
      capacity_type  = "ON_DEMAND"
      instance_types = ["c7i-flex.large"]
      # 2 = one per AZ: the least that survives a node loss. Redis (3 members,
      # one per node) may also use the Spot pool for that reason.
      min_size     = 2
      desired_size = 2
      max_size     = 5
      labels       = { "workload-tier" = "critical" }
      taints = {
        dedicated = {
          key    = "dedicated"
          value  = "critical"
          effect = "NO_SCHEDULE"
        }
      }
    }

    # Stateless, interruption-tolerant services (ratings, shipping, web).
    # Two instance types widen the Spot capacity pool, which materially reduces
    # the chance of being unable to replace a reclaimed node.
    spot-general = {
      capacity_type  = "SPOT"
      instance_types = ["c7i-flex.large", "m6i.large"]
      # 2 + 2 instead of 3 + 4: about 25% less in total, with the same failure
      # tolerance (any one node or pod). The cost is headroom: while a reclaimed
      # Spot node is being replaced, the other runs every general workload.
      min_size     = 2
      desired_size = 2
      max_size     = 8
      labels       = { "workload-tier" = "general" }
      taints = {
        capacity-type = {
          key    = "capacity-type"
          value  = "spot"
          effect = "NO_SCHEDULE"
        }
      }
    }
  }

  validation {
    condition = alltrue([
      for k, v in var.node_groups : v.min_size <= v.desired_size && v.desired_size <= v.max_size
    ])
    error_message = "For every node group, min_size <= desired_size <= max_size must hold."
  }

  validation {
    condition = alltrue([
      for k, v in var.node_groups : contains(["ON_DEMAND", "SPOT"], v.capacity_type)
    ])
    error_message = "node group capacity_type must be either ON_DEMAND or SPOT."
  }
}

# -----------------------------------------------------------------------------
# Kubernetes-side identities (used only to scope IRSA trust policies)
# -----------------------------------------------------------------------------

variable "app_namespace" {
  description = "Kubernetes namespace the application runs in. Used to scope IRSA trust policies to system:serviceaccount:<namespace>:<sa>."
  type        = string
  default     = "robot-shop"
}

variable "external_secrets_namespace" {
  description = "Namespace where External Secrets Operator is installed (Phase 4, outside this project)."
  type        = string
  default     = "external-secrets"
}

variable "external_secrets_service_account" {
  description = "ServiceAccount name used by External Secrets Operator."
  type        = string
  default     = "external-secrets"
}

# -----------------------------------------------------------------------------
# ECR
# -----------------------------------------------------------------------------

variable "ecr_repositories" {
  description = "Container image repositories to create - one per Robot Shop service."
  type        = list(string)
  default = [
    "web",
    "catalogue",
    "user",
    "cart",
    "payment",
    "shipping",
    "ratings",
    "dispatch",
    # Not a service: a one-shot image holding the MySQL schema/seed data and
    # the IAM database users, run as a Kubernetes Job against RDS. The cities
    # dump is 16 MB, well over the 1 MiB ConfigMap limit, hence an image.
    "db-seed",
  ]

  validation {
    condition     = length(var.ecr_repositories) > 0
    error_message = "ecr_repositories must not be empty."
  }
}

variable "ecr_image_tag_mutability" {
  description = "MUTABLE allows overwriting an existing tag (e.g. pushing :latest repeatedly). IMMUTABLE is the stronger supply-chain posture - a deployed digest can never change under a tag - but requires the pipeline to push a unique tag per build (commit SHA). Left MUTABLE so an early pipeline is not blocked by tag collisions."
  type        = string
  default     = "MUTABLE"

  validation {
    condition     = contains(["MUTABLE", "IMMUTABLE"], var.ecr_image_tag_mutability)
    error_message = "ecr_image_tag_mutability must be MUTABLE or IMMUTABLE."
  }
}

variable "ecr_untagged_expire_days" {
  description = "Days after push before an untagged image is expired. Untagged images are almost always superseded build layers."
  type        = number
  default     = 14

  validation {
    condition     = var.ecr_untagged_expire_days >= 1
    error_message = "ecr_untagged_expire_days must be at least 1."
  }
}

variable "ecr_max_tagged_images" {
  description = "Number of tagged images to retain per repository. Older tagged images beyond this count are expired, bounding storage cost while preserving a rollback window."
  type        = number
  default     = 10

  validation {
    condition     = var.ecr_max_tagged_images >= 1
    error_message = "ecr_max_tagged_images must be at least 1."
  }
}

variable "ecr_force_delete" {
  description = "Allow `terraform destroy` to delete repositories that still contain images. Convenient for a project that will be torn down; set false for anything long-lived."
  type        = bool
  default     = true
}

# -----------------------------------------------------------------------------
# RDS (MySQL)
# -----------------------------------------------------------------------------

variable "rds_engine_version" {
  description = "MySQL engine version, pinned explicitly. 8.0.46 is the latest 8.0 release available in this account (verified via `aws rds describe-db-engine-versions --engine mysql`). 8.4.x is also available but changes default authentication behaviour, which the Robot Shop clients have not been tested against."
  type        = string
  default     = "8.0.46"
}

variable "rds_instance_class" {
  description = "RDS instance class. db.t4g.micro is Graviton-based and the cheapest class that supports MySQL 8.0 with IAM authentication."
  type        = string
  default     = "db.t4g.micro"
}

variable "rds_allocated_storage" {
  description = "Allocated storage in GB. 20 is the minimum for gp3 on MySQL."
  type        = number
  default     = 20

  validation {
    condition     = var.rds_allocated_storage >= 20
    error_message = "rds_allocated_storage must be at least 20 GB (the gp3 minimum for RDS MySQL)."
  }
}

variable "rds_multi_az" {
  description = "Multi-AZ deployment. Left false as a documented cost trade-off - see the comment block in rds.tf."
  type        = bool
  default     = false
}

variable "rds_backup_retention_period" {
  description = "Days of automated backup retention. Also the window for point-in-time recovery. 1 because this account is on the AWS Free plan, which rejects longer retention (FreeTierRestrictionError on CreateDBInstance); raise it to 7+ once the account is on a paid plan."
  type        = number
  default     = 1

  validation {
    condition     = var.rds_backup_retention_period >= 1 && var.rds_backup_retention_period <= 35
    error_message = "rds_backup_retention_period must be between 1 and 35. Zero would disable automated backups entirely."
  }
}

variable "rds_database_name" {
  description = "Initial database created with the instance. Robot Shop's shipping service expects a `cities` schema and ratings expects `ratings`; those are created by application-level seeding, not here."
  type        = string
  default     = "robotshop"
}

variable "rds_master_username" {
  description = "Master username. Avoid \"admin\" and \"rdsadmin\", which RDS reserves or treats specially."
  type        = string
  default     = "dbadmin"

  validation {
    condition     = !contains(["admin", "rdsadmin", "root"], lower(var.rds_master_username))
    error_message = "rds_master_username must not be admin, rdsadmin, or root - these are reserved or restricted by RDS."
  }
}

variable "rds_iam_db_users" {
  description = "Map of service name to the in-database username each IRSA role may connect as via IAM authentication. These MySQL users must be created inside the database with `IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'` - see README.md. The names here only build the rds-db:connect resource ARNs."
  type        = map(string)
  default = {
    shipping = "shipping_svc"
    ratings  = "ratings_svc"
  }
}

variable "rds_skip_final_snapshot" {
  description = "Skip the final snapshot on destroy. True keeps teardown frictionless for a lab; set false for anything holding real data."
  type        = bool
  default     = true
}

variable "rds_deletion_protection" {
  description = "Block deletion of the instance via the API. Set true for anything long-lived; note that `terraform destroy` then fails until it is set back to false and applied."
  type        = bool
  default     = false
}

# -----------------------------------------------------------------------------
# Amazon MQ (RabbitMQ)
# -----------------------------------------------------------------------------

variable "mq_engine_version" {
  description = "RabbitMQ engine version, pinned explicitly. Amazon MQ currently offers 3.13 and 4.2 in this account (verified via `aws mq describe-broker-engine-types`). 3.13 is the default here because RabbitMQ 4.x removed global QoS and classic queue mirroring, which the Robot Shop clients have not been validated against."
  type        = string
  default     = "3.13"
}

variable "mq_host_instance_type" {
  description = "Broker instance type. mq.m7g.medium is the smallest Amazon MQ offers for RabbitMQ (mq.t3.micro is no longer accepted for the RabbitMQ engine - CreateBroker returns BadRequestException). Check options with `aws mq describe-broker-instance-options --engine-type RABBITMQ`."
  type        = string
  default     = "mq.m7g.medium"
}

variable "mq_deployment_mode" {
  description = "SINGLE_INSTANCE or CLUSTER_MULTI_AZ. Single-instance is a documented cost trade-off - see the comment block in mq.tf. Note that AWS permits exactly one subnet for SINGLE_INSTANCE and requires multiple for CLUSTER_MULTI_AZ; mq.tf selects the subnet list accordingly, so switching this variable is sufficient to move to HA."
  type        = string
  default     = "SINGLE_INSTANCE"

  validation {
    condition     = contains(["SINGLE_INSTANCE", "CLUSTER_MULTI_AZ"], var.mq_deployment_mode)
    error_message = "mq_deployment_mode must be SINGLE_INSTANCE or CLUSTER_MULTI_AZ."
  }
}

variable "mq_admin_username" {
  description = "Initial RabbitMQ admin username. Amazon MQ forbids commas, colons, and equals signs in this value."
  type        = string
  default     = "robotshop_admin"

  validation {
    condition     = can(regex("^[a-zA-Z0-9_.-]{2,100}$", var.mq_admin_username))
    error_message = "mq_admin_username must be 2-100 characters of letters, digits, underscores, periods, or hyphens."
  }
}

variable "mq_admin_password" {
  description = "Initial RabbitMQ admin password. Leave null to have Terraform generate one (retrieve it afterwards with `terraform output -raw mq_admin_password`). Either way the value ends up in state - see the note in mq.tf."
  type        = string
  default     = null
  sensitive   = true

  validation {
    condition     = var.mq_admin_password == null || can(regex("^[^,:=]{12,250}$", coalesce(var.mq_admin_password, "")))
    error_message = "mq_admin_password must be 12-250 characters and must not contain commas, colons, or equals signs (an Amazon MQ constraint)."
  }
}

variable "mq_apply_maintenance_immediately" {
  description = "Apply broker modifications immediately rather than during the maintenance window. Immediate application causes a brief broker restart on a single-instance deployment."
  type        = bool
  default     = false
}

# -----------------------------------------------------------------------------
# Secrets Manager
# -----------------------------------------------------------------------------

variable "secrets_recovery_window_days" {
  description = <<-EOT
    Deletion recovery window for the placeholder secrets. Set to 0 for immediate
    deletion on destroy.

    0 is the default deliberately: with a non-zero window, a destroyed secret
    lingers in PendingDeletion and a subsequent apply fails with
    "already scheduled for deletion" because the NAME is still taken. For
    placeholder secrets whose values are recreatable RabbitMQ credentials, that
    friction buys nothing. Raise it once the values matter.
  EOT
  type        = number
  default     = 0

  validation {
    condition     = var.secrets_recovery_window_days == 0 || (var.secrets_recovery_window_days >= 7 && var.secrets_recovery_window_days <= 30)
    error_message = "secrets_recovery_window_days must be 0 (immediate deletion) or between 7 and 30. AWS rejects values between 1 and 6."
  }
}

# -----------------------------------------------------------------------------
# GitHub Actions OIDC federation (provisioned now, used later)
# -----------------------------------------------------------------------------

variable "enable_github_oidc" {
  description = "Create the GitHub OIDC provider and CI role. These are provisioned ahead of time for future CI-driven applies; nothing assumes them today."
  type        = bool
  default     = true
}

variable "create_github_oidc_provider" {
  description = <<-EOT
    Whether to CREATE the IAM OIDC identity provider for GitHub, versus looking
    up one that already exists.

    An AWS account may hold only one identity provider per issuer URL. If
    another project in this account already created
    token.actions.githubusercontent.com, creation fails with
    EntityAlreadyExists - set this to false and the existing provider is
    referenced instead.
  EOT
  type        = bool
  default     = true
}

variable "github_repository" {
  description = "GitHub repository allowed to assume the CI role, in \"owner/repo\" form. Required when enable_github_oidc is true. This is the primary security control on the CI role - a wildcard here would let any repository in the world assume it."
  type        = string
  default     = ""

  validation {
    condition     = !var.enable_github_oidc || can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository must be set to \"owner/repo\" when enable_github_oidc is true (e.g. \"my-org/robot-shop-infra\"). Set enable_github_oidc = false to skip the OIDC setup entirely."
  }

  validation {
    condition     = !can(regex("\\*", var.github_repository))
    error_message = "github_repository must not contain a wildcard. A wildcarded repository claim would allow role assumption from arbitrary repositories."
  }
}

variable "github_branch" {
  description = "Git branch whose workflow runs may assume the CI role. The trust policy matches ref:refs/heads/<branch> exactly, so a run triggered from any other branch - or from a pull request - is refused."
  type        = string
  default     = "main"
}

variable "ci_role_permissions_boundary_arn" {
  description = "Optional IAM permissions boundary attached to the CI role. Because an IaC role must be able to create IAM roles, a boundary is the only hard ceiling on what it can ultimately grant itself. Strongly recommended before letting CI apply unattended."
  type        = string
  default     = null
}

# -----------------------------------------------------------------------------
# Remote state identifiers — for the CI role's IAM policy ONLY
#
# These do NOT configure the backend. The backend is configured in versions.tf
# via backend.hcl, because backend blocks cannot reference variables at all.
#
# They exist because the CI role needs an IAM policy granting access to the
# state bucket and lock table, and an IAM policy is ordinary Terraform code that
# CAN use variables. Same values, two places — an unavoidable consequence of the
# backend-block restriction, not redundancy that can be factored out.
# -----------------------------------------------------------------------------

variable "state_bucket_name" {
  description = "Exact name of the remote state bucket from the bootstrap project, used to scope the CI role's S3 permissions. Leave empty to fall back to the name pattern \"<project_name>-tfstate-*\", which is what the bootstrap project generates - that works without pasting anything, at the cost of matching any bucket with that prefix."
  type        = string
  default     = ""
}

variable "state_lock_table_name" {
  description = "Name of the DynamoDB state lock table from the bootstrap project, used to scope the CI role's DynamoDB permissions. Matches the bootstrap project's default."
  type        = string
  default     = "robot-shop-tfstate-lock"
}
