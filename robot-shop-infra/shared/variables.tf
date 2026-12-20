variable "aws_region" {
  description = "Region for the registry. Must match infra/ so nodes pull locally."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Prefix for repository and role names. Must match infra/."
  type        = string
  default     = "robot-shop"
}

variable "github_repository" {
  description = "GitHub repository allowed to push images, as \"owner/repo\"."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository must be \"owner/repo\" - no wildcards."
  }
}

variable "github_push_branch" {
  description = "Only workflow runs on this branch may push images. Pull requests build and scan but never push."
  type        = string
  default     = "main"
}

variable "ecr_repositories" {
  description = "One repository per image."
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
    # One-shot Job: MySQL schema, cities data and the IAM database users.
    "db-seed",
    # Argo CD PostSync hook: robot-shop/tests/smoke.sh run inside the cluster.
    "smoke",
  ]
}

variable "ecr_max_tagged_images" {
  description = "Tagged images kept per repository. Older ones expire, so this is also how far back a rollback can go."
  type        = number
  default     = 20
}

variable "ecr_untagged_expire_days" {
  description = "Days before untagged (dangling) images expire."
  type        = number
  default     = 7
}

variable "github_oidc_sub_prefix" {
  description = <<-EOT
    The repository part of GitHub's OIDC `sub` claim, up to (not including)
    ":ref:...". Empty means the classic "repo:<owner>/<repo>". Repositories
    created since GitHub introduced immutable subjects send
    "repo:<owner>@<owner-id>/<repo>@<repo-id>" instead; read yours with
    `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`
    (sub_claim_prefix). The IDs make the trust survive renames and stop a
    re-created repository with the same name from inheriting it.
  EOT
  type        = string
  default     = ""

  validation {
    condition     = var.github_oidc_sub_prefix == "" || can(regex("^repo:[^*?]+$", var.github_oidc_sub_prefix))
    error_message = "github_oidc_sub_prefix must start with \"repo:\" and contain no wildcards."
  }
}

variable "dns_zone_name" {
  description = "Public domain for the shop (e.g. \"robot-shop.app\"). Empty creates no hosted zone."
  type        = string
  default     = ""

  validation {
    condition     = var.dns_zone_name == "" || can(regex("^([a-z0-9-]+\\.)+[a-z]{2,}$", var.dns_zone_name))
    error_message = "dns_zone_name must be a lowercase domain name without a trailing dot."
  }
}
