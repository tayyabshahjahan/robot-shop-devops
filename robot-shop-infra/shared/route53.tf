# Public DNS zone for the shop's domain.
#
# Lives here, not in ../infra, because a hosted zone gets four new
# nameservers every time it is created. The registrar (name.com) points at
# those nameservers; if the zone were destroyed with the cluster, every
# rebuild would need a manual registrar change and a DNS propagation wait.
#
# Records inside it are not managed by Terraform: ExternalDNS (in the
# cluster) creates the alias to the load balancer, and cert-manager writes
# short-lived TXT records to prove ownership to Let's Encrypt.

resource "aws_route53_zone" "public" {
  count = var.dns_zone_name == "" ? 0 : 1

  name    = var.dns_zone_name
  comment = "robot-shop public zone; records managed by ExternalDNS and cert-manager"

  # Destroying the zone breaks the domain until the registrar is updated.
  lifecycle {
    prevent_destroy = true
  }
}
