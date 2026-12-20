# Validation report

This report separates **what was actually executed** while building the lab from **what can only be proven in an AWS account**.

Build environment: Linux, Python 3.13, PostgreSQL server binaries, Google Chrome (headless), OpenTofu 1.8.8 (format only), kubeconform 0.6.7, shellcheck, yamllint. There was **no AWS account access**, and the Terraform/OpenTofu provider registries were blocked by the build sandbox's network policy.

## ✅ Executed locally — passed

| # | Check | Tool / how | Result |
|---|---|---|---|
| 1 | Full local end-to-end test: real PostgreSQL, 5 services, both jobs, monolith, timer script | `scripts/local/local-e2e-test.sh` | **33 / 33 PASS** |
| 1a | DB bootstrap idempotency (run twice, stable row counts) | ↑ | PASS |
| 1b | Schema isolation: `svc_catalog` gets *permission denied* on the `customers` schema | ↑ | PASS |
| 1c | All 5 `/healthz` endpoints | ↑ | PASS |
| 1d | `GET /checkout` → 200 with order, customer, product, inventory, pricing (₹2,999 + 18% GST = ₹3,538.82) and per-hop timings | ↑ | PASS |
| 1e | `X-Request-ID` present in the logs of **all five** services | ↑ | PASS |
| 1f | Out-of-stock order (ORD-1004) → `WAITLISTED`, gateway serves the web app at `/` | ↑ | PASS |
| 1g | Canary PASS → emits `Availability=1` and `Latency` (dry-run) | ↑ | PASS |
| 1h | **Drill 1 logic:** inventory killed → checkout **503** with `dependency=inventory` (root cause propagated through orders); canary emits `Availability=0` and **no** Latency | ↑ | PASS |
| 1i | **Drill 2 logic:** `INVENTORY_SQL_DELAY_SECONDS=2.5` → checkout **200 in ~2.53 s**, `timings_ms.inventory` ≈ 2510 | ↑ | PASS |
| 1j | Monolith seed idempotent; `/stock` 200; timer script reports `stock_ok=1, pg_ready=1` | ↑ | PASS |
| 1j2 | Timer collects self-managed PostgreSQL internals (connections, % of max, longest query, cache hit, deadlocks/min, size) into a valid 9-metric payload; `/api/dbstats` returns 200, then 503 when the DB is down | ↑ | PASS |
| 1k | **Drill 3 logic:** PostgreSQL stopped → `/healthz` **200**, `/stock` **503**, timer reports `stock_ok=0, pg_ready=0`, 503 logged as JSON; recovery → 200 | ↑ | PASS |
| 2 | Kubernetes manifests rendered with `envsubst` (same as the deploy script), no leftover placeholders, schema-validated | kubeconform `-strict`, K8s 1.33 schemas | **21 / 21 valid** |
| 3 | YAML lint (manifests and rendered output) | yamllint (relaxed) | clean |
| 4 | Shell scripts (deploy, validate, drills, teardown, timer script) | shellcheck `-S warning` + `bash -n` | clean |
| 5 | EC2 user-data template syntax | `bash -n` | OK |
| 6 | Python syntax for all modules | `py_compile` | OK |
| 7 | HCL syntax and formatting for all `.tf` files | `tofu fmt -recursive` (parses every file) | OK (formatted) |
| 8 | CloudWatch Agent JSON | `json.tool` | OK |
| 9 | Mermaid architecture diagram | mermaid 11 parser | `flowchart-v2` OK |
| 10 | Both UIs rendered in headless Chrome, desktop and mobile, healthy and drill states | Playwright screenshots | reviewed; layout fixes applied |

Bugs that local testing caught and that are now fixed:
- **Root-cause masking:** the gateway reported `dependency=orders` when inventory was down. It now propagates the deepest failing dependency (`dependency=inventory`, `via=orders`).
- **Encoding:** a database created with a C/SQL_ASCII encoding failed on the UTF-8 "·" in card names. The fix creates databases as UTF8 (EC2 user-data uses `createdb -E UTF8 -T template0`) and forces `client_encoding=UTF8` on every connection.
- **Connection leak:** psycopg2's `with conn:` doesn't close connections, so the monolith now closes them explicitly.
- **Timer edge case:** a curl failure produced `000000` (invalid JSON). It now normalises to `0`.

## ✅ Terraform: validated with real providers (second pass)

