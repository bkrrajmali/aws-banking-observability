# Logging, one cloudwatch-logging module call per monitoring scope:
# log groups (bounded retention, removed on destroy), saved Logs Insights
# queries and log-based metrics.

locals {
  app_lg = "/aws/containerinsights/${local.eks_name}/application"
  rds_id = "${local.name}-pg" # string, not module.rds.identifier: RDS waits for these log groups
}

# ------------------------------ EKS ----------------------------------------
module "logging_eks" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/cloudwatch-logging?ref=v1.3.0"

  log_groups = {
    for k in ["application", "dataplane", "host", "performance"] :
    k => { name = "/aws/containerinsights/${local.eks_name}/${k}", retention_in_days = local.retention }
  }

  query_definitions = {
    follow-one-request = {
      name           = "${var.project}/eks/follow-one-request"
      log_group_keys = ["application"]
      query          = <<-EOT
        fields @timestamp, log_processed.service as service, log_processed.message as msg, log_processed.status as status, log_processed.latency_ms as ms, log_processed.trace_id as trace
        | filter log_processed.request_id = "REPLACE_WITH_REQUEST_ID"
        | sort @timestamp asc
      EOT
    }
    checkout-errors-by-service = {
      name           = "${var.project}/eks/checkout-errors-by-service"
      log_group_keys = ["application"]
      query          = <<-EOT
        filter kubernetes.namespace_name = "banking" and (log_processed.level = "ERROR" or log_processed.status >= 500)
        | stats count(*) as errors by log_processed.service as service, log_processed.dependency as dependency, bin(1m)
        | sort errors desc
      EOT
    }
    latency-percentiles-by-service = {
      name           = "${var.project}/eks/latency-percentiles-by-service"
      log_group_keys = ["application"]
      query          = <<-EOT
        filter kubernetes.namespace_name = "banking" and log_processed.message = "request completed" and log_processed.path not like /healthz/
        | stats count(*) as requests, avg(log_processed.latency_ms) as avg_ms, pct(log_processed.latency_ms, 95) as p95_ms, pct(log_processed.latency_ms, 99) as p99_ms by log_processed.service as service
        | sort p99_ms desc
      EOT
    }
    card-issuances = {
      name           = "${var.project}/eks/card-issuances"
      log_group_keys = ["application"]
      query          = <<-EOT
        filter log_processed.message = "card issuance" or log_processed.message = "card issued" or log_processed.message like /reservation/
        | fields @timestamp, log_processed.service as service, log_processed.order_id as order_id, log_processed.status as status, log_processed.result as result, log_processed.payment_id as payment_id, log_processed.request_id as request_id
        | sort @timestamp desc
        | limit 50
      EOT
    }
    canary-results = {
      name           = "${var.project}/eks/canary-results"
      log_group_keys = ["application"]
      query          = <<-EOT
        filter kubernetes.container_name = "checkout-canary"
        | fields @timestamp, log_processed.result as result, log_processed.http_status as http, log_processed.latency_ms as ms, log_processed.reason as reason, log_processed.request_id as request_id
        | sort @timestamp desc
        | limit 60
      EOT
    }
  }

  # Log-based metric: ERROR lines per service, from the structured app logs.
  metric_filters = {
    "${local.name}-eks-app-errors" = {
      log_group_key    = "application"
      pattern          = "{ $.log_processed.level = \"ERROR\" }"
      metric_name      = "AppErrorLogs"
      metric_namespace = local.metric_ns
      # Dimension values must be selectors from the log line (no fixed values).
      dimensions = { Service = "$.log_processed.service" }
    }
  }
}

