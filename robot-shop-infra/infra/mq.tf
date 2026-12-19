###############################################################################
# Amazon MQ for RabbitMQ
#
# Message bus between payment (publisher) and dispatch (consumer), and the
# scaling signal source for KEDA in Phase 4.
###############################################################################

locals {
  #############################################################################
  # Subnet selection — a genuine AWS constraint, not a style choice
  #
  # Amazon MQ requires EXACTLY ONE subnet for a SINGLE_INSTANCE broker and
  # multiple subnets for CLUSTER_MULTI_AZ. Passing both private subnets to a
  # single-instance broker is rejected at apply time with
  # "BadRequestException: You must specify exactly one subnet for a
  # single-instance broker".
  #
  # So "single-instance" and "deployed into both private subnets" cannot both
  # hold. The single-instance cost trade-off is the deliberate decision, so the
  # subnet list follows from it: one subnet now, both automatically if
  # var.mq_deployment_mode is switched to CLUSTER_MULTI_AZ.
  #
  # The DB subnet group in rds.tf still spans both AZs and the security group
  # below is VPC-wide, so nothing else needs to change to move to HA.
  #############################################################################
  mq_subnet_ids = (
    var.mq_deployment_mode == "SINGLE_INSTANCE"
    ? [module.vpc.private_subnets[0]]
    : module.vpc.private_subnets
  )

  mq_admin_password = coalesce(var.mq_admin_password, random_password.mq_admin.result)
}

###############################################################################
# Initial admin credentials
#
# WHERE THIS PASSWORD LIVES: in terraform.tfstate, unavoidably — the Amazon MQ
# API takes the password as a create-time parameter, so Terraform must hold it.
# This is the reason the state bucket created by the bootstrap project is
# encrypted with public access blocked.
#
# Retrieve it with:  terraform output -raw mq_admin_password
#
# Override it with var.mq_admin_password to supply your own instead of a
# generated one.
###############################################################################

resource "random_password" "mq_admin" {
  length  = 32
  special = true

  # Amazon MQ rejects commas, colons, and equals signs in broker passwords.
  # Restricting the special-character set up front avoids an apply that fails
  # only when the generator happens to pick a forbidden character.
  override_special = "!#$%&*()-_+"

  min_lower   = 2
  min_upper   = 2
  min_numeric = 2
  min_special = 2
}

###############################################################################
# Security group
###############################################################################

