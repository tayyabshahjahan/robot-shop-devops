# Robot Shop on AWS EKS

A microservices shop (eight services in Node.js, Java, Python, PHP and Go) run
the way a production platform team would run it: Terraform for AWS,
containers hardened to non-root and read-only, a Helm chart with zero-trust
networking, managed data stores, and (next) a CI/CD pipeline.

| Folder | What it holds |
|---|---|
| [`robot-shop/`](robot-shop/) | The application, its Dockerfiles, local `docker-compose`, and the Helm chart in [`deploy/helm/robot-shop`](robot-shop/deploy/helm/robot-shop) |
| [`robot-shop-infra/bootstrap`](robot-shop-infra/bootstrap) | Terraform remote-state bucket and lock table |
| [`robot-shop-infra/infra`](robot-shop-infra/infra) | VPC, EKS, RDS MySQL, Amazon MQ, ECR, IAM (IRSA, GitHub OIDC), Secrets Manager |
| [`robot-shop-infra/k8s-platform`](robot-shop-infra/k8s-platform) | Cluster add-ons: NGINX ingress, cert-manager, External Secrets, metrics-server |
| [`robot-shop-infra/scripts`](robot-shop-infra/scripts) | Setup, seed, build and deploy scripts, with the [deployment runbook](robot-shop-infra/scripts/README.md) |
| [`Docs/`](Docs/) | Requirements, design notes and timeline |

## Status

- [x] Requirements and architecture
- [x] Terraform (bootstrap applied, infra validated)
- [x] Hardened images, Helm chart, platform add-ons, setup scripts (tested locally)
- [ ] First deploy to EKS
- [ ] CI/CD
- [ ] Autoscaling and failure testing
- [ ] Security validation
- [ ] Monitoring

## Credits

The application is [Stan's Robot Shop](https://github.com/instana/robot-shop)
by Instana, licensed under the Apache License 2.0 (see
[`robot-shop/LICENSE`](robot-shop/LICENSE)). This repository modifies it: new
and hardened Dockerfiles, dependency upgrades, Redis Sentinel and RabbitMQ TLS
support, IAM database authentication, readiness endpoints, and an API
allowlist in the web tier.
