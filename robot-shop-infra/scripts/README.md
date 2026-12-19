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
F5 NGINX Ingress Controller behind an NLB, then Argo CD with the `robot-shop`
Application. Prints the NLB hostname and how to reach the Argo CD UI.

`GIT_BRANCH=<branch>` points Argo CD at a branch other than `main`, for testing
chart changes before merging.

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

Normally CI does this: every merge to `main` that touches `robot-shop/` runs
`.github/workflows/release.yml`, which builds the changed images, blocks on any
fixable CRITICAL vulnerability, pushes to ECR and commits the new tags to
`robot-shop/deploy/environments/dev/values.yaml`.

By hand (first deploy, or CI unavailable):

```bash
./build-push.sh                 # tags every image with the current commit SHA
SERVICES="cart web" ./build-push.sh
```

It refuses to build from uncommitted changes: an image must map to exactly one
commit. Tags are immutable in ECR, so a tag that already exists is skipped.
After a manual build, put the tag in `environments/dev/values.yaml` and commit
it, or Argo CD will keep running the old one.

## 4. Data

```bash
TAG=<sha> MONGO_SEED_URI='mongodb+srv://seed:…@cluster0.x.mongodb.net/' ./seed-data.sh
```

- **RDS:** applies the `cities` and `ratings` schemas, loads the 16 MB cities
  dump only when the table is empty, and creates the IAM-authenticated users
  `shipping_svc` and `ratings_svc`.
- **Atlas:** loads products and demo users only when the collections are empty.

## 5. Application (GitOps)

Argo CD is installed by `install.sh` in step 1 and owns the deploy. It watches
`main` and applies the chart with two values files:

| File | Holds | Changed by |
|---|---|---|
| `robot-shop/deploy/helm/robot-shop/values.yaml` | how each service runs | people, through PRs |
| `robot-shop/deploy/environments/dev/values.yaml` | which image tag each service runs, registry, IRSA ARNs | the release workflow (and people) |

RDS and MQ hostnames are not in Git: Terraform writes them to the
`robot-shop/endpoints` secret and External Secrets syncs them.

```bash
kubectl -n argocd get application robot-shop        # SYNC STATUS / HEALTH
kubectl -n argocd port-forward svc/argocd-server 8443:443   # UI at https://localhost:8443
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

After every sync, a post-sync Job (`smoke-test`) makes a real purchase through
`web`. A failing smoke test marks the sync as failed in Argo CD.

**Rollback** is a Git operation: revert the `deploy(dev): …` commit and push.
Argo CD reverts the cluster within about three minutes. Changes made with
`kubectl edit` are undone the same way, because self-heal is on.

**Break-glass** (Argo CD itself broken):

```bash
./deploy-app.sh     # helm upgrade --install with the same two values files
```

Argo CD will adopt the result once it is back, as long as Git matches.

### Domain and TLS (later)

Set `ingress.host` and `ingress.tls` in `environments/dev/values.yaml`. Use
`letsencrypt-staging` until a certificate issues, then `letsencrypt-prod`;
production rate-limits failed validations.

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

- Sentinel failover on real node loss. Locally, the frozen-master case recovers
  in about 6 seconds. Planned for the Phase 6 failure tests.

Verified on EKS: IAM database authentication to RDS, AMQPS to Amazon MQ, and
kubelet probes passing the default-deny network policies.
