# Load test and autoscaling results

Date: 20 December 2026. Times are local (UTC+5).
Cluster: EKS 1.36 in us-east-1. Baseline: 2 On-Demand and 2 Spot nodes (c7i-flex.large). Every service starts at 2 pods.

The cluster was tested in three scenarios, one for each autoscaling layer:

| Layer | Tool | Scenario |
|---|---|---|
| Pods, scaled on CPU | HorizontalPodAutoscaler (target 70% of the CPU request) | Flash-sale load test |
| Pods, scaled on queue depth | KEDA RabbitMQ scaler (one pod per 20 waiting orders) | 20,000 orders put on the queue at once |
| Nodes | Karpenter | 4 pods that need more CPU than the cluster has free |

## 1. Flash-sale load test (HPA)

**Setup:** Locust ran inside the cluster against `https://robot-shop.app`, through the public load balancer, with 2 workers on a dedicated node. Each simulated shopper browses, searches, views products, adds to the cart and checks out (shipping and payment).

**Load profile (10 minutes):**
- 20:08:18: 20 shoppers.
- 20:09:18: flash sale, 200 shoppers.
- 20:14:18: cool-down, back to 20 shoppers.
- 20:18:18: the test ends.

The catalogue service has a 30-second in-memory cache, so the free MongoDB Atlas tier (capped at 100 operations per second) was not the bottleneck.

**Results**

| Metric | Value |
|---|---|
| Requests | 60,101 |
| Failed requests | **0** |
| Response time | median 4 ms, average 8.9 ms, maximum 645 ms |
| Peak traffic | 183 requests/s at the ingress |
| Orders paid | 1,450 (peak 1,439 items sold per minute) |
| Pod restarts and OOM kills | 0 |
| Highest node CPU | 16.9% |

**How each service scaled**

| Service | Pods | Peak CPU (% of request) | Notes |
|---|---|---|---|
| catalogue | 2 → **5** | 79% | the busiest service: every page lists products |
| cart | 2 → **4** | 68% | |
| ratings | 2 → **4** | 103% | **hit its maximum of 4.** Still no errors, but this is the first limit to raise |
| web | 2 | 65% | just under the 70% target |
| user, payment, shipping | 2 | 14–32% | below target |

Scale-down started 5 minutes after the cool-down (the stabilisation window), and every service was back at 2 pods by about 20:20.

**Screenshots:** `01` (whole dashboard), `02` (pods per service), `03` (CPU against the 70% target), `04` (HPA desired replicas), `05` (traffic and orders), `06` (memory), `07` (restarts and OOM kills: no data means there were none), `14` (built-in Kubernetes namespace dashboard), `15` (Locust report). Raw Locust data is in `locust/`.

## 2. Queue backlog (KEDA)

**Setup:** at 20:27:12, 20,000 orders were published to the `orders` queue on Amazon MQ at once, to simulate the order processor falling behind.

**Results**

| Time | Event |
|---|---|
| 20:27:12 | 20,000 orders published |
| ~20:27:30 | KEDA sees the backlog (peak reading: 17,650 waiting) |
| 20:27:47 | dispatch scaled 2 → **10** pods (its maximum) |
| 20:28:22 | queue empty: drained in about **70 seconds** |
| ~20:33 | dispatch scaled 10 → 5 |
| ~20:34 | dispatch back to 2 |

**Screenshots:** `08` (queue against dispatch pods; at the 20,000 scale the pod line sits along the bottom), `09` (whole dashboard; "Ready pods per service" shows dispatch going 2 → 10 → 5 → 2).

## 3. Node scaling (Karpenter)

**Setup:** at 20:35:50, 4 pods requesting 1 CPU each were created. The existing nodes didn't have room for them.

**Results**

| Time | Event |
|---|---|
| 20:35:50 | 4 pods created; they wait as Pending |
| 20:36:35 | Karpenter has launched **4 Spot nodes** (2 in each AZ), and all 4 pods are running: **about 45 seconds** |
| 20:37:43 | pods deleted |
| 20:41:53 | all 4 extra nodes removed by consolidation |

**Screenshots:** `10` (nodes by pool: 4 → 8 → 4), `11` (pending pods), `12` (whole dashboard).

`13` shows the whole session on one dashboard.

## Findings

1. **The HPAs handled a 10× traffic jump with zero failed requests.** At 200 shoppers no extra nodes were needed: the services' CPU requests are small, so the extra pods fit on the existing 4 nodes.
2. **ratings is the first limit.** It reached its maximum of 4 pods at 103% CPU. Next step: raise `maxReplicas` or the CPU request.
3. **The free database tier would have been the bottleneck.** Without the catalogue cache, the free Atlas cluster's 100 operations/s limit would have capped the shop far below 183 requests/s. In production this would be a paid tier, and the cache would stay.
4. **KEDA cleared a 20,000-order backlog in about 70 seconds** by scaling dispatch to its maximum, then scaled back down by itself.
5. **Karpenter added capacity in about 45 seconds and removed it about 4 minutes after it was no longer needed**, so extra nodes are only billed while used.
6. **Pausing a consumer doesn't make a good backlog test.** An earlier attempt paused dispatch for 2 minutes, but the flash sale produced only a handful of orders in that time, and 2 pods drained them before KEDA's next 15-second check. Injecting a large batch of orders tests the scaler properly.
7. **Stale DNS caused 11% failures in a first attempt.** For hours after the domain moved to Route 53, the VPC's DNS resolver still returned the old parking-page IP for `robot-shop.app`. The load generator's workers now use public DNS resolvers. Real users were unaffected.
8. **AWS Free plan limits.** EC2 only allows certain instance types on the Free plan, so Karpenter is restricted to `c7i-flex.large` and `m7i-flex.large`. On a paid account it would choose from many types.
