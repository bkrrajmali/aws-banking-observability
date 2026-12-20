# Monitoring, one cloudwatch-monitoring module call per scope. Each creates its
# own SNS topic (<name>-alarms), its alarms (<name>-<key>) and its dashboard.
#   eks = card-checkout microservices on EKS (app + cluster)
#   ec2 = branch monolith on EC2 + its self-managed PostgreSQL (IaaS)
#   rds = managed PostgreSQL that backs the EKS services
# The overview dashboard is a fourth call with no topic and no alarms.

locals {
  alarm_emails = var.observability.alarm_email == "" ? [] : [var.observability.alarm_email]

  eks_dims = { Application = "eks-banking-checkout", Check = "checkout" }
  ec2_dims = { Application = "ec2-branch-monolith", Check = "stock" }
  ec2_pg   = { Application = "ec2-branch-monolith", Check = "postgres-ready" }
  ec2_db   = { Application = "ec2-branch-monolith", Component = "postgresql" }
  ec2_atm  = { Application = "ec2-branch-monolith", Component = "atm" }
  rds_dims = { DBInstanceIdentifier = module.rds.identifier }

  k8s_services = ["gateway", "orders", "customers", "catalog", "inventory"]
  a            = var.alarms
  # Every alarm email links to its runbook: docs/runbooks/<scope>-<key>.md
  runbook = "Runbook: ${trimsuffix(var.observability.runbook_base_url, "/")}"
}

# =============================== EKS =======================================
module "monitoring_eks" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/cloudwatch-monitoring?ref=v1.3.0"

  name         = "${local.name}-eks"
  alarm_emails = local.alarm_emails

  metric_alarms = { for k, v in merge(
    {
      checkout-availability = {
        description         = "EKS end-to-end checkout canary failing (HTTP status or payload validation)."
        namespace           = local.metric_ns
        metric_name         = "Availability"
        dimensions          = local.eks_dims
        evaluation_periods  = 3
        datapoints_to_alarm = 2
        comparison_operator = "LessThanThreshold"
        threshold           = 1
        treat_missing_data  = "breaching" # a silent canary is a failing canary
      }
      checkout-latency = {
        description         = "Successful checkout latency above ${local.a.checkout_latency_ms} ms."
        namespace           = local.metric_ns
        metric_name         = "Latency"
        dimensions          = local.eks_dims
        evaluation_periods  = 3
        datapoints_to_alarm = 2
        comparison_operator = "GreaterThanThreshold"
        threshold           = local.a.checkout_latency_ms
        treat_missing_data  = "notBreaching" # latency is only published for successful checks
      }
      failed-nodes = {
        description         = "One or more EKS worker nodes are failing."
        namespace           = "ContainerInsights"
        metric_name         = "cluster_failed_node_count"
        dimensions          = { ClusterName = local.eks_name }
        statistic           = "Maximum"
        comparison_operator = "GreaterThanThreshold"
        threshold           = 0
        treat_missing_data  = "notBreaching"
      }
      node-cpu-high = {
        description         = "EKS node CPU above ${local.a.eks_node_cpu_pct}%."
        namespace           = "ContainerInsights"
        metric_name         = "node_cpu_utilization"
        dimensions          = { ClusterName = local.eks_name }
        period              = 300
        comparison_operator = "GreaterThanThreshold"
        threshold           = local.a.eks_node_cpu_pct
        treat_missing_data  = "notBreaching"
      }
    },
    {
      for s in local.k8s_services : "${s}-no-running-pods" => {
        description         = "Container Insights reports zero running pods for service ${s}."
        namespace           = "ContainerInsights"
        metric_name         = "service_number_of_running_pods"
        dimensions          = { ClusterName = local.eks_name, Namespace = local.app_namespace, Service = s }
        evaluation_periods  = 2
        datapoints_to_alarm = 2
        comparison_operator = "LessThanThreshold"
        threshold           = 1
        treat_missing_data  = "breaching"
      }
    },
  ) : k => merge(v, { description = trimspace("${try(v.description, "")} ${local.runbook}/eks-${k}.md") }) }

  composite_alarms = {
    checkout-impact = {
      description = "Checkout canary failing AND at least one microservice has no running pods (likely cause found). ${local.runbook}/eks-checkout-impact.md"
      alarm_rule  = "ALARM(\"${local.name}-eks-checkout-availability\") AND (${join(" OR ", [for s in local.k8s_services : "ALARM(\"${local.name}-eks-${s}-no-running-pods\")"])})"
    }
  }

  dashboard_widgets = local.eks_widgets

  # Application Signals auto-instrumentation samples through the X-Ray remote sampler.
  xray_sampling_rules = {
    "${var.project}-checkout" = {
      priority       = 100
      reservoir_size = var.observability.xray_checkout_reservoir
      fixed_rate     = var.observability.xray_checkout_fixed_rate
      url_path       = "/checkout*"
      http_method    = "GET"
    }
    "${var.project}-other" = {
      priority   = 200
      fixed_rate = var.observability.xray_default_fixed_rate
    }
  }
}

