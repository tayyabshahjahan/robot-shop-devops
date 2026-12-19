###############################################################################
# Data sources — account/region context used to build ARNs by hand.
###############################################################################

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

# Availability zones actually usable in this region. Filtered to
# "opt-in-not-required" so that opt-in regions (which require separate account
# enablement) are never selected, and to exclude local/wavelength zones which
# cannot host EKS node groups or RDS instances.
data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}
