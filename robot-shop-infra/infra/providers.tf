###############################################################################
# Provider configuration
#
# EXECUTION CONTEXT — worth being explicit about, because this config also
# provisions a CI role that looks like it might be the one running:
#
#   This configuration's initial apply is run LOCALLY, with a long-lived IAM
#   admin user's credentials from the local AWS profile/environment. That is the
#   normal way a brand-new AWS account gets bootstrapped: OIDC federation cannot
#   exist before something creates it, and nothing has created it yet.
#
#   The GitHub Actions OIDC provider and CI role in iam-github-oidc.tf are
#   OUTPUTS of this process, not inputs to it. They sit unused until a pipeline
#   is wired up to assume the role. No provider block below assumes any role.
###############################################################################

provider "aws" {
  region = var.aws_region

  # Applied to every resource that supports tagging, so individual resources
  # only need to declare a Name or anything genuinely resource-specific.
  default_tags {
    tags = local.common_tags
  }
}

# The tls provider needs no configuration; it is used only by the
# data.tls_certificate lookup in iam-github-oidc.tf.
provider "tls" {}

provider "random" {}
