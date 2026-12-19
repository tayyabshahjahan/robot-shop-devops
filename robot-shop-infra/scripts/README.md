# Deploying Robot Shop to EKS — runbook

Everything after `terraform apply`, in order. Each script is idempotent: if one
fails, fix the cause and run it again.

All of them read endpoints, ARNs and names from `terraform output` (via
`lib.sh`), and refuse to run if `kubectl` points at any cluster other than the
one Terraform built.

## 0. Prerequisites

- `infra/` applied, and `aws eks update-kubeconfig --region <region> --name robot-shop`
- `terraform`, `kubectl`, `helm` (v4), `aws`, `docker`, `python` on the PATH
- A MongoDB Atlas M0 cluster with:
  - network access for the NAT gateway IP: `terraform -chdir=../infra output nat_gateway_public_ips`
  - three database users:

    | Atlas user | Role | Used by |
    |---|---|---|
    | `catalogue` | `read` on `catalogue` | catalogue service |
    | `user` | `readWrite` on `users` | user service |
    | `seed` | `readWrite` on `catalogue` and `users` | `seed-data.sh` only |

## 1. Platform add-ons

```bash
ACME_EMAIL=you@example.com ../k8s-platform/install.sh
```

Installs the gp3 StorageClass, metrics-server, External Secrets (with its IRSA
role), cert-manager (Let's Encrypt issuers only if `ACME_EMAIL` is set) and the
F5 NGINX Ingress Controller behind an NLB. Prints the NLB hostname.

## 2. Secrets

```bash
./setup-mq-users.sh
CATALOGUE_MONGO_URI='mongodb+srv://catalogue:…@cluster0.x.mongodb.net/catalogue?retryWrites=true&w=majority' \
USER_MONGO_URI='mongodb+srv://user:…@cluster0.x.mongodb.net/users?retryWrites=true&w=majority' \
./setup-app-secrets.sh
```

- `setup-mq-users.sh` creates the `payment`, `dispatch` and `keda` broker users
  from a short-lived in-cluster pod (the broker is private), then stores their
  credentials in Secrets Manager.
- `setup-app-secrets.sh` generates the Redis password and stores the two Atlas
  connection strings.

Nothing is written to disk or passed on a command line: values travel through
private temp files and temporary Kubernetes Secrets deleted on exit.

## 3. Images

```bash
./build-push.sh                 # tags every image with the robot-shop commit SHA
```

It refuses to build from uncommitted changes: an image must map to exactly one
commit. Use `TAG=… ./build-push.sh` only for throwaway experiments.

## 4. Data

```bash
TAG=<sha> MONGO_SEED_URI='mongodb+srv://seed:…@cluster0.x.mongodb.net/' ./seed-data.sh
```

- **RDS:** applies the `cities` and `ratings` schemas, loads the 16 MB cities
  dump only when the table is empty, and creates the IAM-authenticated users
  `shipping_svc` and `ratings_svc`.
- **Atlas:** loads products and demo users only when the collections are empty.

## 5. Application

```bash
TAG=<sha> ./deploy-app.sh
# later, with a domain:
TAG=<sha> INGRESS_HOST=shop.example.com TLS_ISSUER=letsencrypt-staging ./deploy-app.sh
```

This writes `../.generated/values-aws.yaml` from Terraform outputs, creates the
`robot-shop` namespace with Pod Security `restricted` enforced, and runs
`helm upgrade --install --rollback-on-failure`. A release that doesn't become
healthy within 10 minutes is rolled back automatically.

Switch to `letsencrypt-prod` only once staging issues a certificate. Production
rate-limits failed validations.

## Checks after the first deploy

```bash
kubectl -n robot-shop get pods,externalsecret,pvc
kubectl -n robot-shop exec deploy/cart -- wget -qO- localhost:8080/ready      # {"redis":true}
kubectl -n robot-shop exec redis-0 -c sentinel -- sh -c \
  'REDISCLI_AUTH=$REDIS_PASSWORD valkey-cli -p 26379 sentinel get-master-addr-by-name mymaster'
```

Then buy something through the NLB hostname. dispatch logs `order <id>` once the
order is consumed.

## Not verified yet

These were tested locally (Docker), not on EKS, because the infrastructure
hasn't been applied:

- IAM database authentication from shipping and ratings to RDS (token
  generation is unit-tested; the real handshake isn't).
- AMQPS to Amazon MQ (TLS code path), and the management API on 443.
- Whether the VPC CNI policy agent lets kubelet health probes through the
  default-deny policy. If pods never become Ready after the chart is applied
  but are healthy with policies removed, this is why.
- Sentinel failover on real node loss. Locally, the frozen-master case recovers
  in about 6 seconds.

## Rollback

```bash
helm -n robot-shop history robot-shop
helm -n robot-shop rollback robot-shop <revision>
```
