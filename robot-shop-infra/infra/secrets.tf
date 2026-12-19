###############################################################################
# Secrets Manager — placeholder secrets for the per-service RabbitMQ users
#
# These are created EMPTY. Terraform manages the secret containers (name, tags,
# access policy surface) but deliberately does not manage their VALUES: there is
# no aws_secretsmanager_secret_version resource anywhere in this project.
#
# WHY EMPTY:
#   The values are RabbitMQ credentials for the payment, dispatch, and keda
#   users, and those users do not exist yet — they are created out of band after
#   the broker is live, because RabbitMQ permissions cannot be expressed through
#   the Amazon MQ API (see the long note in mq.tf).
#
# WHY THIS IS SAFE, not a loose end:
#   Because no `_version` resource exists, Terraform has no opinion about the
#   contents. Populating a secret by hand or via a script does NOT create drift,
#   and a later `terraform apply` will not revert the value or show a diff. The
#   container is infrastructure; the value is data.
#
# POPULATING THEM (after creating the broker users):
#   aws secretsmanager put-secret-value \
#     --secret-id robot-shop/mq-payment-credentials \
#     --secret-string '{"username":"payment","password":"..."}'
#
#   JSON is the right shape here: External Secrets Operator can extract
#   individual keys from a JSON secret into separate Kubernetes Secret fields.
#
# MongoDB Atlas and Redis:
#   Atlas itself stays outside Terraform (free M0, set up in the Atlas console,
#   no Atlas provider in versions.tf). Its connection string, though, is a
#   credential like any other, so it gets a container here and reaches the
#   cluster through External Secrets — the same path as the RabbitMQ users,
#   rather than a hand-made Kubernetes Secret that exists nowhere else.
#   The in-cluster Redis password follows the same route. See
#   aws_secretsmanager_secret.app below.
#
# ALSO NOT HERE — the RDS master password:
#   Managed by RDS itself via manage_master_user_password, in a secret RDS owns.
#   Its ARN is exported as rds_master_user_secret_arn. It is not one of these
#   secrets and is not referenced by the External Secrets IRSA policy.
###############################################################################

resource "aws_secretsmanager_secret" "mq_credentials" {
  for_each = toset(local.mq_secret_names)

  # Slash-prefixed naming groups these under a common path in the console and
  # makes the IRSA policy's ARN patterns in iam-irsa.tf read clearly.
  name        = "${var.project_name}/${each.value}"
  description = "RabbitMQ credentials for ${replace(replace(each.value, "mq-", ""), "-credentials", "")} - populated out of band after the broker users are created"

  # See the variable description: 0 allows a destroy/apply cycle to reuse the
  # same name immediately, instead of failing because the previous secret is
  # still in PendingDeletion and holding the name.
  recovery_window_in_days = var.secrets_recovery_window_days

  tags = {
    Name      = "${var.project_name}/${each.value}"
    Populated = "out-of-band"
  }
}

resource "aws_secretsmanager_secret" "app" {
  for_each = toset(local.app_secret_names)

  name                    = "${var.project_name}/${each.value}"
  description             = "Robot Shop ${each.value} - populated out of band (scripts/setup-secrets.sh)"
  recovery_window_in_days = var.secrets_recovery_window_days

  tags = {
    Name      = "${var.project_name}/${each.value}"
    Populated = "out-of-band"
  }
}

###############################################################################
# Data-store endpoints, published for the cluster
#
# Not secret, but environment-specific and - for the broker - different after
# every rebuild (its hostname contains a generated broker ID). Publishing them
# here and syncing them in with External Secrets keeps the GitOps values in
# Git stable: Git says WHAT to run, AWS says WHERE the data stores are, and a
# rebuilt environment needs no commit to find its new broker.
#
# Unlike the secrets above, Terraform writes the value: it is the only party
# that knows it.
###############################################################################

resource "aws_secretsmanager_secret" "endpoints" {
  name                    = "${var.project_name}/endpoints"
  description             = "Robot Shop data-store endpoints (RDS, Amazon MQ) - written by Terraform"
  recovery_window_in_days = var.secrets_recovery_window_days

  tags = {
    Name      = "${var.project_name}/endpoints"
    Populated = "terraform"
  }
}

resource "aws_secretsmanager_secret_version" "endpoints" {
  secret_id = aws_secretsmanager_secret.endpoints.id
  secret_string = jsonencode({
    rds_host = aws_db_instance.mysql.address
    mq_host  = try(regex("^https://([^/:]+)", aws_mq_broker.rabbitmq.instances[0].console_url)[0], "")
  })
}