After the switch to [bkrrajmali/aws-terraform-modules](https://github.com/bkrrajmali/aws-terraform-modules) and `terraform.tfvars`, the Terraform was checked with OpenTofu 1.13.12 and the AWS provider 6.75.0. The providers were installed from their GitHub releases into a local mirror.

| Check | Result |
|---|---|
| All 24 modules of the library at `2c431bc` (`validate`, as its CI does) | 24 / 24 valid |
| Patched `rds` and `eks-cluster` modules (`fmt`, `validate`) | valid |
| This project (`init` + `validate`) against the patched modules | **valid** |
| Mocked full `apply` reading `terraform.tfvars` (`tofu test`, mocked AWS provider): 4 dashboards, 3 SNS topics, thresholds converted from tfvars (GiB → bytes, ms → s), parameter group created | PASS |
| Partial overrides keep the defaults of unspecified keys; an email creates one subscription per scope | PASS |
| `alarms.checkout_latency_ms = 3000` is rejected by validation | PASS |

Third pass, after moving logging and monitoring onto the new `cloudwatch-logging` and `cloudwatch-monitoring` modules:

| Check | Result |
|---|---|
| New modules `cloudwatch-logging`, `cloudwatch-monitoring` (`fmt`, `validate`) | valid |
| Project `init` + `validate` | valid |
| Mocked apply with `terraform.tfvars`: 4 dashboards; 3 topics, none for overview; 9/10/8 alarms per scope with the names the drill scripts use; RDS thresholds converted; `__ALARMS__` replaced with real ARNs; 4/2/3 log groups; 10 saved queries; 2 log metric filters; 2 X-Ray rules | PASS |
| Overrides (thresholds, alarm email: one subscription per scope topic, `rds.log_exports` drives the RDS log groups) | PASS |
| Latency guard rejects 3000 ms | PASS |

The mocked test used a test-only copy of `rds` with the password line wrapped in `try()`, because OpenTofu tests cannot mock ephemeral values. `plan` and `apply` against a real account still need your credentials.

## ⏳ Requires an AWS deployment (not executed)

| Item | Why it couldn't run here | How it gets verified |
|---|---|---|
| `terraform plan/apply` against AWS | No AWS credentials (`validate` and a mocked apply did run, see above) | `make lint` then `scripts/01-deploy-infra.sh` |
| EKS cluster, node group, add-ons, Pod Identity associations | AWS | `04-validate.sh` §1 |
| IAM DB authentication with Pod Identity credentials (`generate_db_auth_token`, `rds_iam` grant, `verify-full` TLS with the RDS CA bundle) | AWS. Locally the same code path runs with `DB_AUTH_MODE=password` | `04-validate.sh` §2; `kubectl logs deploy/inventory \| grep '"auth": "iam"'` |
| Container image build + push (`ADD` of the RDS CA bundle) | No Docker daemon | `scripts/02-build-and-push.sh` |
| Container Insights metrics, Fluent Bit `log_processed.*` parsing | AWS | `04-validate.sh` §4 |
| Application Signals auto-instrumentation and service map, X-Ray sampling | AWS | `04-validate.sh` §5 |
| `PutMetricData` from the canary and the systemd timer (local runs used dry-run) | AWS | `04-validate.sh` §6 |
| EC2 user-data on Amazon Linux 2023 (`postgresql16-server`, `python3-psycopg2`, systemd units, agent) | AL2023 instance | `04-validate.sh` §7; `/var/log/user-data.log` |
| RDS Enhanced Monitoring, Database Insights, log export | AWS | `04-validate.sh` §8 |
| Alarm transitions + SNS ALARM/OK emails, dashboard rendering | AWS | `scripts/drills/*` (`verify`/`recover` wait for state changes) |
| The three drills end to end on real infrastructure | AWS | `make drill1 STEP=start` … |

## Known assumptions to confirm on the first deploy
1. **Kubernetes version** defaults to `1.33`. If EKS has moved it out of standard support by the time you deploy, set `kubernetes_version` in `terraform.tfvars`.
2. **Add-on controller name** `amazon-cloudwatch-observability-controller-manager`: if it differs, the deploy script only warns and continues.
3. **Fluent Bit JSON merge** (`log_processed.*`): if your add-on version doesn't merge JSON, use the `parse @message` variants noted in `docs/logs-insights-queries.md`.
4. **Application Signals discovery** is enabled by `01-deploy-infra.sh` through `aws application-signals start-discovery`. Older CLIs need a one-time console click.
5. **Pod Security:** the namespace enforces `baseline` (and warns on `restricted`) because the injected ADOT init container doesn't declare a restricted-compliant security context.