# ------------------------------ RDS ----------------------------------------
module "logging_rds" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/cloudwatch-logging?ref=v1.3.0"

  log_groups = {
    for k in var.rds.log_exports :
    k => { name = "/aws/rds/instance/${local.rds_id}/${k}", retention_in_days = local.retention }
  }

  query_definitions = contains(var.rds.log_exports, "postgresql") ? {
    slow-statements = {
      name           = "${var.project}/rds/slow-statements"
      log_group_keys = ["postgresql"]
      query          = <<-EOT
        filter @message like /duration:/
        | parse @message /duration: (?<duration_ms>[0-9.]+) ms/
        | parse @message /(?<db_user>svc_[a-z]+)@/
        | fields @timestamp, db_user, duration_ms, @message
        | sort duration_ms desc
        | limit 50
      EOT
    }
    connections-by-role = {
      name           = "${var.project}/rds/connections-by-role"
      log_group_keys = ["postgresql"]
      query          = <<-EOT
        filter @message like /connection authorized/
        | parse @message /user=(?<db_user>[a-z_]+)/
        | stats count(*) as connections by db_user, bin(5m)
      EOT
    }
    auth-failures = {
      name           = "${var.project}/rds/auth-failures"
      log_group_keys = ["postgresql"]
      query          = <<-EOT
        filter @message like /FATAL/ and (@message like /authentication/ or @message like /PAM/)
        | fields @timestamp, @message
        | sort @timestamp desc
      EOT
    }
  } : {}
}

# ------------------------------ EC2 ----------------------------------------
module "logging_ec2" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/cloudwatch-logging?ref=v1.3.0"

  log_groups = { for k, n in local.monolith_log_groups : k => { name = n, retention_in_days = local.retention } }

  query_definitions = {
    monolith-errors = {
      name           = "${var.project}/ec2/monolith-errors"
      log_group_keys = ["app", "healthcheck"]
      query          = <<-EOT
        fields @timestamp, @log, level, path, status, message, stock_http, pg_ready
        | filter level = "ERROR" or status >= 500 or stock_http != 200 or pg_ready = 0
        | sort @timestamp desc
        | limit 50
      EOT
    }
    postgres-log = {
      name           = "${var.project}/ec2/postgres-log"
      log_group_keys = ["postgresql"]
      query          = <<-EOT
        fields @timestamp, @message
        | filter @message like /FATAL|ERROR|shutdown|ready to accept|duration:/
        | sort @timestamp desc
        | limit 50
      EOT
    }
    atm-activity = {
      name           = "${var.project}/ec2/atm-activity"
      log_group_keys = ["app"]
      query          = <<-EOT
        filter message like /atm/
        | fields @timestamp, message, atm_id, result, reason, amount_inr, source, cash_loaded_inr
        | sort @timestamp desc
        | limit 100
      EOT
    }
    atm-declines-by-atm = {
      name           = "${var.project}/ec2/atm-declines-by-atm"
      log_group_keys = ["app"]
      query          = <<-EOT
        filter message = "atm withdrawal" and result = "DECLINED"
        | stats count(*) as declines by atm_id, reason
        | sort declines desc
      EOT
    }
    teller-transactions = {
      name           = "${var.project}/ec2/teller-transactions"
      log_group_keys = ["app"]
      query          = <<-EOT
        filter message = "teller transaction"
        | fields @timestamp, status, txn_type, account_no, amount_inr, txn_id, error, latency_ms, request_id
        | sort @timestamp desc
        | limit 50
      EOT
    }
    stock-latency-trend = {
      name           = "${var.project}/ec2/stock-latency-trend"
      log_group_keys = ["healthcheck"]
      query          = <<-EOT
        filter message = "synthetic stock check"
        | stats avg(latency_ms) as avg_ms, min(stock_ok) as worst_stock, min(pg_ready) as worst_pg by bin(5m)
      EOT
    }
  }

  # Log-based metric: HTTP 5xx responses from the monolith.
  metric_filters = {
    "${local.name}-ec2-http-5xx" = {
      log_group_key    = "app"
      pattern          = "{ $.status >= 500 }"
      metric_name      = "Http5xxLogs"
      metric_namespace = local.metric_ns
      metric_value     = "1"
      default_value    = 0
      dimensions       = null
    }
  }
}
