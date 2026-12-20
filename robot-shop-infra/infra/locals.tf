###############################################################################
# Locals — derived values and shared tag sets.
###############################################################################

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # Take the first N available AZs deterministically.
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)

  ###########################################################################
  # Subnet layout
  #
  # Derived from vpc_cidr rather than hardcoded, so changing the VPC range
  # does not require editing four separate CIDR literals.
  #
  # /20 per subnet (4,091 usable addresses) rather than the more common /24.
  # This is not over-provisioning — it is a hard requirement of the AWS VPC
  # CNI, which assigns every POD a real routable address from the subnet it
  # runs in. A /24 would cap the cluster at ~250 pods per AZ including
  # DaemonSets, and pod scheduling would begin failing with "insufficient IP
  # addresses" long before CPU or memory ran out. Cheap insurance: unused
  # address space costs nothing.
  #
  # With a 10.0.0.0/16 VPC this yields:
  #   private: 10.0.0.0/20,   10.0.16.0/20
  #   public:  10.0.128.0/20, 10.0.144.0/20
  #
  # Private subnets are allocated from the bottom of the range and public from
  # the middle, leaving contiguous gaps on both sides for later growth (a third
  # AZ, or dedicated database/intra subnets) without renumbering anything.
  ###########################################################################
  private_subnet_cidrs = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnet_cidrs  = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 4, i + 8)]

  name_prefix = "${var.project_name}-${var.environment}"

  common_tags = merge(
    {
      Project     = "robot-shop"
      Environment = var.environment
      ManagedBy   = "terraform"
      Repository  = var.github_repository != "" ? var.github_repository : "unset"
    },
    var.additional_tags,
  )

  ###########################################################################
  # Kubernetes subnet discovery tags
  #
  # The AWS Load Balancer Controller finds subnets by tag, not by
  # configuration. Without these, an Ingress provisions no load balancer and
  # fails with "could not discover subnets" — a failure that surfaces in
  # Phase 4 and looks like a controller bug rather than a networking gap.
  #
  #   kubernetes.io/role/elb=1           -> eligible for internet-facing LBs
  #   kubernetes.io/role/internal-elb=1  -> eligible for internal LBs
  #   kubernetes.io/cluster/<name>=shared -> subnet may be used by this cluster
  #                                          and is not owned exclusively by it
  ###########################################################################
  cluster_shared_tag = {
    "kubernetes.io/cluster/${var.cluster_name}" = "shared"
  }

  public_subnet_tags = merge(local.cluster_shared_tag, {
    "kubernetes.io/role/elb" = "1"
  })

  private_subnet_tags = merge(local.cluster_shared_tag, {
    "kubernetes.io/role/internal-elb" = "1"
    # Karpenter launches nodes into subnets carrying this tag (karpenter.tf).
    "karpenter.sh/discovery" = var.cluster_name
  })

  ###########################################################################
  # Secrets Manager placeholder secret names
  #
  # Declared here so both secrets.tf (creation) and the IRSA policy in
  # iam-irsa.tf (which must be scoped to exactly these three ARNs) derive from
  # one list. Adding a secret in one place and forgetting the other is the
  # obvious failure mode this avoids.
  ###########################################################################
  mq_secret_names = [
    "mq-payment-credentials",
    "mq-dispatch-credentials",
    "mq-keda-credentials",
  ]

  ###########################################################################
  # Other application secrets (non-RabbitMQ), same pattern: empty containers,
  # values put in out of band, readable by External Secrets and nothing else.
  #
  #   mongodb-uri  {"uri": "mongodb+srv://..."}  the Atlas connection string
  #   redis-auth   {"password": "..."}           shared by Redis, Sentinel and
  #                                              the cart and user services
  ###########################################################################
  app_secret_names = [
    "mongodb-uri",
    "redis-auth",
  ]
}