# =============================== EC2 =======================================
module "monitoring_ec2" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/cloudwatch-monitoring?ref=v1.3.0"

  name         = "${local.name}-ec2"
  alarm_emails = local.alarm_emails

  metric_alarms = { for k, v in {
    # ---- application (systemd timer) ----
    stock-availability = {
      description         = "EC2 branch monolith /stock check failing."
      namespace           = local.metric_ns
      metric_name         = "Availability"
      dimensions          = local.ec2_dims
      datapoints_to_alarm = 2
      comparison_operator = "LessThanThreshold"
      threshold           = 1
      treat_missing_data  = "breaching"
    }
    postgres-not-ready = {
      description         = "pg_isready failing for the local PostgreSQL on the monolith."
      namespace           = local.metric_ns
      metric_name         = "Availability"
      dimensions          = local.ec2_pg
      datapoints_to_alarm = 2
      comparison_operator = "LessThanThreshold"
      threshold           = 1
      treat_missing_data  = "breaching"
    }
    # ---- host ----
    status-check-failed = {
      description         = "EC2 instance or system status check failed."
      namespace           = "AWS/EC2"
      metric_name         = "StatusCheckFailed"
      dimensions          = { InstanceId = module.monolith.instance_id }
      statistic           = "Maximum"
      evaluation_periods  = 2
      comparison_operator = "GreaterThanOrEqualToThreshold"
      threshold           = 1
      treat_missing_data  = "breaching"
    }
    cpu-high = {
      description         = "EC2 CPU above ${local.a.ec2_cpu_pct}% for 15 minutes."
      namespace           = "AWS/EC2"
      metric_name         = "CPUUtilization"
      dimensions          = { InstanceId = module.monolith.instance_id }
      period              = 300
      comparison_operator = "GreaterThanThreshold"
      threshold           = local.a.ec2_cpu_pct
      treat_missing_data  = "notBreaching"
    }
    memory-high = {
      description         = "EC2 memory used above ${local.a.ec2_memory_pct}% (CloudWatch Agent)."
      namespace           = "CWAgent"
      metric_name         = "mem_used_percent"
      dimensions          = { InstanceId = module.monolith.instance_id }
      evaluation_periods  = 5
      datapoints_to_alarm = 3
      comparison_operator = "GreaterThanThreshold"
      threshold           = local.a.ec2_memory_pct
      treat_missing_data  = "notBreaching"
    }
    disk-high = {
      description         = "EC2 root disk used above ${local.a.ec2_disk_pct}% (CloudWatch Agent)."
      namespace           = "CWAgent"
      metric_name         = "disk_used_percent"
      dimensions          = { InstanceId = module.monolith.instance_id }
      statistic           = "Maximum"
      period              = 300
      evaluation_periods  = 1
      comparison_operator = "GreaterThanThreshold"
      threshold           = local.a.ec2_disk_pct
      treat_missing_data  = "notBreaching"
    }
    # ---- self-managed PostgreSQL (published by branch-healthcheck.sh) ----
    pg-connections = {
      description         = "Self-managed PostgreSQL: > ${local.a.ec2_pg_connections_pct}% of max_connections in use"
      namespace           = local.metric_ns
      metric_name         = "ConnectionsUsedPct"
      dimensions          = local.ec2_db
      statistic           = "Maximum"
      evaluation_periods  = 5
      datapoints_to_alarm = 3
      comparison_operator = "GreaterThanThreshold"
      threshold           = local.a.ec2_pg_connections_pct
      treat_missing_data  = "notBreaching" # DB down is covered by postgres-not-ready
    }
    pg-long-query = {
      description         = "Self-managed PostgreSQL: a query has been running > ${local.a.ec2_pg_long_query_seconds} s"
      namespace           = local.metric_ns
      metric_name         = "LongestActiveQuerySeconds"
      dimensions          = local.ec2_db
      statistic           = "Maximum"
      evaluation_periods  = 5
      datapoints_to_alarm = 3
      comparison_operator = "GreaterThanThreshold"
      threshold           = local.a.ec2_pg_long_query_seconds
      treat_missing_data  = "notBreaching"
    }
    pg-cache-hit = {
      description         = "Self-managed PostgreSQL: buffer cache hit ratio < ${local.a.ec2_pg_cache_hit_pct}%"
      namespace           = local.metric_ns
      metric_name         = "CacheHitRatio"
      dimensions          = local.ec2_db
      evaluation_periods  = 5
      datapoints_to_alarm = 3
      comparison_operator = "LessThanThreshold"
      threshold           = local.a.ec2_pg_cache_hit_pct
      treat_missing_data  = "notBreaching"
    }
    # ---- ATMs (published by branch-healthcheck.sh from branch.atm_cassettes / atm_events) ----
    atm-cash-low = {
      description         = "An ATM cassette is below ${local.a.atm_low_fill_pct}% of capacity. Refill it from the branch app (http://localhost:8081)."
      namespace           = local.metric_ns
      metric_name         = "MinCassetteFillPct"
      dimensions          = local.ec2_atm
      statistic           = "Minimum"
      evaluation_periods  = 2
      datapoints_to_alarm = 2
      comparison_operator = "LessThanThreshold"
      threshold           = local.a.atm_low_fill_pct
      treat_missing_data  = "notBreaching"
    }
    atm-out-of-cash = {
      description         = "At least one ATM is out of cash (less than 2,000 INR) and is declining customers."
      namespace           = local.metric_ns
      metric_name         = "AtmsOutOfCash"
      dimensions          = local.ec2_atm
      statistic           = "Maximum"
      evaluation_periods  = 2
      datapoints_to_alarm = 2
      comparison_operator = "GreaterThanOrEqualToThreshold"
      threshold           = 1
      treat_missing_data  = "notBreaching"
    }
    atm-declines-high = {
      description         = "ATMs declined more than ${local.a.atm_declines_per_min} withdrawals a minute (no cash or customers without funds)."
      namespace           = local.metric_ns
      metric_name         = "AtmDeclines"
      dimensions          = local.ec2_atm
      statistic           = "Sum"
      evaluation_periods  = 3
      datapoints_to_alarm = 2
      comparison_operator = "GreaterThanThreshold"
      threshold           = local.a.atm_declines_per_min
      treat_missing_data  = "notBreaching"
    }
    pg-deadlocks = {
      description         = "Self-managed PostgreSQL: deadlocks detected"
      namespace           = local.metric_ns
      metric_name         = "DeadlocksPerMinute"
      dimensions          = local.ec2_db
      statistic           = "Sum"
      evaluation_periods  = 5
      datapoints_to_alarm = 3
      comparison_operator = "GreaterThanThreshold"
      threshold           = 0
      treat_missing_data  = "notBreaching"
    }
  } : k => merge(v, { description = trimspace("${try(v.description, "")} ${local.runbook}/ec2-${k}.md") }) }

  dashboard_widgets = local.ec2_widgets
}

