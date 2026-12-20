###############################################################################
# EKS cluster and managed node groups
###############################################################################

locals {
  # EKS/Terraform express taint effects in SCREAMING_SNAKE_CASE; the Kubernetes
  # API (and therefore any toleration written into an addon's configuration)
  # uses CamelCase. Mapped rather than string-munged so an unsupported effect
  # fails loudly at plan time.
  k8s_taint_effects = {
    NO_SCHEDULE        = "NoSchedule"
    PREFER_NO_SCHEDULE = "PreferNoSchedule"
    NO_EXECUTE         = "NoExecute"
  }

  #############################################################################
  # CoreDNS tolerations — derived, not hand-written
  #
  # THE PROBLEM THIS SOLVES:
  #   Both node groups carry a NoSchedule taint (dedicated=critical and
  #   capacity-type=spot). That is intentional — it forces every workload to
  #   declare which capacity pool it belongs in instead of landing wherever
  #   there is room. But taints apply to system workloads too, and the cluster
  #   has no untainted nodes at all.
  #
  #   kube-proxy and vpc-cni survive this: they are DaemonSets that ship with a
  #   blanket toleration for every taint. CoreDNS does not. It is a Deployment
  #   whose default tolerations cover only the control-plane and
  #   CriticalAddonsOnly taints, so on this cluster its pods would sit Pending
  #   forever with "0/7 nodes are available: node(s) had untolerated taint".
  #
  #   The symptom is not an obvious scheduling error. It is that in-cluster DNS
  #   never works: every service-to-service lookup in Robot Shop fails, RDS and
  #   Amazon MQ hostnames do not resolve, and the whole thing looks like a
  #   networking or Helm problem in Phase 4.
  #
  # THE FIX:
  #   Pass tolerations for both taints into the CoreDNS addon's configuration.
  #   These are generated from var.node_groups rather than duplicated by hand,
  #   so adding or changing a taint keeps DNS schedulable automatically.
  #############################################################################
  node_taint_tolerations = distinct(flatten([
    for ng_name, ng in var.node_groups : [
      for taint_name, taint in ng.taints : {
        key      = taint.key
        operator = taint.value == null ? "Exists" : "Equal"
        value    = coalesce(taint.value, "")
        effect   = local.k8s_taint_effects[taint.effect]
      }
    ]
  ]))
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.25"

  # NOTE ON MODULE VERSION: v21 renamed most top-level inputs from v20
  # (cluster_name -> name, cluster_version -> kubernetes_version,
  # cluster_endpoint_* -> endpoint_*, cluster_addons -> addons). Examples found
  # online for v19/v20 will not apply cleanly here.
  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id = module.vpc.vpc_id

  # Worker nodes run only in private subnets. Nothing in the data path is
  # directly reachable from the internet; inbound traffic arrives via a load
  # balancer in the public subnets.
  subnet_ids = module.vpc.private_subnets

  #############################################################################
  # API server endpoint access
  #
  # Private access ON:  in-VPC clients (nodes, and any future CI runner inside
  #                     the VPC) reach the API server without leaving the VPC.
  # Public access ON:   but restricted to var.eks_public_access_cidrs, because
  #                     the initial apply and all Phase 4 kubectl work happen
  #                     from a laptop outside the VPC. Without this there would
  #                     be no way to reach the cluster short of a bastion or VPN.
  #
  # The CIDR list is the entire control here. An unrestricted public endpoint
  # would leave the Kubernetes API reachable from the whole internet, protected
  # only by authentication — which is why variables.tf refuses 0.0.0.0/0.
  #############################################################################
  endpoint_private_access      = true
  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.eks_public_access_cidrs

  # Creates the cluster's IAM OIDC identity provider, which is the foundation
  # every IRSA role in iam-irsa.tf trusts. Without it, none of those roles can
  # be assumed by a ServiceAccount.
  enable_irsa = true

  #############################################################################
  # Cluster admin access for the identity running this apply
  #
  # NOT OPTIONAL IN PRACTICE: this defaults to FALSE in module v21. Left at the
  # default, the cluster would be created with no access entry for the local
  # admin user running Terraform — the apply succeeds, and then every kubectl
  # command fails with "error: You must be logged in to the server
  # (Unauthorized)", with no straightforward way back in.
  #
  # Set true so the local IAM admin identity that applies this config gets a
  # cluster-admin access entry, which is what makes Phase 4 possible.
  #
  # When CI eventually applies this config, the CI role becomes the creator
  # identity for any NEW cluster it builds. For this existing cluster, the CI
  # role needs its own explicit access entry added to `access_entries` below —
  # it does not inherit one.
  #############################################################################
  enable_cluster_creator_admin_permissions = true

  #############################################################################
  # IAM roles for the cluster and nodes — module defaults, explicitly named
  #
  # The module builds both roles with the correct AWS managed policies
  # (AmazonEKSClusterPolicy for the control plane; AmazonEKSWorkerNodePolicy,
  # AmazonEKS_CNI_Policy and the ECR read policy for nodes — the last is what
  # lets kubelet pull the eight images from ECR without extra configuration).
  #
  # Only the NAMES are overridden, and only so they are predictable: the CI
  # role's IAM permissions in iam-github-oidc.tf are scoped by name pattern
  # rather than by wildcard, which requires knowing the names up front.
  #############################################################################
  iam_role_name                 = "${var.cluster_name}-cluster-role"
  iam_role_use_name_prefix      = false
  node_iam_role_name            = "${var.cluster_name}-node-role"
  node_iam_role_use_name_prefix = false

  # Nodes Karpenter launches join this security group, found by this tag, so
  # they get the same rules as the node groups (including reaching RDS and
  # the broker, whose security groups allow this group).
  node_security_group_tags = {
    "karpenter.sh/discovery" = var.cluster_name
  }

  #############################################################################
  # Cluster addons
  #
  # before_compute = true on vpc-cni: the CNI must be installed and configured
  # BEFORE the first node registers, otherwise early pods can come up with no
  # working network and need a restart to recover.
  #
  # CoreDNS is intentionally left to install after compute — it is a Deployment
  # and needs schedulable nodes to exist first.
  #############################################################################
  addons = {
    vpc-cni = {
      most_recent    = true
      before_compute = true

      #########################################################################
      # NetworkPolicy enforcement — OFF unless switched on here
      #
      # Kubernetes accepts NetworkPolicy objects on any cluster, but only a
      # network plugin that implements them actually filters traffic. The VPC
      # CNI ships its policy agent disabled, so without this flag every
      # default-deny policy in the Helm chart would apply cleanly and then do
      # nothing at all — the most dangerous kind of security control, one that
      # looks present and is not.
      #
      # The value is the STRING "true": the addon's schema types it as a string.
      #########################################################################
      configuration_values = jsonencode({
        enableNetworkPolicy = "true"
      })
    }

    kube-proxy = {
      most_recent = true
    }

    coredns = {
      most_recent = true

      # See the local.node_taint_tolerations comment above — without these
      # tolerations cluster DNS never schedules on this cluster.
      configuration_values = jsonencode({
        tolerations = local.node_taint_tolerations
      })
    }
  }

  #############################################################################
  # Managed node groups
  #
  # Both groups span every private subnet, so the EKS-managed Auto Scaling
  # group can place and replace nodes in either AZ. This is what delivers the
  # "tolerate single node failure and AZ-level failure for pod rescheduling"
  # requirement — capacity exists in more than one AZ at all times, since
  # min_size is 2 for both groups.
  #############################################################################
  eks_managed_node_groups = {
    for ng_name, ng in var.node_groups : ng_name => {
      # Node group name falls back to the map key ("ondemand-critical",
      # "spot-general"), which is already the intended name.

      subnet_ids = module.vpc.private_subnets

      min_size     = ng.min_size
      desired_size = ng.desired_size
      max_size     = ng.max_size

      capacity_type  = ng.capacity_type
      instance_types = ng.instance_types

      # Pinned explicitly rather than left to the module default. Amazon Linux
      # 2 reached end of life, and an implicit AMI family change is not
      # something that should arrive silently in a plan. Both instance types in
      # use are x86_64.
      ami_type = "AL2023_x86_64_STANDARD"

      # The module default root volume of 20 GB is tight for eight polyglot
      # images plus container logs; disk-pressure eviction is a slow, confusing
      # failure to diagnose. 50 GB of gp3 costs a few dollars a month.
      #
      # NOTE — this is deliberately block_device_mappings and NOT `disk_size`.
      # `disk_size` is only honoured when use_custom_launch_template = false,
      # and this module creates a custom launch template by default (it needs
      # one for custom security groups and tag propagation). Setting disk_size
      # here is accepted by the type checker and then SILENTLY IGNORED — the
      # nodes come up with the 20 GB default and nothing in the plan says
      # otherwise. Verified against the plan output: with disk_size the launch
      # template had no block device mappings at all.
      block_device_mappings = {
        root = {
          device_name = "/dev/xvda" # AL2023 root device
          ebs = {
            volume_size = 50
            volume_type = "gp3"
            # Node root volumes hold container image layers, emptyDir volumes,
            # and logs — all of which can contain application data.
            encrypted             = true
            delete_on_termination = true
          }
        }
      }

      labels = ng.labels
      taints = ng.taints

      # Roll no more than a third of the group at once during version or
      # launch-template updates, so an upgrade cannot drain capacity faster
      # than replacements come up.
      update_config = {
        max_unavailable_percentage = 33
      }

      tags = merge(local.common_tags, {
        Name = "${var.cluster_name}-${ng_name}"
      })
    }
  }

  tags = local.common_tags
}

