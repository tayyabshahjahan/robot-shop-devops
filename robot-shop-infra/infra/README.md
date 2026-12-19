# Robot Shop — Core AWS Infrastructure

Terraform for the AWS layer beneath the Robot Shop microservices: network, EKS
cluster, container registries, managed data services, IAM, and the OIDC
federation that future CI applies will use.

Kubernetes-layer resources are deliberately **not** here — see
[Scope boundaries](#scope-boundaries).

---

## Contents

- [Prerequisites and ordering](#prerequisites-and-ordering)
- [First apply](#first-apply)
- [Post-apply steps](#post-apply-steps-required-before-phase-4)
- [Who applies this, and the unused CI role](#who-applies-this-and-the-unused-ci-role)
- [Documented trade-offs](#documented-trade-offs)
- [Scope boundaries](#scope-boundaries)
- [File map](#file-map)
- [Verification status](#verification-status)
- [Teardown](#teardown)

---

## Prerequisites and ordering

| | |
|---|---|
| Terraform | >= 1.9.0 (cross-variable validation is used in `variables.tf`) |
| AWS credentials | An IAM admin identity — see [below](#who-applies-this-and-the-unused-ci-role) |
| `../bootstrap` | **Applied already.** This project's backend cannot initialise otherwise. |

```
../bootstrap   terraform apply   ->  creates the state bucket + lock table
      ↓
  this project terraform init    ->  connects to that bucket
```

Running `terraform init` here before the bootstrap project exists fails with
`Failed to get existing workspaces: S3 bucket "..." does not exist`. That is the
symptom of wrong ordering, not a broken backend block.

### The backend cannot use variables

Terraform backend blocks accept no variables, locals, or interpolation of any
kind — `bucket = var.state_bucket` is a parse error, not a style problem. The
values from the bootstrap outputs are therefore supplied at init time via a
**partial configuration**:

```bash
cp backend.hcl.example backend.hcl     # gitignored
# paste the bootstrap outputs into backend.hcl
terraform init -backend-config=backend.hcl
```

Get the values with `cd ../bootstrap && terraform output`.

If you would rather hardcode them, edit the `backend "s3"` block in
[versions.tf](versions.tf) directly and run a plain `terraform init` — the
partial-config approach just keeps environment-specific wiring out of committed
code.

> The same two values also appear as `state_bucket_name` and
> `state_lock_table_name` variables. Those do **not** configure the backend —
> they scope the CI role's IAM policy, which is ordinary Terraform code and
> *can* use variables. Same values in two places is an unavoidable consequence
> of the backend restriction. Both have working fallbacks, so neither is
> required to get started.

---

## First apply

```bash
cp terraform.tfvars.example terraform.tfvars
```

Two values are required; everything else has a working default.

```hcl
# Your public IP — find it with: curl -s https://checkip.amazonaws.com
eks_public_access_cidrs = ["203.0.113.42/32"]

# Repository allowed to assume the CI role
github_repository = "your-org/robot-shop-infra"
```

`eks_public_access_cidrs` has no default on purpose: the only safe default would
be your own address, and Terraform cannot know it. A validation rule rejects
`0.0.0.0/0`, which would leave the Kubernetes API server reachable from the
whole internet.

```bash
terraform init -backend-config=backend.hcl
terraform plan      # expect ~109 resources to add
terraform apply     # 20-25 minutes: EKS ~15, RDS ~10, MQ ~15 (in parallel)
```

Then:

```bash
aws eks update-kubeconfig --region us-east-1 --name robot-shop
kubectl get nodes    # expect 4 nodes: 2 on-demand + 2 spot
```

---

## Post-apply steps (required before Phase 4)

Things this Terraform deliberately does not do, because they need a running
broker, database or cluster. Each is now a script in [`../scripts`](../scripts),
run in the order given in [`../scripts/README.md`](../scripts/README.md).

| Step | Script | Why not Terraform |
|---|---|---|
| Cluster add-ons: ingress, cert-manager, External Secrets, metrics-server, gp3 StorageClass | `../k8s-platform/install.sh` | Kubernetes layer, versioned separately from AWS infrastructure |
| RabbitMQ users `payment`, `dispatch`, `keda` with per-vhost permissions, and their credentials in Secrets Manager | `setup-mq-users.sh` | The Amazon MQ API can only create full-access users |
| Redis password and the two Atlas connection strings | `setup-app-secrets.sh` | Values, not infrastructure; no `_secret_version` resource exists, so filling them creates no drift |
| MySQL schemas, cities data, IAM database users `shipping_svc` / `ratings_svc` | `seed-data.sh` (db-seed Job) | Terraform has no database connection; RDS is private |
| Atlas catalogue and demo users | `seed-data.sh` (mongosh Job) | Atlas is managed outside Terraform |

### RabbitMQ permissions (vhost `/`)

Tested against the application code on RabbitMQ 3.13 (the Amazon MQ engine
version). Both services declare the exchange, queue and binding on start-up, so
both need configure rights, and binding needs write on the queue plus read on
the exchange — "publish-only" and "consume-only" are not expressible.

| User | Configure | Write | Read |
|---|---|---|---|
| `payment` | `^(robot-shop\|orders)$` | `^(robot-shop\|orders)$` | `^robot-shop$` |
| `dispatch` | `^(robot-shop\|orders)$` | `^orders$` | `^(robot-shop\|orders)$` |
| `keda` | none | none | none — `monitoring` tag, reads queue depth over HTTP |

`payment` cannot consume from `orders` (verified: 403).

### MySQL IAM users (created by the seed job)

```sql
CREATE USER IF NOT EXISTS 'shipping_svc'@'%' IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS' REQUIRE SSL;
GRANT SELECT ON cities.* TO 'shipping_svc'@'%';
CREATE USER IF NOT EXISTS 'ratings_svc'@'%' IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS' REQUIRE SSL;
GRANT SELECT, INSERT, UPDATE ON ratings.* TO 'ratings_svc'@'%';
```

The usernames must match `terraform output rds_iam_db_usernames`: they are part
of the `rds-db:connect` resource ARN, and a mismatch surfaces as a MySQL
authentication error rather than an IAM denial.

### ServiceAccounts

The Helm chart creates `shipping-sa` and `ratings-sa` with the IRSA annotation,
filled from `terraform output irsa_role_arns` by `deploy-app.sh` — never typed.

---

## Who applies this, and the unused CI role

**This project's initial apply runs locally, under a long-lived IAM admin user.**

That is the standard way a brand-new AWS account is bootstrapped: OIDC
federation cannot be what creates OIDC federation. There is no role to assume
until this config has been applied at least once.

So the GitHub OIDC provider and CI role in
[iam-github-oidc.tf](iam-github-oidc.tf) are **outputs of this process, not
participants in it**. No provider block assumes any role; nothing in this project
uses them. They will sit unused until a workflow is wired up. That is expected.

### Handing over to CI

```bash
terraform output -raw ci_workflow_snippet   # ready-to-paste job config
terraform output ci_trusted_subject         # the exact claim the role trusts
```

Two things are still needed first:

1. **An EKS access entry for the CI role.** Cluster admin was granted to the
   *creator* identity (your admin user) via
   `enable_cluster_creator_admin_permissions`. The CI role does not inherit it
   and cannot run `kubectl` until an access entry is added.

2. **Validation of the CI IAM policies against a real plan and apply.** They are
   written from the known resource set and are structurally sound, but a
   least-privilege IaC policy is arrived at iteratively. Expect to add one or two
   actions on the first CI run.

Once CI is applying successfully, **delete the admin user's access keys.**
Replacing them is the entire point of this file.

### On the CI role's scope

The role is explicitly not `AdministratorAccess`, but it is still powerful — it
can delete this environment. That is inherent: an IaC role that cannot destroy
also cannot converge.

Being straight about what is and isn't achievable: many AWS create-shaped actions
cannot be resource-scoped at all. There is no ARN for a VPC that doesn't exist
yet, so `ec2:CreateVpc` can only ever be granted on `*`. That is the IAM model,
not a shortcut. What *is* applied:

- Split across four policies by service — no `ec2:*`, `iam:*`, or `rds:*` blanket grants
- `aws:RequestedRegion` locked on every regional statement
- Resource-scoped wherever an ARN is knowable: state bucket, lock table, the
  eight ECR repos, this cluster, this database, this project's secrets, and IAM
  roles matching the project name prefixes
- `iam:PassRole` narrowed to this project's roles **and** to the three services
  that legitimately receive them — this is the control that blocks the classic
  privilege-escalation path
- `iam:CreateServiceLinkedRole` constrained by `iam:AWSServiceName`

The mitigations that matter most are the branch restriction in the trust policy,
a permissions boundary (`ci_role_permissions_boundary_arn`), and branch
protection requiring review.

### The trust policy is the security boundary

The role trusts exactly one subject claim:

```
repo:<owner>/<repo>:ref:refs/heads/main
```

Matched with `StringEquals`, not `StringLike`. Consequences worth knowing:

- **Pull request workflows cannot assume this role** — their claim is
  `pull_request`, not `ref:refs/heads/main`. This is correct for a role that can
  apply infrastructure; `terraform plan` on untrusted fork code should not hold
  credentials. Give PRs a separate read-only role if speculative plans are wanted.
- Tag-triggered runs and `workflow_dispatch` from other branches are also
  refused. Add further exact values if needed.
- Consider scoping to a GitHub *environment*
  (`repo:owner/repo:environment:production`) to add approval gates on top.

The commented-out anti-patterns in that file are all real, commonly-copied
misconfigurations. The worst is omitting the `sub` condition entirely: the policy
still *looks* scoped because it names GitHub's provider, but GitHub issues tokens
to every public repository, so the role becomes assumable by anyone.

---

## Documented trade-offs

Each is explained at length in a comment block at the relevant resource. Summary:

| Decision | Saves | Costs | Where |
|---|---|---|---|
| **Single NAT Gateway** in AZ1 | ~$32/mo | AZ1 failure removes *outbound* internet for private subnets in **all** AZs. Inbound (ALB), pod-to-pod, and pod-to-RDS/MQ traffic are unaffected, as is rescheduling — the residual risk is a cold pull of an uncached public image during an AZ1 outage. | [vpc.tf](vpc.tf) |
| **Single-AZ RDS** | ~50% of the instance bill | An instance or AZ failure means minutes of MySQL unavailability with no failover target. Defensible because MySQL backs shipping (static reference data) and ratings (non-critical) — neither is on the browse-to-checkout path. This is the "Multi-AZ selectively, based on criticality" decision. | [rds.tf](rds.tf) |
| **Single-instance Amazon MQ** | ~2/3 of the broker bill | Broker or AZ failure stops message flow until AWS replaces it. Survivable because payment→dispatch is asynchronous by design — **provided payment retries failed publishes rather than dropping orders.** That is an application-level requirement created by this decision; verify it in Phase 4. | [mq.tf](mq.tf) |
| **Both node groups tainted** | Explicit workload placement | No untainted nodes exist, so CoreDNS needs tolerations injected or in-cluster DNS never schedules. Handled automatically — see below. | [eks.tf](eks.tf) |
| **Provisioned-but-unused CI role** | — | Looks like dead configuration. It is the necessary first step out of long-lived admin keys. | [iam-github-oidc.tf](iam-github-oidc.tf) |

### Two things worth flagging explicitly

**CoreDNS and the taints.** Both node groups carry a `NoSchedule` taint, so the
cluster has *no* untainted nodes. `kube-proxy` and `vpc-cni` survive this —
they're DaemonSets with blanket tolerations. CoreDNS does not: it's a Deployment
tolerating only control-plane and `CriticalAddonsOnly` taints, so its pods would
sit `Pending` forever.

The symptom would not look like a scheduling problem. It would look like in-cluster
DNS simply never working — every service-to-service lookup failing, RDS and MQ
hostnames not resolving — surfacing in Phase 4 as an apparent Helm or CNI bug.

Resolved by injecting tolerations into the CoreDNS addon's
`configuration_values`, **generated from `var.node_groups`** rather than
hand-written, so changing a taint keeps DNS schedulable automatically. Verified in
the plan output:

```json
{"tolerations":[
  {"effect":"NoSchedule","key":"dedicated","operator":"Equal","value":"critical"},
  {"effect":"NoSchedule","key":"capacity-type","operator":"Equal","value":"spot"}]}
```

Your own workloads need matching tolerations plus a `workload-tier` nodeSelector.

**Amazon MQ subnets.** The request was single-instance *and* deployed into both
private subnets. AWS permits exactly one subnet for `SINGLE_INSTANCE` and
requires several for `CLUSTER_MULTI_AZ` — passing both to a single-instance
broker fails at apply with `You must specify exactly one subnet`. Since the
single-instance cost trade-off was the deliberate decision, the subnet list
follows from it: `local.mq_subnet_ids` selects one subnet now and both
automatically if `mq_deployment_mode` is switched to `CLUSTER_MULTI_AZ`. Nothing
else needs changing to move to HA.

### Subnet sizing

Subnets are `/20` (4,091 usable addresses), not the more common `/24`. This is a
hard requirement of the AWS VPC CNI, which gives **every pod** a real routable
subnet address. A `/24` would cap the cluster around 250 pods per AZ including
DaemonSets, and scheduling would fail with "insufficient IP addresses" long
before CPU or memory ran out. Unused address space costs nothing.

---

## Scope boundaries

Deliberately **not** in this project:

| Excluded | Why |
|---|---|
| Route 53, ACM | No domain registered yet |
| Nginx Ingress, cert-manager, External Secrets, metrics-server, Helm releases | Kubernetes layer: `../k8s-platform` and the app chart in `robot-shop/deploy/helm` |
| MongoDB Atlas itself | Free-tier M0, set up in the Atlas console; no Atlas provider in `versions.tf`. Its connection strings *are* stored here, in the `robot-shop/mongodb-uri` secret container, and reach the cluster through External Secrets |
| RabbitMQ users beyond admin, and all secret *values* | Require a live broker; see [post-apply](#post-apply-steps-required-before-phase-4) |
| MySQL schemas and users | Require a database connection Terraform does not have |
| AWS Load Balancer Controller / cluster-autoscaler | Not needed yet: the NLB comes from EKS's built-in cloud controller, and node counts are fixed per group. The EBS CSI driver *is* here (addon + IRSA role), because the Redis PVCs need it |
| RDS Performance Insights, CloudWatch log exports | Not requested; both are cheap additions if wanted |

If Atlas needs to allow traffic from this VPC, its network access list wants
`terraform output nat_gateway_public_ips` — the single NAT Gateway address that
all outbound traffic appears from.

---

## File map

| File | Contents |
|---|---|
| [versions.tf](versions.tf) | Terraform/provider pinning, S3 backend partial config |
| [providers.tf](providers.tf) | AWS provider, `default_tags` |
| [variables.tf](variables.tf) | All inputs, with validation rules |
| [locals.tf](locals.tf) | Derived subnet CIDRs, tag sets, Kubernetes discovery tags |
| [data.tf](data.tf) | Account/region/AZ lookups |
| [vpc.tf](vpc.tf) | VPC module — subnets, IGW, NAT, route tables |
| [eks.tf](eks.tf) | Cluster, addons, node groups, CoreDNS toleration derivation |
| [ecr.tf](ecr.tf) | Hands the ECR repositories over to `../shared` (`removed` blocks) |
| [rds.tf](rds.tf) | MySQL instance, subnet group, security group |
| [mq.tf](mq.tf) | RabbitMQ broker, security group, admin password |
| [secrets.tf](secrets.tf) | 3 empty placeholder secrets, plus `robot-shop/endpoints` (RDS and MQ hostnames, written by Terraform) |
| [iam-irsa.tf](iam-irsa.tf) | IRSA roles: shipping, ratings, external-secrets |
| [iam-github-oidc.tf](iam-github-oidc.tf) | Terraform CI role and 4 scoped policies; the OIDC provider itself lives in `../shared` |
| [outputs.tf](outputs.tf) | Everything Phase 4 and the pipeline need |

Tags applied everywhere via `default_tags`: `Project`, `Environment`,
`ManagedBy`, `Repository`, plus anything in `var.additional_tags`.

---

## Verification status

Validated against **Terraform 1.15.8**, **AWS provider 6.61.0**, VPC module
**6.6.1**, EKS module **21.25.0**:

- `terraform fmt -check` — clean
- `terraform init` / `terraform validate` — pass
- `terraform plan` — succeeds, **109 resources** to create

Checked in the plan output, not just assumed:

- 4 subnets at the expected `/20` CIDRs, with correct `elb` / `internal-elb` /
  `cluster/<name>=shared` tags
- 1 NAT Gateway, 1 IGW, 2 route tables, 4 associations
- CoreDNS tolerations rendered for both taints
- MQ broker: exactly 1 subnet, `SINGLE_INSTANCE`, RabbitMQ 3.13, not public
- Node groups: correct capacity types, instance types, 2/3/5 and 2/4/8 scaling,
  taints, labels, `AL2023_x86_64_STANDARD`
- RDS: MySQL 8.0.46, gp3, encrypted, IAM auth on, single-AZ, not public,
  RDS-managed master password
- Both security group rules reference the EKS node security group (not a CIDR)
- ECR repos: moved to `../shared` so they survive teardowns
- 3 secrets, created empty
- IRSA and CI trust policies rendered and inspected — `StringEquals` on both
  `:sub` and `:aud`, no wildcards
- All 4 CI policies within IAM's 6,144-character limit (largest: 4,300)

**Not applied** — that creates billable resources and is left to you.

Engine versions were queried against this account rather than assumed
(`aws eks describe-cluster-versions`, `aws rds describe-db-engine-versions`,
`aws mq describe-broker-engine-types`), so the pins are real, currently-offered
versions.

One bug was caught this way and fixed: `disk_size = 50` on the node groups is
**silently ignored** by EKS module v21, because it only applies when
`use_custom_launch_template = false` and the module creates a custom template by
default. The plan showed launch templates with no block device mappings at all.
Now set via `block_device_mappings` and verified as 50 GB gp3, encrypted.

---

## Teardown

Order matters, in reverse of setup:

1. Delete Kubernetes resources that provisioned AWS objects — LoadBalancer
   Services and Ingresses. Terraform did not create the ALBs/NLBs behind them and
   will not remove them; orphaned load balancers keep their security groups alive
   and **block VPC deletion**, which is the usual cause of a `DependencyViolation`
   hang on destroy.
2. `terraform destroy` here.
3. `terraform destroy` in `../bootstrap` last (empty the state bucket first — see
   its README).

Defaults are set for frictionless teardown: `rds_skip_final_snapshot = true`,
`rds_deletion_protection = false`, `secrets_recovery_window_days = 0`. Reverse
all three for anything long-lived. ECR is not destroyed with this stack; it
lives in `../shared`.

### Rough monthly cost

Dominated by 4 nodes (2 on-demand + 2 spot `c7i-flex.large`/`m6i.large`), the
EKS control plane (~$73), one NAT Gateway (~$32), `db.t4g.micro`, and
`mq.m7g.medium` (the smallest RabbitMQ broker Amazon MQ still offers). The single-NAT, single-AZ-RDS, and single-instance-MQ decisions
are the three largest savings. `min_size` is 2 per group, so scaling down to zero
requires editing `var.node_groups`.