# =============================== RDS =======================================
locals {
  rds_alarms = {
    cpu         = { metric = "CPUUtilization", op = "GreaterThanThreshold", threshold = local.a.rds_cpu_pct, stat = "Average", desc = "RDS CPU > ${local.a.rds_cpu_pct}%" }
    connections = { metric = "DatabaseConnections", op = "GreaterThanThreshold", threshold = local.a.rds_connections, stat = "Maximum", desc = "RDS connections > ${local.a.rds_connections}" }
    storage     = { metric = "FreeStorageSpace", op = "LessThanThreshold", threshold = local.a.rds_free_storage_gib * 1073741824, stat = "Minimum", desc = "RDS free storage < ${local.a.rds_free_storage_gib} GiB" }
    read-lat    = { metric = "ReadLatency", op = "GreaterThanThreshold", threshold = local.a.rds_read_latency_ms / 1000, stat = "Average", desc = "RDS read I/O latency > ${local.a.rds_read_latency_ms} ms" }
    write-lat   = { metric = "WriteLatency", op = "GreaterThanThreshold", threshold = local.a.rds_write_latency_ms / 1000, stat = "Average", desc = "RDS write I/O latency > ${local.a.rds_write_latency_ms} ms" }
    memory      = { metric = "FreeableMemory", op = "LessThanThreshold", threshold = local.a.rds_freeable_memory_mib * 1048576, stat = "Minimum", desc = "RDS freeable memory < ${local.a.rds_freeable_memory_mib} MiB" }
    queue-depth = { metric = "DiskQueueDepth", op = "GreaterThanThreshold", threshold = local.a.rds_disk_queue_depth, stat = "Average", desc = "RDS disk queue depth > ${local.a.rds_disk_queue_depth} (storage bottleneck)" }
    db-load     = { metric = "DBLoad", op = "GreaterThanThreshold", threshold = local.a.rds_db_load, stat = "Average", desc = "Average active sessions > ${local.a.rds_db_load} (vCPU count): check waits in Database Insights" }
  }
}

