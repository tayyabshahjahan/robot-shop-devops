###############################################################################
# VPC
#
# terraform-aws-modules/vpc/aws creates the Internet Gateway, the public and
# private route tables, the routes, and the subnet/route-table associations as
# part of building the subnets — they are not separate resources to declare.
###############################################################################

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.6"

  name = "${local.name_prefix}-vpc"
  cidr = var.vpc_cidr

  azs             = local.azs
  private_subnets = local.private_subnet_cidrs
  public_subnets  = local.public_subnet_cidrs

  # Required for EKS: the kubelet and several controllers resolve internal
  # service endpoints by DNS name, and RDS/Amazon MQ are reachable only via
  # their DNS names.
  enable_dns_hostnames = true
  enable_dns_support   = true

  #############################################################################
  # NAT Gateway — deliberate single point of failure
  #
  # single_nat_gateway = true creates ONE NAT Gateway, placed by the module in
  # the first public subnet (AZ1), and points the route tables of every private
  # subnet at it.
  #
  # TRADE-OFF, accepted knowingly:
  #   Cost      ~$32/mo per NAT Gateway plus data processing. One instead of two
  #             roughly halves the largest fixed line item in this VPC, which
  #             matters against the project's startup budget ceiling.
  #   Exposure  If AZ1 fails, private subnets in ALL AZs lose OUTBOUND internet
  #             access — image pulls from public registries, calls to external
  #             APIs, OS package fetches.
  #
  # What this does NOT break, and why the HA target still holds:
  #   - Inbound traffic (ALB across both public subnets) is unaffected.
  #   - Pod-to-pod and pod-to-RDS/MQ traffic stays inside the VPC.
  #   - Pod rescheduling onto surviving nodes is unaffected, PROVIDED the image
  #     is already cached on the node or pulled from ECR through a VPC endpoint
  #     rather than over NAT.
  #
  # The honest residual risk is a cold pull of an uncached public image during
  # an AZ1 outage. Set one_nat_gateway_per_az = true (and single_nat_gateway =
  # false) to remove it for roughly $32/mo more.
  #############################################################################
  enable_nat_gateway     = true
  single_nat_gateway     = true
  one_nat_gateway_per_az = false

  # Subnet tags drive Kubernetes load balancer subnet discovery — see the
  # explanation in locals.tf.
  public_subnet_tags  = local.public_subnet_tags
  private_subnet_tags = local.private_subnet_tags

  # Instances in public subnets get a public IP. Only NAT Gateways and any
  # future bastion live here; no application workload runs in a public subnet.
  map_public_ip_on_launch = true

  public_subnet_names  = [for az in local.azs : "${local.name_prefix}-public-${az}"]
  private_subnet_names = [for az in local.azs : "${local.name_prefix}-private-${az}"]

  tags = local.common_tags
}
