###############################################################################
# Karpenter - node autoscaling
#
# The managed node groups (eks.tf) are the fixed baseline: 2 On-Demand + 2
# Spot nodes that always exist. Karpenter adds nodes on top when pods are
# Pending for lack of room (e.g. the HPAs scaled out), and removes them again
# when they are empty or their pods fit elsewhere.
#
# Why Karpenter rather than Cluster Autoscaler: CAS can only grow the existing
# node groups (one instance type list each, one node at a time per group).
# Karpenter looks at the Pending pods and launches whatever instance fits them
# best from a wide list, which matters most for Spot: many instance types mean
# many capacity pools, so a burst is rarely blocked by one pool running dry.
#
# This file creates the AWS side only:
#   - the controller's IAM role, bound to its ServiceAccount by EKS Pod Identity
#   - the IAM role its nodes run as, with an EKS access entry so they can join
#   - an SQS queue + EventBridge rules that deliver Spot interruption warnings
#     and rebalance recommendations, so Karpenter drains a node *before* AWS
#     reclaims it (2-minute notice) instead of pods simply vanishing
#   - discovery tags on the private subnets and node security group (below,
#     and in locals.tf / eks.tf) that tell Karpenter where to launch nodes
#
# The controller itself, and the NodePools that describe *which* nodes it may
# launch, are installed by k8s-platform/install.sh.
###############################################################################

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "~> 21.25"

  cluster_name = module.eks.cluster_name

  # Controller role, used through EKS Pod Identity (the module's only mode in
  # v21). Named explicitly so it is predictable, like the cluster's roles.
  iam_role_name                   = "${var.cluster_name}-karpenter-controller"
  iam_role_use_name_prefix        = false
  iam_role_description            = "Karpenter controller for EKS cluster ${var.cluster_name}"
  create_pod_identity_association = true
  namespace                       = "kube-system"
  service_account                 = "karpenter"

  # Node role: the same managed policies as the node groups' role (worker
  # node, CNI, ECR read). Karpenter creates the instance profile from it.
  node_iam_role_name            = "${var.cluster_name}-karpenter-node"
  node_iam_role_use_name_prefix = false
  node_iam_role_description     = "Nodes launched by Karpenter in EKS cluster ${var.cluster_name}"

  queue_name       = "${var.cluster_name}-karpenter-interruptions"
  rule_name_prefix = "RobotShopKarpenter"

  tags = local.common_tags
}

###############################################################################
# EKS Pod Identity agent
#
# Karpenter's controller gets its AWS credentials through Pod Identity, which
# needs this agent (a DaemonSet) on the nodes. The other AWS-facing pods here
# still use IRSA; both mechanisms work side by side.
#
# Outside module.eks's `addons` map for the same reason as the EBS CSI driver
# (eks.tf): an addon in that map waits on every value any addon references.
###############################################################################

data "aws_eks_addon_version" "pod_identity" {
  addon_name         = "eks-pod-identity-agent"
  kubernetes_version = module.eks.cluster_version
  most_recent        = true
}

resource "aws_eks_addon" "pod_identity" {
  cluster_name                = module.eks.cluster_name
  addon_name                  = "eks-pod-identity-agent"
  addon_version               = data.aws_eks_addon_version.pod_identity.version
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  # Every node is tainted; the agent must run on all of them.
  configuration_values = jsonencode({
    tolerations = [{ operator = "Exists" }]
  })

  tags = local.common_tags
}