module "monitoring_rds" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/cloudwatch-monitoring?ref=v1.3.0"

  name         = "${local.name}-rds"
  alarm_emails = local.alarm_emails

  metric_alarms = {
    for k, v in local.rds_alarms : k => {
      description         = "${v.desc}. ${local.runbook}/rds-${k}.md"
      namespace           = "AWS/RDS"
      metric_name         = v.metric
      dimensions          = local.rds_dims
      statistic           = v.stat
      evaluation_periods  = 5
      datapoints_to_alarm = 3
      comparison_operator = v.op
      threshold           = v.threshold
      treat_missing_data  = "notBreaching"
    }
  }

  # RDS is the database for EKS: if checkout degrades while an RDS alarm fires,
  # page the RDS owners with that context.
  composite_alarms = {
    impacting-eks-checkout = {
      description = "EKS checkout is failing or slow AND RDS shows a health alarm: database is the likely cause. ${local.runbook}/rds-impacting-eks-checkout.md"
      alarm_rule  = "(ALARM(\"${module.monitoring_eks.metric_alarm_names["checkout-availability"]}\") OR ALARM(\"${module.monitoring_eks.metric_alarm_names["checkout-latency"]}\")) AND (${join(" OR ", [for k, _ in local.rds_alarms : "ALARM(\"${local.name}-rds-${k}\")"])})"
    }
  }

  dashboard_widgets = local.rds_widgets
}

# ============================= Overview ====================================
module "monitoring_overview" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/cloudwatch-monitoring?ref=v1.3.0"

  name              = "${local.name}-overview"
  create_sns_topic  = false
  dashboard_widgets = local.overview_widgets
}
