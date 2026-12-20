# Kestrel Bank — AWS Monitoring & Observability Lab

A deployable SRE training lab in **one sandbox VPC in Mumbai (`ap-south-1`)** with two independent banking applications and **three separately monitored scopes**:

| Scope | What it covers | Dashboard | SNS topic | Alarms |
|---|---|---|---|---|
| **EKS** | 5 microservices, the cluster and nodes, the end-to-end checkout SLI | `banking-obs-eks` | `banking-obs-eks-alarms` | 9 + 1 composite |
| **EC2 (IaaS)** | The monolith, its host, and the **self-managed PostgreSQL** on the same instance | `banking-obs-ec2` | `banking-obs-ec2-alarms` | 10 |
| **RDS (PaaS)** | The managed PostgreSQL that serves as the database for the EKS services | `banking-obs-rds` | `banking-obs-rds-alarms` | 8 + 1 composite |

`banking-obs-overview` puts the three side by side and links to each scope's dashboard. Each scope has its own synthetic or database signals, its own CloudWatch dimensions, its own alarms, its own notification topic and its own runbook, so an incident in one scope never moves another scope's numbers.

| | Application 1: card checkout (EKS) | Application 2: branch operations (EC2) |
|---|---|---|
| Business flow | A customer checks out an order for a new credit or debit card. The flow verifies the account holder (KYC), prices the card (annual fee + 18% GST) and confirms card stock at the issuance hub. | A branch console shows ATM cash cassettes, card stock and branch accounts. |
| Shape | 5 microservices on Amazon EKS, one shared private RDS PostgreSQL (4 schemas) | 1 monolith on a private Amazon Linux 2023 EC2 instance with its own local PostgreSQL |
| Identity to DB | EKS Pod Identity → IAM role per service → **IAM database authentication** as a per-service DB role | Unix-socket peer auth (no password) |
| Synthetic check | Kubernetes **CronJob**, every minute, `GET /checkout` on the private gateway | **systemd timer**, every minute, `GET /stock` + `pg_isready` |
| Metric dimension | `Application=eks-banking-checkout, Check=checkout` | `Application=ec2-branch-monolith, Check=stock` / `Check=postgres-ready` |
| Admin access | `kubectl` (EKS access entries) | SSM Session Manager (no SSH, no inbound ports) |
| UI | Card-checkout app with a live per-hop trace waterfall (`scripts/05-open-apps.sh` → http://localhost:8080) | Dark branch-operations console (→ http://localhost:8081) |

> Kestrel Bank is fictional and all customer data is synthetic. Service names follow the lab spec: **gateway, orders, customers, catalog, inventory**. In the banking domain, *catalog* is the card-product catalog (fees, rewards) and *inventory* is physical card stock for instant issuance.

---

## 1. Architecture

```mermaid
flowchart LR
  subgraph VPC["Sandbox VPC 10.42.0.0/16 · ap-south-1 (2 AZs)"]
    direction LR
    subgraph PUB["Public subnets"]
      NAT["NAT gateway (single)"]
    end
    subgraph PRIV["Private subnets"]
      subgraph EKS["Amazon EKS · banking-obs-eks"]
        direction TB
        CJ["CronJob checkout-canary<br/>every minute"] -->|GET /checkout| GW
        GW["gateway<br/>GET /checkout + web app"] -->|HTTP + X-Request-ID| OR["orders"]
        OR --> CU["customers"]
        OR --> CA["catalog"]
        OR --> IN["inventory<br/>(fault-injectable SQL delay)"]
        JOB["Job db-bootstrap<br/>(idempotent)"]
        CWA["CloudWatch Observability add-on<br/>CW agent · Fluent Bit · ADOT operator"]
      end
      RDS[("RDS PostgreSQL 16 · private<br/>schemas: orders · customers · catalog · inventory<br/>IAM DB auth · Enhanced Monitoring · Database Insights · log export")]
      subgraph EC2["EC2 · Amazon Linux 2023 (no inbound)"]
        MONO["branch-monolith.service<br/>/healthz · /stock · UI"] --> LPG[("local PostgreSQL<br/>postgresql.service")]
        TMR["branch-healthcheck.timer<br/>every minute"] --> MONO
        TMR --> LPG
        AGT["CloudWatch Agent"]
      end
    end
  end
  OR & CU & CA & IN -->|"IAM token, TLS verify-full"| RDS
  JOB -->|master secret| SM["Secrets Manager<br/>(RDS-managed)"]
  JOB --> RDS
  PI["EKS Pod Identity<br/>1 IAM role per ServiceAccount"] -.-> OR & CU & CA & IN & CJ & JOB
  CJ -->|"PutMetricData Availability/Latency<br/>Application=eks-banking-checkout"| CW
  TMR -->|"PutMetricData Availability/Latency<br/>Application=ec2-branch-monolith"| CW
  CWA -->|"Container Insights · App Signals · logs"| CW
  CWA -->|traces| XR["AWS X-Ray<br/>(sampling rules)"]
  AGT -->|"CPU · mem · disk · app + PG logs"| CW
  RDS -->|"metrics · OS metrics · postgresql log · DB load"| CW
  TMR -->|"pg_stat_* internals<br/>Component=postgresql"| CW
  subgraph CW["Amazon CloudWatch"]
    DASH["Dashboards: eks · ec2 · rds · overview"]
    ALM["27 alarms + 2 composites"]
    LI["Logs Insights · 8 saved queries"]
  end
  ALM -->|"ALARM + OK"| SNS1["SNS eks-alarms"]
  ALM -->|"ALARM + OK"| SNS2["SNS ec2-alarms"]
  ALM -->|"ALARM + OK"| SNS3["SNS rds-alarms"]
  SSM["SSM Session Manager"] -.-> EC2
  EKS & EC2 -->|egress| NAT
```

### Request path and correlation

1. The canary (or a browser through `kubectl port-forward`) calls `gateway /checkout` with an `X-Request-ID`. If the request has no ID, the gateway generates one.
2. The gateway calls `orders`. Orders reads `orders.card_orders`, then calls `customers`, `catalog` and `inventory` in sequence, forwarding the same `X-Request-ID`.
3. Every service writes one JSON log line per request with `service`, `request_id`, `trace_id` (X-Ray format, from the active OpenTelemetry span), `status` and `latency_ms`. Downstream calls add `dependency` and `via`.
4. Application Signals auto-instrumentation propagates the trace context. The request ID ties together **logs ⇄ traces ⇄ the canary result** for a single checkout.
5. If a dependency fails, the gateway reports the **root cause**. For example, it returns `{"error":"upstream_unavailable","dependency":"inventory","via":"orders"}` rather than blaming orders.

---

## 2. Resource inventory

| Area | Resource | Count |
|---|---|---|
| **Network** | VPC · public subnets · private subnets · internet gateway · NAT gateway + EIP | 1 · 2 · 2 · 1 · 1 |
| **EKS** | Cluster (API + audit logs) · managed node group (2 × t3.large, AL2023) | 1 · 1 |
| | EKS add-ons: vpc-cni, eks-pod-identity-agent, kube-proxy, coredns, amazon-cloudwatch-observability | 5 |
| | Pod Identity associations (orders, customers, catalog, inventory, db-bootstrap, checkout-canary, cloudwatch-agent) | 7 |
| | IAM roles: 7 pod roles + cluster role + node role | 9 |
| **Kubernetes** | Namespace · ServiceAccounts · ConfigMap · Deployments · Services · Job · CronJob | 1 · 7 · 1 · 5 · 5 · 1 · 1 (= 21 objects) |
| | Pods at steady state: 10 app pods (2 per service) + 1 canary pod per minute | 10 (+1) |
| **RDS** | PostgreSQL 16 instance (db.t4g.medium, gp3 20 GiB, encrypted, private) | 1 |
| | Subnet group · parameter group · security group · Enhanced Monitoring role | 1 · 1 · 1 · 1 |
| | Schemas · IAM-auth DB roles (`svc_orders`, `svc_customers`, `svc_catalog`, `svc_inventory`) | 4 · 4 |
| **EC2** | Instance (t3.small, IMDSv2, gp3 20 GiB) · SG (no ingress) · role · instance profile | 1 · 1 · 1 · 1 |
| | systemd units: `postgresql`, `branch-monolith.service`, `branch-healthcheck.service` + `.timer`, `amazon-cloudwatch-agent` | 5 |
| | S3 artifacts bucket · objects | 1 · 8 |
| **Registry** | ECR repository (single image for all services and jobs) | 1 |
| **Observability** | CloudWatch metric alarms (EKS 9 · EC2 10 · RDS 8) + composites (EKS impact, RDS→checkout) | 27 + 2 |
| | Dashboards (eks 12 · rds 10 · ec2 15 · overview 7 widgets) · SNS topics (one per scope, + optional email subscriptions) | 4 · 3 |
| | Terraform-managed log groups (Container Insights 4, RDS 2, EC2 3, EKS control plane 1) | 10 |
| | Saved Logs Insights queries · log-based metric filters · X-Ray sampling rules | 10 · 2 · 2 |
| | Custom metric time series (namespace `BankingObs/Synthetics`): 2 EKS SLI + 3 EC2 SLI + 6 EC2 PostgreSQL internals | 11 |

---

## 3. Repository structure

```
aws-banking-observability/
├── README.md                          ← you are here
├── Makefile                           ← make deploy | validate | drill1 STEP=start | teardown …
├── docs/
│   ├── observability-guide.md         ← per component: what it monitors + how to verify
│   ├── incident-drills.md             ← 4 drills: steps, expected signals, troubleshooting, recovery
│   ├── runbooks/                      ← one runbook per alarm (32), linked from every alarm email
│   ├── logs-insights-queries.md       ← sample CloudWatch Logs Insights queries
│   └── validation-report.md           ← what was checked locally vs. what needs AWS
├── terraform/
│   ├── terraform.tfvars               ← EVERY setting of the lab
│   ├── versions.tf  variables.tf  outputs.tf
│   ├── network.tf                     ← VPC, subnets, IGW, NAT, routes (your modules)
│   ├── logging.tf                     ← cloudwatch-logging ×3: log groups, saved queries, log metrics
│   ├── monitoring.tf                  ← cloudwatch-monitoring ×4: topics, alarms, dashboards, X-Ray rules
│   ├── dashboard_widgets.tf           ← widget definitions for the 4 dashboards
│   ├── eks.tf                         ← cluster, node group, add-ons, CloudWatch Observability + Pod Identity
│   ├── iam_pod_identity.tf            ← per-ServiceAccount IAM roles (rds-db:connect per DB user)
│   ├── rds.tf                         ← PostgreSQL, IAM auth, Enhanced Monitoring, Database Insights, log export
│   ├── ec2_monolith.tf                ← instance, SSM role, artifacts bucket, log groups
│   ├── ecr.tf
│   └── templates/ec2_user_data.sh.tftpl
├── apps/
│   ├── microservices/                 ← one image, APP_SERVICE selects the role
│   │   ├── Dockerfile  requirements.txt
│   │   ├── bankapp/common.py          ← JSON logs, request ID, IAM-token DB access, error model
│   │   ├── bankapp/services.py        ← gateway, orders, customers, catalog, inventory
│   │   ├── bankapp/server.py          ← waitress entry point
│   │   ├── bankapp/static/index.html  ← card-checkout web app
│   │   └── jobs/db_bootstrap.py  jobs/checkout_canary.py
│   └── monolith/
│       ├── branch_monolith.py  seed.sql  static/index.html
│       ├── branch-healthcheck.sh  amazon-cloudwatch-agent.json
│       └── systemd/branch-monolith.service  branch-healthcheck.service  branch-healthcheck.timer
├── k8s/
│   ├── 00-namespace.yaml  01-serviceaccounts.yaml  02-configmap.yaml
│   ├── 10-db-bootstrap-job.yaml  30-checkout-canary-cronjob.yaml
│   └── templates/service.yaml.tpl     ← rendered into 5 Deployments + 5 Services
├── scripts/
│   ├── lib.sh  00-check-prereqs.sh  01-deploy-infra.sh  02-build-and-push.sh
│   ├── 03-deploy-k8s.sh  04-validate.sh  05-open-apps.sh  06-refresh-monolith.sh  99-teardown.sh
│   ├── drills/drill-1-inventory-down.sh  drill-2-inventory-latency.sh  drill-3-ec2-postgres-stop.sh  drill-4-atm-cash-out.sh
│   ├── chaos.sh  rds-sql.sh  ec2-shell.sh   (on-call practice: break any alarm; SQL on RDS; shell on EC2)
│   └── local/local-e2e-test.sh        ← AWS-free end-to-end test (110+ checks)
└── local/docker-compose.yaml          ← laptop stack without AWS
```

---

## 4. Deployment guide

### 4.1 Prerequisites
- An AWS **sandbox** account and credentials with admin-level rights (the lab creates IAM roles, EKS, RDS and VPC resources).
- AWS CLI v2 (recent enough for `application-signals` commands), Terraform ≥ 1.11 (or OpenTofu ≥ 1.11), kubectl ≥ 1.31, Docker with buildx, jq, envsubst (`gettext`), and the Session Manager plugin.
- On Apple Silicon, buildx cross-builds to `linux/amd64` (the nodes are x86).

```bash
scripts/00-check-prereqs.sh
```

### 4.2 Configure: everything is in `terraform/terraform.tfvars`

Every setting of the lab lives in **`terraform/terraform.tfvars`**, grouped in sections: `network`, `eks`, `rds`, `monolith`, `ecr`, `observability` and `alarms`. Any key you delete falls back to the default in `variables.tf`, and invalid values (a latency threshold the drill can't reach, an unknown Database Insights mode, the wrong number of subnet CIDRs) are rejected at `plan`.

Change two values before the first apply:
```hcl
eks = {
  public_access_cidrs = ["203.0.113.10/32"]   # your IP: curl -s https://checkip.amazonaws.com
  # ...
}
observability = {
  alarm_email = "you@example.com"             # then confirm 3 SNS emails
  # ...
}
```

| Section | What it controls |
|---|---|
| `region`, `project`, `environment`, `tags` | Region, name prefix, tags on everything |
| `network` | VPC CIDR, AZ count, public and private subnet CIDRs |
| `eks` | Kubernetes version, API access CIDRs, control-plane logs, node type/size/count, add-on versions, CloudWatch add-on config |
| `rds` | Class, engine, storage, Multi-AZ, backups, protection, IAM auth, Enhanced Monitoring interval, Performance/Database Insights, log exports, PostgreSQL parameters |
| `monolith` | EC2 type, disk, AMI parameter |
| `ecr` | Image retention, scan on push, tag mutability |
| `observability` | Alarm email, log retention, custom metric namespace, X-Ray sampling rates |
| `alarms` | Every alarm threshold (EKS, EC2 host, EC2 PostgreSQL, RDS) |

### 4.2a Terraform modules

The infrastructure is built from the module library [bkrrajmali/aws-terraform-modules](https://github.com/bkrrajmali/aws-terraform-modules), pinned to **`v1.3.0`**. That release added what this lab needs:
- **`rds`:** IAM DB auth, Enhanced Monitoring, Performance/Database Insights, log exports, a parameter group, storage autoscaling, deletion protection, and a `resource_id` output.
- **`eks-cluster`:** control-plane logs with retention, and `public_access_cidrs`.
- **`cloudwatch-logging`** (new): log groups, saved queries and log-based metrics.
- **`cloudwatch-monitoring`** (new): SNS topic, metric and composite alarms, dashboard and X-Ray sampling rules.

To move to a newer module release, change `?ref=v1.3.0` in the `source` lines and run `terraform init -upgrade`.

| Module used | For |
|---|---|
| `vpc`, `subnet` (×2), `internet-gateway`, `elastic-ip`, `nat-gateway`, `route-table` (×2) | Network |
| `iam-role` (×3), `eks-cluster`, `eks-node-group`, `eks-addon` (×5) | EKS |
| `rds` | Managed PostgreSQL (+ its secret, security group, parameter group, monitoring role) |
| `ec2`, `iam-instance-profile`, `security-group-custom`, `iam-role` | EC2 monolith |
| `ecr` | Image registry |
| `cloudwatch-logging` (×3: eks, rds, ec2) | Log groups with retention, 10 saved Logs Insights queries, 2 log-based metrics |
| `cloudwatch-monitoring` (×4: eks, ec2, rds, overview) | Per scope: SNS topic, alarms, composite alarm, dashboard; X-Ray sampling rules on eks; overview = dashboard only |

Only lab-specific glue stays as plain resources: Pod Identity roles and associations, the CloudWatch agent role, the artifacts bucket and its objects.

### 4.3 Deploy (about 25–35 minutes; EKS and RDS take the longest)
```bash
scripts/01-deploy-infra.sh          # terraform apply (review the plan, type yes)
#  → confirm the 3 SNS subscription emails (eks, ec2, rds)
scripts/02-build-and-push.sh        # build + push the bankapp image to ECR
scripts/03-deploy-k8s.sh            # namespace, SAs, ConfigMap, db-bootstrap Job, 5 services, canary
```
Or run `make deploy`.

What `03-deploy-k8s.sh` does, in order:
1. Waits for the CloudWatch Observability add-on to be ACTIVE. The ADOT operator must exist **before** pods start, or they won't get auto-instrumented.
2. Renders the manifests with Terraform outputs into `build/k8s/`.
3. Deletes and re-applies the **db-bootstrap Job**. The Job is idempotent (`IF NOT EXISTS`, `ON CONFLICT DO UPDATE`, and an advisory lock), so re-runs are safe.
4. Rolls out customers → catalog → inventory → orders → gateway, then the canary CronJob.

### 4.4 Use the apps
```bash
scripts/05-open-apps.sh             # http://localhost:8080 (EKS checkout) + http://localhost:8081 (EC2 branch)
```
Neither app is exposed publicly. The gateway is a ClusterIP Service reached through `kubectl port-forward`, and the monolith is reached through SSM port forwarding.

### 4.5 Validate (wait about 10 minutes after deploy so metrics, App Signals and traces have data)
```bash
scripts/04-validate.sh
```
This runs checks in 9 groups: workloads and instrumentation, the checkout payload, request-ID propagation across all 5 services, Container Insights and logs, Application Signals and X-Ray, synthetic metrics for both apps, the EC2 services/agent/logs via SSM, the RDS monitoring config, and alarms/SNS.

---

## 4.6 Dummy data

Both databases are filled with fictional, deterministic dummy data. Every run produces the same rows, and re-running only updates them.

| Database | Data |
|---|---|
| RDS (EKS app) | 500 customers, 12 card products (+ stock), 5,000 card orders across 5 channels and 30 days |
| EC2 local PostgreSQL | 1 branch, 20 ATMs (60 cassettes), 8 card types, 240 accounts, 2,500 teller transactions |

- `ORD-1001` / `CUST-001` / `CARD-PLAT-RWD` never change, so the checkout canary keeps passing.
- **EKS sizes:** set `SEED_CUSTOMERS`, `SEED_ORDERS` and `SEED_DUMMY_DATA` in `k8s/02-configmap.yaml`, then re-run `scripts/03-deploy-k8s.sh`, which re-runs the bootstrap Job.
- **EC2 data:** lives in `apps/monolith/seed.sql`. Load changes with `scripts/01-deploy-infra.sh`, then `scripts/06-refresh-monolith.sh`, with no instance restart.
- **Card checkout app:** lists recent orders and checks out any order ID you type, for example `ORD-4321`.
- **Branch app:** shows all ATMs, total accounts and deposits, and the latest teller transactions.

## 4.7 Making transactions

**Card checkout (EKS): issue a card**

Pick any order, or type one such as `ORD-1250`, then press **Issue card & pay**. Issuing runs as a small saga across services:
1. **orders** checks KYC (customers) and the price (catalog).
2. **inventory** reserves the card (row lock on the stock row).
3. **orders** records the payment and marks the order `ISSUED` in one database transaction.
4. If step 3 fails, orders tells inventory to release the card again, so stock never leaks.

| Case | Result |
|---|---|
| Card issued | 201: payment ID, amount charged |
| Already issued | 409 |
| Out of stock (e.g. `ORD-1004`, Metal Elite) | 409 |
| KYC not verified | 422 |
| `ORD-1001` | 403: the canary's order, protected so monitoring keeps passing |

- **API:** `POST /checkout {"order_id": "ORD-1250"}` and `GET /api/payments`.
- **Permissions:** only `svc_orders` and `svc_inventory` can write; customers and catalog stay read-only.

**Branch operations (EC2): teller transactions**

The **Teller** panel posts a cash deposit or withdrawal. In one database transaction, it locks the account row, checks the account is `ACTIVE` and has enough money, updates the balance, and records the transaction (IDs from 100001 up).

| Case | Result |
|---|---|
| Posted | 201: new balance |
| Overdraft | 422 `insufficient_funds` |
| Dormant or KYC-review account | 422 `account_not_active` |
| Unknown account | 404 |
| Bad amount | 400 |

- **API:** `POST /api/transactions {"account_no", "txn_type": "CASH_DEPOSIT" | "CASH_WITHDRAWAL", "amount_inr"}`.
- **Keeping your changes:** re-running the bootstrap Job or `06-refresh-monolith.sh` keeps your issued orders, reservations and changed balances, because the seeds use `ON CONFLICT DO NOTHING` for those rows.
- **Following a transaction:** saved queries `banking-obs/eks/card-issuances` and `banking-obs/ec2/teller-transactions`. Application Signals shows `POST /checkout` and `POST /orders/{id}/issue` as their own operations.

## 4.8 ATM cash: customers withdraw, ATMs run low, you refill

The branch app on **http://localhost:8081** has an **ATM cash control room**. It runs a full cash-management loop:

1. **Customers withdraw.** A background thread in the monolith acts as customers at the 20 ATMs (60 a minute by default). Railway, metro, airport and mall ATMs are 5 times busier. Each withdrawal:
   - takes real notes from the cassettes, ₹500s first, then ₹200s, then ₹100s;
   - debits a real branch account;
   - writes an `ATM_WITHDRAWAL` transaction and an entry in `branch.atm_events`.
2. **ATMs run low.** A cassette below **20 %** makes the ATM **Low**. Less than ₹2,000 in total makes it **Out of cash**. An ATM that can't pay declines the withdrawal (`cannot_dispense`); so does an account that can't pay (`insufficient_funds`, `account_not_active`).
3. **Alerts.** Every minute `branch-healthcheck.timer` publishes `MinCassetteFillPct`, `AtmsLow`, `AtmsOutOfCash`, `AtmCashTotalInr`, `AtmWithdrawals`, `AtmDeclines` and `AtmRefills` (dimension `Component=atm`). Three alarms email you through `banking-obs-ec2-alarms`:
   - `ec2-atm-cash-low`
   - `ec2-atm-out-of-cash`
   - `ec2-atm-declines-high`
4. **Refill.** Use **Refill** on one ATM or **Refill all low ATMs**. The cassettes go back to 2,500 notes, a `REFILL` event is logged and, a couple of minutes later, the **OK** email arrives. Switch the cash van to **Auto refill when empty** and empty ATMs refill themselves.

| Control | What it does |
|---|---|
| Customers: Withdrawing / Paused | turns the simulated customers on or off |
| Quiet / Normal / Busy / Rush hour | 30 / 60 / 180 / 480 withdrawals a minute (Rush hour empties a busy ATM in a few minutes) |
| Cash van | Manual (you refill) or Auto refill when empty |

**API:**
- `GET /api/atms`
- `POST /api/atm/withdraw {"atm_id", "amount_inr", "account_no"?}`
- `POST /api/atm/refill {"atm_id"}` or `{"all_low": true}`
- `POST /api/atm/settings {"traffic_enabled", "per_minute", "auto_refill"}`

Settings are stored in `branch.settings`, so they survive restarts. Set `ATM_TRAFFIC=off` in the service environment to disable the thread completely.

**Where to see it in CloudWatch:**
- dashboard `banking-obs-ec2`, row *ATMs*;
- saved queries `banking-obs/ec2/atm-activity` and `banking-obs/ec2/atm-declines-by-atm`.

**Drill 4** (`make drill4 STEP=start|verify|recover`) switches on rush hour, empties ATM-AW-12, waits for both alarms, then refills and waits for OK.

## 4.9 On-call practice: fire every alarm, then fix it yourself

Every one of the 32 alarms (30 metric alarms plus 2 composites) has:
- a **real fault you can inject**: `scripts/chaos.sh break <alarm>`;
- a **runbook**: `docs/runbooks/<alarm>.md`. **The alarm email links to it.**

Each runbook has the same five sections: confirm, find the cause, fix, verify, prevent.

```bash
scripts/chaos.sh list                      # all 32, with how long each takes to fire
scripts/chaos.sh break ec2-pg-deadlocks    # break one thing on purpose
scripts/chaos.sh random                    # game day: something breaks and you are not told what
scripts/chaos.sh status                    # which alarms are in ALARM right now
scripts/chaos.sh check                     # after your fix: time to detect and time to resolve (logged)
scripts/chaos.sh reveal                    # give up: what was broken
scripts/chaos.sh undo                      # emergency auto-fix
```

**The loop:**
1. Break something.
2. The alarm email arrives with a runbook link.
3. Investigate with `kubectl`, `scripts/rds-sql.sh "<SQL>"` (SQL on the private RDS), `scripts/ec2-shell.sh "<cmd>"` (shell on the branch server or, with `--node`, on an EKS node), the dashboards and the saved log searches.
4. Fix it yourself.
5. Run `scripts/chaos.sh check`.

**The faults are realistic culprits, not switches:**
- a permissions clean-up script that revokes grants;
- a bad deploy (wrong image tag, impossible node selector, 24 MiB memory limit) that uses the `Recreate` strategy;
- a Service selector typo;
- kubelet stopped on a node;
- a network script that downs the server's interface;
- a config edit PostgreSQL can't parse;
- runaway batch services (`report-builder`, `cache-warmer`, `batch-sync`, `monthly-report`, `analytics-export`, `interest-posting`);
- RDS Jobs with believable names (`month-end-report`, `statement-mailer`, `bulk-import`, `fraud-scoring`, `risk-model`, `schema-migration`) that show up in `pg_stat_activity` and Database Insights.

**Before the first run:**
- rebuild the image so it contains the RDS fault runner: `scripts/02-build-and-push.sh`, then `scripts/03-deploy-k8s.sh`;
- `scripts/01-deploy-infra.sh` adds the runbook links to the alarms and uploads `chaos_ec2.py`;
- `scripts/06-refresh-monolith.sh` copies it to the server.

**Good to know:**
- `random` picks only from alarms that fire within about 10 minutes. `random --all` includes the slow ones:
  - `eks-node-cpu-high` and `ec2-cpu-high` use 5-minute periods (about 20 minutes);
  - `rds-storage` fills the disk in safe steps (about 30 minutes);
  - `rds-read-lat` first builds an 8 GiB table.
- **RDS load faults are real load.** Write/read latency, queue depth and memory usually cross their thresholds on a db.t4g.medium, but a quiet instance can sometimes absorb them. If an alarm doesn't fire within about 15 minutes, read the graphs anyway; that is the lesson.
- `rds-storage` may trigger **storage autoscaling** (20 → 25+ GiB). Allocated storage can't be shrunk afterwards; the cost is about $0.08 per GiB-month.
- `ec2-status-check-failed` cuts the server off the network. Session Manager can't reach it, so the fix is a reboot (`aws ec2 reboot-instances`).
- Only one fault at a time. `check` won't score a fault you cleared with `undo`.

## 5. Why an end-to-end check *and* `/healthz`?

`/healthz` on every service answers "is this process alive and serving HTTP?" It deliberately **never touches the database or other services**:
- Kubernetes uses it for liveness and readiness. A probe that checked the database would restart or unroute *every* pod during a database blip, turning a partial outage into a full one and causing restart storms.
- So a pod can be "Ready" while the business flow is broken. This happens when inventory has 0 replicas (no pod is failing; there is simply no endpoint), when the SQL is slow, when IAM auth breaks, or when seed data is wrong.

The **checkout canary** answers the question customers care about: *can a card order be checked out right now, correctly and fast?* It exercises DNS, Services, 5 hops, IAM DB tokens, TLS to RDS, 4 schemas and the payload contract. It then publishes `Availability` (1/0) and `Latency` (successful requests only, so failures don't drag the average down). These are your SLIs. `/healthz` and Container Insights pod counts are the **diagnostic** signals that tell you *where* the failure is.

The same split applies on EC2. `/healthz` proves the systemd process is alive. `/stock` together with `pg_isready` proves the branch can actually serve data. Drill 3 shows the two diverging.

---

## 6. Alarm thresholds

All alarms send **ALARM and OK** (recovery) notifications to **their scope's** SNS topic (`banking-obs-eks-alarms`, `banking-obs-ec2-alarms` or `banking-obs-rds-alarms`). Periods are 60 s unless noted.

| Alarm | Metric | Threshold / evaluation | Missing data | Drill |
|---|---|---|---|---|
| `eks-checkout-availability` | `BankingObs/Synthetics Availability` (eks) | < 1 for 2 of 3 min | breaching | 1 |
| `eks-checkout-latency` | `… Latency` (eks, successful only) | > 2000 ms avg for 2 of 3 min | notBreaching | 2 |
| `eks-<svc>-no-running-pods` ×5 | `ContainerInsights service_number_of_running_pods` | < 1 for 2 of 2 min | breaching | 1 |
| `eks-checkout-impact` (composite) | availability ALARM **and** any service with 0 pods | — | — | 1 |
| `eks-failed-nodes` | `cluster_failed_node_count` | > 0 for 3 min | notBreaching | |
| `eks-node-cpu-high` | `node_cpu_utilization` | > 80% avg, 3 × 5 min | notBreaching | |
| `ec2-stock-availability` | `… Availability` (ec2, stock) | < 1 for 2 of 3 min | breaching | 3 |
| `ec2-postgres-not-ready` | `… Availability` (ec2, postgres-ready) | < 1 for 2 of 3 min | breaching | 3 |
| `ec2-status-check-failed` | `AWS/EC2 StatusCheckFailed` | ≥ 1 for 2 min | breaching | |
| `ec2-cpu-high` | `AWS/EC2 CPUUtilization` | > 80%, 3 × 5 min | notBreaching | |
| `ec2-memory-high` | `CWAgent mem_used_percent` | > 85% for 3 of 5 min | notBreaching | |
| `ec2-disk-high` | `CWAgent disk_used_percent` (/) | > 80% (5 min max) | notBreaching | |
| `ec2-pg-connections` | `ConnectionsUsedPct` (self-managed PG) | > 80% of `max_connections`, 3 of 5 min | notBreaching | |
| `ec2-pg-long-query` | `LongestActiveQuerySeconds` | > 30 s, 3 of 5 min | notBreaching | |
| `ec2-pg-cache-hit` | `CacheHitRatio` | < 90%, 3 of 5 min | notBreaching | |
| `ec2-pg-deadlocks` | `DeadlocksPerMinute` | > 0, 3 of 5 min | notBreaching | |
| `ec2-atm-cash-low` | `MinCassetteFillPct` (Component=atm) | < 20% (`atm_low_fill_pct`) for 2 of 2 min | notBreaching | 4 |
| `ec2-atm-out-of-cash` | `AtmsOutOfCash` | ≥ 1 for 2 of 2 min | notBreaching | 4 |
| `ec2-atm-declines-high` | `AtmDeclines` | > 5 a minute (`atm_declines_per_min`) for 2 of 3 min | notBreaching | 4 |
| `rds-cpu` | `CPUUtilization` | > 80% for 3 of 5 min | notBreaching | |
| `rds-connections` | `DatabaseConnections` | > 100 for 3 of 5 min | notBreaching | |
| `rds-storage` | `FreeStorageSpace` | < 2 GiB | notBreaching | |
| `rds-read-lat` / `rds-write-lat` | `ReadLatency` / `WriteLatency` | > 20 ms for 3 of 5 min | notBreaching | |
| `rds-memory` | `FreeableMemory` | < 256 MiB for 3 of 5 min | notBreaching | |
| `rds-queue-depth` | `DiskQueueDepth` | > 10 for 3 of 5 min | notBreaching | |
| `rds-db-load` | `DBLoad` (average active sessions) | > 2 (= vCPUs) for 3 of 5 min | notBreaching | 2 |
| `rds-impacting-eks-checkout` (composite, RDS topic) | EKS availability **or** latency ALARM **and** any RDS alarm | — | — | 2 |

Design notes:
- **2 of 3 datapoints** keeps a single transient failure from paging anyone, while still detecting an outage in about 2–3 minutes.
- Synthetic availability uses `breaching` for missing data: if the canary itself dies, you still find out. Latency uses `notBreaching` because failed checks publish no latency.
- The latency threshold (2000 ms) sits deliberately between normal checkout latency (tens of ms) and the Drill 2 delay (2500 ms).

---

## 7. Cost drivers (approximate, on-demand, ap-south-1)

These are planning estimates, not quotes. Prices change, so check the [AWS Pricing Calculator](https://calculator.aws/) for your account. Expect roughly **US$0.45–0.60 per hour (about US$11–15 per day)** while everything runs.

| Driver | Why it costs | How to reduce |
|---|---|---|
| EKS control plane | Fixed hourly fee per cluster | Tear down when not training |
| 2 × t3.large worker nodes | The largest compute item | `node_desired_size = 2` is the minimum for spread; use Spot in your own fork |
| RDS db.t4g.medium + gp3 storage | Hourly instance + storage | Stop the DB between sessions (it auto-restarts after 7 days) |
| NAT gateway | Hourly charge + per-GB processing (image pulls, package installs, AWS API calls) | Single NAT is already used; add VPC endpoints for ECR/S3/CloudWatch/SSM if you keep the lab running |
| Container Insights (enhanced) | Charged per observation | Drop `enhanced_container_insights` in the add-on config for lighter runs |
| Application Signals + X-Ray | Per signal / per trace stored | Sampling rules are already set (reservoir 1/s + 10% for checkout, 5% otherwise) |
| CloudWatch Logs | Ingestion per GB (app logs, Fluent Bit, RDS, EKS audit logs) + storage | Retention is 7 days; EKS audit logs are the noisiest; `/healthz` 200s are not logged |
| Custom metrics, alarms, dashboards | 11 custom series, 29 alarms, 4 dashboards (the first 3 dashboards per account are free) | Small; mostly inside low-volume pricing |
| Database Insights **advanced** | Extra cost, 15-month retention | Default here is `standard` |
| t3.small EC2 + EBS | Small | — |

---

## 8. Teardown

```bash
scripts/99-teardown.sh              # deletes the k8s namespace, terraform destroy, removes agent-created log groups
```
Leftovers you can check and remove by hand if this is a dedicated sandbox:
```bash
aws logs delete-log-group --log-group-name /aws/application-signals/data   # account-wide
aws logs delete-log-group --log-group-name RDSOSMetrics                    # shared by all RDS Enhanced Monitoring
aws resourcegroupstaggingapi get-resources --tag-filters Key=Project,Values=banking-obs \
  --query 'ResourceTagMappingList[].ResourceARN'                          # should be empty
```
`terraform destroy` also removes the ECR repository (`force_delete`), the artifacts bucket (`force_destroy`), RDS (no final snapshot) and all Terraform-managed log groups.

---

## 9. Where to go next
- **Per-component monitoring and verification:** [docs/observability-guide.md](docs/observability-guide.md)
- **Incident drills:** [docs/incident-drills.md](docs/incident-drills.md)
- **Runbooks, one per alarm:** [docs/runbooks/](docs/runbooks/README.md)
- **Logs Insights queries:** [docs/logs-insights-queries.md](docs/logs-insights-queries.md)
- **Validation report (local vs AWS):** [docs/validation-report.md](docs/validation-report.md)
