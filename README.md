# Robot Shop on AWS EKS

[![ci](https://github.com/tayyabshahjahan/robot-shop-devops/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/tayyabshahjahan/robot-shop-devops/actions/workflows/ci.yml)
[![release](https://github.com/tayyabshahjahan/robot-shop-devops/actions/workflows/release.yml/badge.svg?branch=main)](https://github.com/tayyabshahjahan/robot-shop-devops/actions/workflows/release.yml)
![Terraform](https://img.shields.io/badge/Terraform-844FBA?logo=terraform&logoColor=white)
![Kubernetes 1.36](https://img.shields.io/badge/Kubernetes-1.36-326CE5?logo=kubernetes&logoColor=white)
![Argo CD](https://img.shields.io/badge/Argo%20CD-GitOps-EF7B4D?logo=argo&logoColor=white)

An 8-service online shop, taken from a `docker-compose` demo to a production-style platform on AWS: Terraform, Kubernetes, GitOps delivery, three layers of autoscaling, and monitoring.

The application is Instana's open-source [Robot Shop](https://github.com/instana/robot-shop). **This project is the platform around it.**

**Site:** [robot-shop.app](https://robot-shop.app) (may be offline: the environment is torn down when not in use to save cost)

![The Robot Shop storefront](Docs/images/site-home.png)

## Results

Measured on the running cluster. Method, timelines and raw data are in the [load test report](Docs/load-test/RESULTS.md).

| Test | Result |
|---|---|
| Flash sale: 20 → 200 shoppers | 60,101 requests, **0 failures**, 4 ms median response |
| Queue backlog: 20,000 orders at once | Workers scaled 2 → 10, queue empty in **about 70 seconds** |
| Not enough node capacity | 4 Spot nodes added in **about 45 seconds**, then removed automatically |

200 shoppers is a moderate load. These tests show that scaling works; they don't find the maximum.

## Architecture

```mermaid
flowchart TB
    user([Shopper]) -->|HTTPS| nlb[Network Load Balancer]
    dns[Route 53] -.->|robot-shop.app| user

    subgraph vpc["AWS VPC, 2 availability zones"]
        nlb --> ingress
        subgraph eks["EKS cluster, private subnets"]
            ingress[NGINX Ingress<br/>TLS by Let's Encrypt] --> web[web<br/>nginx]
            web --> catalogue[catalogue<br/>Node.js]
            web --> usersvc[user<br/>Node.js]
            web --> cart[cart<br/>Node.js]
            web --> shipping[shipping<br/>Java]
            web --> ratings[ratings<br/>PHP]
            web --> payment[payment<br/>Python]
            dispatch[dispatch<br/>Go]
            valkey[(Valkey + Sentinel<br/>3 pods)]
        end
        rds[(RDS MySQL)]
        mq[[Amazon MQ<br/>RabbitMQ]]
        nat[NAT gateway]
    end

    cart --> valkey
    usersvc --> valkey
    shipping --> rds
    ratings --> rds
    payment -->|publish order| mq
    mq -->|consume order| dispatch
    catalogue --> nat
    usersvc --> nat
    nat --> atlas[(MongoDB Atlas)]
```

- **Only `web` is reachable from outside**, through the ingress controller. Nodes, RDS and the message broker have no public access.
- **Checkout doesn't wait for order processing.** `payment` publishes the order to RabbitMQ and `dispatch` handles it separately.
- Calls between backend services (such as `payment` → `cart`) are left out for readability. The full call graph is in the [network policies](robot-shop/deploy/helm/robot-shop/templates/networkpolicies.yaml), which enforce it.

## From commit to production

```mermaid
flowchart LR
    pr[Pull request] --> ci[CI: lint, scan,<br/>end-to-end purchase]
    ci --> main[Merge to main]
    main --> build[Build changed<br/>images only]
    build --> trivy{Trivy scan}
    trivy -->|pass| ecr[(Amazon ECR)]
    ecr --> tag[Commit new<br/>image tags to Git]
    tag --> argo[Argo CD syncs<br/>the cluster]
    argo --> smoke[Post-deploy<br/>test purchase]
```

- **CI** lints Dockerfiles, scripts, Terraform and the Helm chart, scans for leaked secrets and vulnerable images, then starts the whole shop and buys something.
- **GitHub has no access to the cluster.** It signs in to AWS with OIDC (no stored keys) and can only push images. Argo CD pulls changes from inside the cluster.
- **Every image is tagged with its Git commit**, so any running pod can be traced to its source.
- **Rolling back is `git revert`.** Manual changes to the cluster are undone automatically.

![Argo CD showing the application healthy and synced](Docs/images/argocd-tree.png)

## Autoscaling

| Layer | Tool | Scales on | Range |
|---|---|---|---|
| Web and API pods | HorizontalPodAutoscaler | 70% of CPU request | 2 to 4–10, depending on the service |
| Order workers | KEDA | 1 pod per 20 waiting orders | 2 to 10 |
| Nodes | Karpenter | Pods that don't fit | Up to 16 extra Spot vCPUs |

`dispatch` scales on queue length because it mostly waits on the broker, so CPU is a poor signal of how far behind it is.

**Flash sale:** pods per service, and CPU against the 70% target. The drop in `dispatch` to 0 is a deliberate pause during the test.

![Grafana during the flash sale: pods rise from 2 to 5 as CPU crosses the target](Docs/images/grafana-flash-sale.png)

**Queue backlog:** `dispatch` pods, and the queue they are draining.

![Grafana during the backlog test: dispatch scales from 2 to 10 pods while the queue drains](Docs/images/grafana-keda.png)

## Security

- **No database passwords for `shipping` and `ratings`:** they sign in to RDS with short-lived IAM tokens.
- **Other secrets live in AWS Secrets Manager** and are synced by External Secrets. None are stored in Git or in images.
- **Default-deny networking:** each service can only reach what its code calls.
- **Hardened service containers:** non-root, read-only filesystem, no Linux capabilities.
- **Images with a fixable critical vulnerability are blocked** before they reach the registry.

## Design decisions

| Decision | Why | Cost |
|---|---|---|
| Argo CD pulls, instead of GitHub pushing | GitHub never needs cluster credentials | One more component to run |
| Spot nodes for most services, On-Demand for `payment` | Cheaper, without risking a reclaim during checkout | Spot nodes can disappear, so services run in pairs |
| Permanent and disposable infrastructure in separate Terraform stacks | The cluster can be destroyed without losing the domain or images | More than one stack to apply |
| Single NAT gateway, single-instance RDS and broker | Keeps a student project affordable | Not fully highly available: losing one zone can interrupt them |
| Self-managed Valkey with Sentinel | Practice running a stateful workload with failover | Backups and upgrades are on us |

## What's missing

- **Alerting:** metrics are collected, but nobody is paged.
- **Central logs:** logs are read pod by pod.
- **Automatic rollback:** a failed post-deploy test is reported, but the revert is manual.
- **Branch protection:** a direct push to `main` can skip CI.

## Run it locally

You need Docker with Compose. No AWS account is required.

```bash
git clone https://github.com/tayyabshahjahan/robot-shop-devops.git
cd robot-shop-devops/robot-shop
export REPO=robotshop TAG=local
docker compose up --build -d --wait --wait-timeout 420
```

Open <http://localhost:8080>. The first start takes several minutes, because MySQL loads about 950,000 cities. To run the same test purchase as CI:

```bash
./tests/smoke.sh http://localhost:8080
```

Stop it and delete the data with `docker compose down -v`.

## Deploy to AWS

> [!WARNING]
> This creates billable resources, including EKS, RDS, Amazon MQ and a NAT gateway. Destroy `infra/` when you're done.

Apply the stacks in this order. Each has its own guide:

1. [`bootstrap/`](robot-shop-infra/bootstrap): storage and locking for Terraform state
2. [`shared/`](robot-shop-infra/shared): DNS zone, image registry and CI role. Permanent.
3. [`infra/`](robot-shop-infra/infra): VPC, EKS, RDS, Amazon MQ and IAM. Can be destroyed and rebuilt.
4. [Deployment runbook](robot-shop-infra/scripts/README.md): cluster add-ons, secrets, images, data and the application

You also need a MongoDB Atlas cluster (the free tier works) and your own domain in place of `robot-shop.app`.

## Repository layout

```
.github/workflows/      CI and release pipelines
robot-shop/             The application: one folder per service
  deploy/helm/          Helm chart
  deploy/environments/  Image tags and settings per environment
  tests/                End-to-end purchase test
  load-test/            Locust load test
robot-shop-infra/
  bootstrap/ shared/ infra/   Terraform stacks
  k8s-platform/         Cluster add-ons and Grafana dashboard
  scripts/              Setup, seeding and deployment
Docs/                   Load test results and design notes
```

`K8s/`, `OpenShift/`, `Swarm/` and `DCOS/` inside `robot-shop/` come from the original project and aren't used here.

## Team

Built by Tayyab Shahjahan, Abdul Raheem and Moiz Kakakhel for CE 408.

## Credits and license

Based on [Stan's Robot Shop](https://github.com/instana/robot-shop) by Instana, under the [Apache License 2.0](robot-shop/LICENSE). Changes to the application include new hardened Dockerfiles, dependency upgrades, a redesigned storefront, Sentinel and RabbitMQ TLS support, IAM database authentication, readiness endpoints, and a catalogue cache.
