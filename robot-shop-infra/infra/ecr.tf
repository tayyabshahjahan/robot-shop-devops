###############################################################################
# Container registry: moved to robot-shop-infra/shared/
#
# Repositories must outlive the cluster (CI pushes while infra/ is destroyed,
# and a rebuilt cluster redeploys the last good images), so they now live in
# the never-destroyed shared/ stack, which adopted them with `import` blocks.
#
# These `removed` blocks make infra/ forget the repositories WITHOUT deleting
# them. Keep them until every copy of infra/ state has been applied once.
###############################################################################

removed {
  from = aws_ecr_lifecycle_policy.services

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_ecr_repository.services

  lifecycle {
    destroy = false
  }
}
