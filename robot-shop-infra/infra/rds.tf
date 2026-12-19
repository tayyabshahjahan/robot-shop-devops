###############################################################################
# RDS for MySQL
#
# Consumed by the shipping service (city/geography lookups) and the ratings
# service. Both authenticate with IAM database authentication rather than a
# stored password — see iam-irsa.tf.
###############################################################################

# Spans both private subnets. RDS requires a subnet group covering at least two
# AZs even for a single-AZ instance: the group defines where a failover or a
# restore is ALLOWED to place the instance, which is why this is still correct
# with multi_az = false. It also means flipping var.rds_multi_az to true needs
# no other change here.
resource "aws_db_subnet_group" "mysql" {
  name        = "${local.name_prefix}-mysql"
  description = "Private subnets for the ${var.project_name} MySQL instance"
  subnet_ids  = module.vpc.private_subnets

  tags = {
    Name = "${local.name_prefix}-mysql-subnet-group"
  }
}

###############################################################################
# Security group
#
# The only ingress is MySQL from the EKS node security group. Referencing the
# node security group by ID — rather than by the VPC CIDR — means the rule
# stays correct if subnets are renumbered, and that anything else in the VPC
# (a bastion, a NAT instance, another workload) has no database path at all.
###############################################################################

resource "aws_security_group" "rds" {
  name        = "${local.name_prefix}-rds-mysql"
  description = "MySQL access for ${var.project_name} — EKS worker nodes only"
  vpc_id      = module.vpc.vpc_id

  tags = {
    Name = "${local.name_prefix}-rds-mysql"
  }

  # Security groups cannot be deleted while still referenced, so create the
  # replacement before destroying the old one on any change forcing replacement.
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_eks_nodes" {
  security_group_id = aws_security_group.rds.id
  description       = "MySQL from EKS worker nodes"

  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306

  tags = {
    Name = "${local.name_prefix}-rds-from-eks-nodes"
  }
}

# No egress rules are declared, which means none exist. Terraform-created
# security groups start closed in both directions — unlike a console-created
# group, which gets an allow-all egress rule. RDS never initiates outbound
# connections, so leaving egress empty is correct rather than an oversight.

###############################################################################
# Instance
###############################################################################

resource "aws_db_instance" "mysql" {
  identifier = "${local.name_prefix}-mysql"

  engine = "mysql"

  # Pinned to an exact patch version. Paired with
  # auto_minor_version_upgrade = false below — pinning a version while allowing
  # automatic minor upgrades is self-contradictory: RDS would move the instance
  # off the pinned version and every subsequent plan would show drift.
  #
  # The cost of this choice is that security patches are NOT applied
  # automatically. Bumping var.rds_engine_version is a deliberate, reviewed
  # change, which is the intent — but it does have to actually happen. Check
  # `aws rds describe-db-engine-versions --engine mysql` periodically.
  engine_version             = var.rds_engine_version
  auto_minor_version_upgrade = false

  instance_class = var.rds_instance_class

  allocated_storage = var.rds_allocated_storage
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = var.rds_database_name
  username = var.rds_master_username

  #############################################################################
  # Master credentials
  #
  # manage_master_user_password hands password generation and storage to RDS,
  # which stores it in its own Secrets Manager secret and rotates on request.
  # The alternative — password = var.something — writes the plaintext password
  # into terraform.tfstate, where anyone with read access to the state bucket
  # can recover it.
  #
  # The secret this creates is managed by RDS and is SEPARATE from the three
  # placeholder secrets in secrets.tf. Its ARN is exported as
  # rds_master_user_secret_arn.
  #
  # This password is only for administrative access and schema bootstrapping.
  # The application services never use it; they authenticate via IAM.
  #############################################################################
  manage_master_user_password = true

  #############################################################################
  # IAM database authentication
  #
  # Lets a pod exchange its IRSA credentials for a short-lived (15 minute)
  # database auth token, so no database password exists in a Kubernetes Secret,
  # an environment variable, or this state file.
  #
  # Enabling it here is necessary but NOT sufficient. Each database user must
  # also be created inside MySQL and mapped to the plugin, which Terraform
  # cannot do (it has no database connection):
  #
  #   CREATE USER 'shipping_svc'@'%' IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS';
  #   GRANT SELECT ON cities.* TO 'shipping_svc'@'%';
  #
  # See README.md. The IAM policies in iam-irsa.tf grant rds-db:connect for
  # exactly these usernames.
  #############################################################################
  iam_database_authentication_enabled = true

  #############################################################################
  # Availability — SINGLE-AZ, a deliberate trade-off
  #
  # TRADE-OFF, accepted knowingly:
  #   Cost     Multi-AZ roughly doubles the instance bill, because a full standby
  #            replica runs continuously in the second AZ.
  #   Exposure An AZ failure or instance failure means MySQL is unavailable until
  #            AWS recovers it — typically minutes, not seconds, and with no
  #            automatic failover target.
  #
  # Why this is defensible for THIS data layer specifically:
  #   MySQL backs shipping (geography reference data — read-mostly, effectively
  #   static) and ratings (a non-critical enrichment feature). Neither is on the
  #   browse-to-checkout path: the catalogue is served from MongoDB, carts from
  #   Redis, and payments from RabbitMQ. A MySQL outage degrades the product
  #   rather than stopping revenue.
  #
  #   This is the "Multi-AZ applied selectively, not uniformly, based on service
  #   criticality" decision from the requirements. If MySQL later takes on
  #   checkout-path data, this flips — set var.rds_multi_az = true, which needs
  #   no other change because the subnet group already spans both AZs.
  #############################################################################
  multi_az = var.rds_multi_az

  db_subnet_group_name   = aws_db_subnet_group.mysql.name
  vpc_security_group_ids = [aws_security_group.rds.id]

  # Private subnets only, no public IP. The instance is reachable exclusively
  # from inside the VPC via the security group rule above.
  publicly_accessible = false

  backup_retention_period = var.rds_backup_retention_period
  backup_window           = "03:00-04:00"
  maintenance_window      = "sun:04:30-sun:05:30"
  copy_tags_to_snapshot   = true

  # Changes are applied in the maintenance window rather than immediately,
  # because on a single-AZ instance an immediate modification can force a
  # restart with no standby to absorb it.
  apply_immediately = false

  skip_final_snapshot       = var.rds_skip_final_snapshot
  final_snapshot_identifier = var.rds_skip_final_snapshot ? null : "${local.name_prefix}-mysql-final"
  deletion_protection       = var.rds_deletion_protection

  tags = {
    Name = "${local.name_prefix}-mysql"
    Role = "shipping-and-ratings-datastore"
  }
}