###############################################################################
# EBS CSI driver - required for any PersistentVolumeClaim
#
# EKS does not install a storage driver by default. Without this addon the
# Redis StatefulSet's PVCs sit Pending forever with "waiting for a volume to be
# created by the external provisioner", and nothing else fails loudly.
#
# WHY OUTSIDE module.eks's `addons` map: Terraform evaluates that map as one
# value, so every addon in it waits for every value it references. With this
# addon's IRSA role ARN in the map, vpc-cni (which must exist before nodes can
# become Ready) also waited on the IAM role - and when the role failed to
# create, no addon was installed, nodes stayed NotReady and both node groups
# failed. Kept separate, the networking addons depend on the cluster alone.
# Installed after the node groups, which its DaemonSet needs anyway.
#
# Two components, two toleration settings:
#   controller  a Deployment - same problem as CoreDNS, so it gets the same
#               derived tolerations.
#   node        a DaemonSet that mounts volumes on each host. It must run on
#               EVERY node a stateful pod could land on, so it tolerates all
#               taints rather than a list that could drift.
#
# Credentials come from the IRSA role in iam-irsa.tf (AWS managed
# AmazonEBSCSIDriverPolicy), not from the node role - giving every pod on every
# node the ability to create and attach EBS volumes would be a much wider grant
# than one controller needs.
###############################################################################

data "aws_eks_addon_version" "ebs_csi" {
  addon_name         = "aws-ebs-csi-driver"
  kubernetes_version = module.eks.cluster_version
  most_recent        = true
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name             = module.eks.cluster_name
  addon_name               = "aws-ebs-csi-driver"
  addon_version            = data.aws_eks_addon_version.ebs_csi.version
  service_account_role_arn = aws_iam_role.ebs_csi.arn

  configuration_values = jsonencode({
    controller = {
      tolerations = local.node_taint_tolerations
    }
    node = {
      tolerateAllTaints = true
    }
  })

  # The controller is a Deployment: it needs schedulable nodes to go ACTIVE.
  depends_on = [module.eks]

  tags = local.common_tags
}