resource "aws_security_group" "mq" {
  name        = "${local.name_prefix}-rabbitmq"
  description = "RabbitMQ access for ${var.project_name} — EKS worker nodes only"
  vpc_id      = module.vpc.vpc_id

  tags = {
    Name = "${local.name_prefix}-rabbitmq"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "mq_amqps_from_eks_nodes" {
  security_group_id = aws_security_group.mq.id
  description       = "AMQPS from EKS worker nodes"

  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5671
  to_port                      = 5671

  tags = {
    Name = "${local.name_prefix}-mq-amqps-from-eks-nodes"
  }
}

# Management API (HTTPS 443) — needed in-cluster for two things:
#
#   - scripts/setup-mq-users.sh creates the payment, dispatch and keda users
#     with per-vhost permission regexes. The Amazon MQ API cannot express
#     those (see the Users note on the broker), and a private broker's console
#     is unreachable from a laptop, so the script runs a short-lived pod that
#     calls the management API from inside the VPC.
#   - KEDA's rabbitmq scaler in Phase 6 reads queue depth over HTTP with the
#     monitoring-only keda user, which needs no AMQP permissions at all.
#
# Same source as 5671: only the EKS node security group. The broker is still
# not publicly accessible, and NetworkPolicy in the cluster narrows which pods
# may actually open these connections.

resource "aws_vpc_security_group_ingress_rule" "mq_https_from_eks_nodes" {
  security_group_id = aws_security_group.mq.id
  description       = "RabbitMQ management API from EKS worker nodes"

  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443

  tags = {
    Name = "${local.name_prefix}-mq-https-from-eks-nodes"
  }
}

###############################################################################
# Broker
###############################################################################

resource "aws_mq_broker" "rabbitmq" {
  broker_name = "${local.name_prefix}-rabbitmq"

  engine_type = "RabbitMQ"

  # Pinned at minor level. Amazon MQ manages patch releases within a minor
  # version, which is what auto_minor_version_upgrade permits below — unlike
  # RDS, where an exact patch version is pinned and auto-upgrade disabled.
  #
  # 3.13 rather than 4.2 (both currently offered) because RabbitMQ 4.x removed
  # global QoS and classic queue mirroring; the Robot Shop clients have not been
  # validated against it. See var.mq_engine_version.
  engine_version             = var.mq_engine_version
  auto_minor_version_upgrade = true

  host_instance_type = var.mq_host_instance_type

  #############################################################################
  # Deployment mode — SINGLE_INSTANCE, a deliberate trade-off
  #
  # TRADE-OFF, accepted knowingly:
  #   Cost     CLUSTER_MULTI_AZ runs three brokers instead of one, roughly
  #            tripling the bill for this component.
  #   Exposure A broker or AZ failure stops message flow until AWS replaces the
  #            instance — minutes of downtime, with no standby to fail over to.
  #
  # What an outage actually does (verified against the application code):
  #   Checkout FAILS while the broker is down — it is not merely delayed.
  #   payment publishes synchronously with publisher confirms, retries three
  #   times with backoff, and then returns 503 "order could not be queued,
  #   please retry" with the customer's cart left intact. That is deliberate:
  #   the alternative is telling a customer an order was placed when it exists
  #   nowhere. Orders already queued are durable and survive a broker restart;
  #   dispatch reconnects and drains them.
  #
  #   So the accepted risk is "checkout unavailable for the minutes AWS takes
  #   to replace the instance", not "orders lost". Browsing, cart and login
  #   keep working throughout.
  #
  # Note that single-instance also means the broker restarts during maintenance,
  # so consumers must reconnect. RabbitMQ clients generally do this
  # automatically; it is worth confirming for dispatch specifically.
  #############################################################################
  deployment_mode = var.mq_deployment_mode
  subnet_ids      = local.mq_subnet_ids

  security_groups     = [aws_security_group.mq.id]
  publicly_accessible = false

  apply_immediately = var.mq_apply_maintenance_immediately

  #############################################################################
  # Users
  #
  # ONLY the initial admin user is created here. This is the account used to
  # log into the management console and create everything else.
  #
  # Deliberately NOT managed by Terraform — created by
  # scripts/setup-mq-users.sh once the broker is live, which also writes their
  # credentials into the placeholder secrets in secrets.tf. Permissions on the
  # "/" vhost (configure / write / read regexes), as tested against the code:
  #
  #   payment   ^(robot-shop|orders)$ / ^(robot-shop|orders)$ / ^robot-shop$
  #   dispatch  ^(robot-shop|orders)$ / ^orders$              / ^(robot-shop|orders)$
  #   keda      no permissions; "monitoring" tag for queue depth over HTTP
  #
  # These are wider than "publish-only" and "consume-only": both services
  # declare the exchange, queue and binding on startup (whichever starts first
  # creates them), which needs configure on both, and binding needs write on
  # the queue plus read on the exchange.
  #
  # WHY OUT OF BAND: the aws_mq_broker `user` block is the only way Terraform
  # can manage broker users, and it cannot express RabbitMQ permissions —
  # vhost-scoped configure/write/read regexes. Every user Terraform created here
  # would be a full-access account, which defeats the point of separate
  # identities per service. Fine-grained permissions require rabbitmqctl or the
  # management API against a running broker, so they belong to a post-provision
  # step. It also keeps three more passwords out of this state file.
  #############################################################################
  user {
    username = var.mq_admin_username
    password = local.mq_admin_password
  }

  # General broker logs to CloudWatch. Without these, diagnosing a connection
  # or permission failure against a managed broker means guessing — there is no
  # host to log into. Costs a few cents a month at this volume.
  # (`audit` is not supported for RabbitMQ, only for ActiveMQ.)
  logs {
    general = true
  }

  maintenance_window_start_time {
    day_of_week = "SUNDAY"
    time_of_day = "05:00"
    time_zone   = "UTC"
  }

  tags = {
    Name = "${local.name_prefix}-rabbitmq"
    Role = "payment-to-dispatch-message-bus"
  }
}
