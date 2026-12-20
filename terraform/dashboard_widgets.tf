# Dashboard widget definitions, one list per monitoring scope. The dashboards
# themselves are created by the cloudwatch-monitoring module calls in monitoring.tf.
# "__ALARMS__" is filled in by the module with that scope's own alarm ARNs.
# Four dashboards:
#   banking-obs-eks       EKS card-checkout microservices (synthetic SLI, pods, App Signals, nodes, logs)
#   banking-obs-ec2       EC2 branch monolith + its self-managed PostgreSQL (IaaS)
#   banking-obs-rds       RDS PostgreSQL that backs the EKS services
#   banking-obs-overview  one row per scope + all alarms, linking to the three above
locals {
  ns  = local.metric_ns
  rg  = var.region
  cid = local.eks_name
  db  = module.rds.identifier
  iid = module.monolith.instance_id

  dash_url = { for k in ["eks", "ec2", "rds", "overview"] : k => "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards/dashboard/${local.name}-${k}" }

  text = { type = "text", x = 0, width = 24, height = 2 }


  # helper: a time-series widget
  # (kept explicit below for readability in a training repo)

  # ============================== EKS ======================================
  eks_widgets = [
    merge(local.text, { y = 0, properties = { markdown = "# EKS · card-checkout microservices\nScope: gateway → orders → customers · catalog · inventory on `${local.cid}`. Database tier has its own dashboard: [RDS](${local.dash_url.rds}). Branch app: [EC2](${local.dash_url.ec2}). Runbook: Drills 1–2." } }),
    { type = "alarm", x = 0, y = 2, width = 24, height = 3, properties = { title = "EKS alarms", alarms = "__ALARMS__" } },
    {
      type = "metric", x = 0, y = 5, width = 8, height = 6
      properties = {
        title   = "Checkout availability (synthetic, 1 = pass)", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [[local.ns, "Availability", "Application", "eks-banking-checkout", "Check", "checkout", { label = "checkout" }]]
        yAxis   = { left = { min = 0, max = 1.05 } }
      }
    },
    {
      type = "metric", x = 8, y = 5, width = 8, height = 6
      properties = {
        title = "Checkout latency, successful requests (ms)", region = local.rg, view = "timeSeries", period = 60
        metrics = [
          [local.ns, "Latency", "Application", "eks-banking-checkout", "Check", "checkout", { stat = "Average", label = "avg" }],
          ["...", { stat = "Maximum", label = "max" }],
        ]
        annotations = { horizontal = [{ value = var.alarms.checkout_latency_ms, label = "alarm", color = "#d62728" }] }
      }
    },
    {
      type = "metric", x = 16, y = 5, width = 8, height = 6
      properties = {
        title   = "Running pods per service", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [for s in local.k8s_services : ["ContainerInsights", "service_number_of_running_pods", "ClusterName", local.cid, "Namespace", local.app_namespace, "Service", s, { label = s }]]
      }
    },
    {
      type = "metric", x = 0, y = 11, width = 8, height = 6
      properties = {
        title   = "Application Signals · p99 latency by service", region = local.rg, view = "timeSeries"
        metrics = [[{ expression = "SEARCH('{ApplicationSignals,Environment,Service} MetricName=\"Latency\"', 'p99', 60)", id = "e1", label = "" }]]
      }
    },
    {
      type = "metric", x = 8, y = 11, width = 8, height = 6
      properties = {
        title   = "Application Signals · faults (5xx) by service", region = local.rg, view = "timeSeries"
        metrics = [[{ expression = "SEARCH('{ApplicationSignals,Environment,Service} MetricName=\"Fault\"', 'Sum', 60)", id = "e2", label = "" }]]
      }
    },
    {
      type = "metric", x = 16, y = 11, width = 8, height = 6
      properties = {
        title   = "Pod restarts per service", region = local.rg, view = "timeSeries", stat = "Maximum", period = 60
        metrics = [[{ expression = "SEARCH('{ContainerInsights,ClusterName,Namespace,PodName} MetricName=\"pod_number_of_container_restarts\" Namespace=\"banking\"', 'Maximum', 60)", id = "e3", label = "" }]]
      }
    },
    {
      type = "metric", x = 0, y = 17, width = 8, height = 6
      properties = {
        title   = "Pod CPU % per service", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [for s in local.k8s_services : ["ContainerInsights", "pod_cpu_utilization", "ClusterName", local.cid, "Namespace", local.app_namespace, "Service", s, { label = s }]]
      }
    },
    {
      type = "metric", x = 8, y = 17, width = 8, height = 6
      properties = {
        title   = "Pod memory % per service", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [for s in local.k8s_services : ["ContainerInsights", "pod_memory_utilization", "ClusterName", local.cid, "Namespace", local.app_namespace, "Service", s, { label = s }]]
      }
    },
    {
      type = "metric", x = 16, y = 17, width = 8, height = 6
      properties = {
        title = "Cluster: node CPU / memory %, node count", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [
          ["ContainerInsights", "node_cpu_utilization", "ClusterName", local.cid, { label = "node CPU %" }],
          [".", "node_memory_utilization", ".", ".", { label = "node memory %" }],
          [".", "cluster_node_count", ".", ".", { label = "nodes", yAxis = "right" }],
        ]
      }
    },
    {
      type = "log", x = 0, y = 23, width = 24, height = 6
      properties = {
        title = "Checkout errors (structured logs, latest)", region = local.rg, view = "table"
        query = "SOURCE '/aws/containerinsights/${local.cid}/application' | fields @timestamp, log_processed.service as service, log_processed.request_id as request_id, log_processed.status as status, log_processed.dependency as dependency, log_processed.message as message | filter kubernetes.namespace_name = 'banking' and (log_processed.level = 'ERROR' or log_processed.status >= 500) | sort @timestamp desc | limit 20"
      }
    },
  ]

  # ============================== RDS ======================================
  rds_widgets = [
    merge(local.text, { y = 0, properties = { markdown = "# RDS · managed PostgreSQL for the EKS services\nInstance `${local.db}` · schemas orders · customers · catalog · inventory · IAM-auth roles `svc_*`. Open **Database Insights** for top SQL and waits. Consumers: [EKS dashboard](${local.dash_url.eks})." } }),
    { type = "alarm", x = 0, y = 2, width = 24, height = 3, properties = { title = "RDS alarms", alarms = "__ALARMS__" } },
    {
      type = "metric", x = 0, y = 5, width = 8, height = 6
      properties = {
        title       = "DB load (average active sessions): CPU vs waits", region = local.rg, view = "timeSeries", stat = "Average", period = 60, stacked = true
        metrics     = [["AWS/RDS", "DBLoadCPU", "DBInstanceIdentifier", local.db], [".", "DBLoadNonCPU", ".", "."]]
        annotations = { horizontal = [{ value = var.alarms.rds_db_load, label = "alarm (vCPUs)" }] }
      }
    },
    {
      type = "metric", x = 8, y = 5, width = 8, height = 6
      properties = {
        title       = "CPU %", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics     = [["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", local.db]]
        annotations = { horizontal = [{ value = var.alarms.rds_cpu_pct, label = "alarm" }] }
      }
    },
    {
      type = "metric", x = 16, y = 5, width = 8, height = 6
      properties = {
        title   = "Connections", region = local.rg, view = "timeSeries", stat = "Maximum", period = 60
        metrics = [["AWS/RDS", "DatabaseConnections", "DBInstanceIdentifier", local.db]]
      }
    },
    {
      type = "metric", x = 0, y = 11, width = 8, height = 6
      properties = {
        title   = "I/O latency (s)", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [["AWS/RDS", "ReadLatency", "DBInstanceIdentifier", local.db], [".", "WriteLatency", ".", "."]]
      }
    },
    {
      type = "metric", x = 8, y = 11, width = 8, height = 6
      properties = {
        title = "IOPS and disk queue depth", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [
          ["AWS/RDS", "ReadIOPS", "DBInstanceIdentifier", local.db],
          [".", "WriteIOPS", ".", "."],
          [".", "DiskQueueDepth", ".", ".", { yAxis = "right" }],
        ]
      }
    },
    {
      type = "metric", x = 16, y = 11, width = 8, height = 6
      properties = {
        title   = "Free storage and freeable memory (bytes)", region = local.rg, view = "timeSeries", stat = "Minimum", period = 300
        metrics = [["AWS/RDS", "FreeStorageSpace", "DBInstanceIdentifier", local.db], [".", "FreeableMemory", ".", ".", { yAxis = "right" }]]
      }
    },
    {
      type = "log", x = 0, y = 17, width = 12, height = 6
      properties = {
        title = "Slow statements by service role (postgresql log)", region = local.rg, view = "table"
        query = "SOURCE '/aws/rds/instance/${local.db}/postgresql' | filter @message like /duration:/ | parse @message /duration: (?<duration_ms>[0-9.]+) ms/ | parse @message /(?<db_user>svc_[a-z]+)@/ | fields @timestamp, db_user, duration_ms | sort duration_ms desc | limit 20"
      }
    },
    {
      type = "log", x = 12, y = 17, width = 12, height = 6
      properties = {
        title = "Enhanced Monitoring: OS CPU and memory (RDSOSMetrics)", region = local.rg, view = "timeSeries"
        query = "SOURCE 'RDSOSMetrics' | filter instanceID = '${local.db}' | stats avg(cpuUtilization.total) as os_cpu_pct, avg(memory.free / memory.total * 100) as mem_free_pct by bin(1m)"
      }
    },
  ]

  # ============================== EC2 ======================================
  ec2_dbm  = ["Application", "ec2-branch-monolith", "Component", "postgresql"]
  ec2_atmm = ["Application", "ec2-branch-monolith", "Component", "atm"]
  ec2_widgets = [
    merge(local.text, { y = 0, properties = { markdown = "# EC2 · branch monolith + self-managed PostgreSQL (IaaS)\nInstance `${local.iid}` · systemd: `branch-monolith`, `postgresql`, `branch-healthcheck.timer` · admin via SSM only. Independent of EKS/RDS. Runbook: Drill 3." } }),
    { type = "alarm", x = 0, y = 2, width = 24, height = 3, properties = { title = "EC2 alarms (host, app, database)", alarms = "__ALARMS__" } },
    merge(local.text, { y = 5, height = 1, properties = { markdown = "### Application" } }),
    {
      type = "metric", x = 0, y = 6, width = 12, height = 6
      properties = {
        title = "Availability (timer, 1 = pass): /stock and pg_isready", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [
          [local.ns, "Availability", "Application", "ec2-branch-monolith", "Check", "stock", { label = "/stock" }],
          ["...", "postgres-ready", { label = "pg_isready" }],
        ]
        yAxis = { left = { min = 0, max = 1.05 } }
      }
    },
    {
      type = "metric", x = 12, y = 6, width = 12, height = 6
      properties = {
        title   = "/stock latency (ms)", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [[local.ns, "Latency", "Application", "ec2-branch-monolith", "Check", "stock"]]
      }
    },
    merge(local.text, { y = 12, height = 1, properties = { markdown = "### Self-managed PostgreSQL (published from pg_stat_* every minute)" } }),
    {
      type = "metric", x = 0, y = 13, width = 6, height = 6
      properties = {
        title   = "Connections (count and % of max)", region = local.rg, view = "timeSeries", stat = "Maximum", period = 60
        metrics = [concat([local.ns, "Connections"], local.ec2_dbm), concat([local.ns, "ConnectionsUsedPct"], local.ec2_dbm, [{ yAxis = "right" }])]
      }
    },
    {
      type = "metric", x = 6, y = 13, width = 6, height = 6
      properties = {
        title       = "Longest active query (s)", region = local.rg, view = "timeSeries", stat = "Maximum", period = 60
        metrics     = [concat([local.ns, "LongestActiveQuerySeconds"], local.ec2_dbm)]
        annotations = { horizontal = [{ value = var.alarms.ec2_pg_long_query_seconds, label = "alarm" }] }
      }
    },
    {
      type = "metric", x = 12, y = 13, width = 6, height = 6
      properties = {
        title   = "Buffer cache hit ratio (%)", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [concat([local.ns, "CacheHitRatio"], local.ec2_dbm)]
        yAxis   = { left = { min = min(80, var.alarms.ec2_pg_cache_hit_pct - 5), max = 100 } }
      }
    },
    {
      type = "metric", x = 18, y = 13, width = 6, height = 6
      properties = {
        title   = "Database size (bytes) and deadlocks/min", region = local.rg, view = "timeSeries", period = 60
        metrics = [concat([local.ns, "DatabaseSizeBytes"], local.ec2_dbm, [{ stat = "Maximum" }]), concat([local.ns, "DeadlocksPerMinute"], local.ec2_dbm, [{ stat = "Sum", yAxis = "right" }])]
      }
    },
    merge(local.text, { y = 19, height = 1, properties = { markdown = "### Host (EC2 + CloudWatch Agent)" } }),
    {
      type = "metric", x = 0, y = 20, width = 8, height = 6
      properties = {
        title = "CPU / memory / disk %", region = local.rg, view = "timeSeries", period = 60
        metrics = [
          ["AWS/EC2", "CPUUtilization", "InstanceId", local.iid, { stat = "Average", period = 300 }],
          ["CWAgent", "mem_used_percent", "InstanceId", local.iid, { stat = "Average" }],
          [".", "disk_used_percent", ".", ".", { stat = "Maximum" }],
        ]
      }
    },
    {
      type = "metric", x = 8, y = 20, width = 8, height = 6
      properties = {
        title = "Process count: monolith and postgres (procstat)", region = local.rg, view = "timeSeries", stat = "Minimum", period = 60
        metrics = [[{ expression = "SEARCH('{CWAgent,InstanceId,pattern,pid_finder} MetricName=\"procstat_lookup_pid_count\" InstanceId=\"${local.iid}\"', 'Minimum', 60)", id = "p1", label = "monolith" }],
        [{ expression = "SEARCH('{CWAgent,InstanceId,exe,pid_finder} MetricName=\"procstat_lookup_pid_count\" InstanceId=\"${local.iid}\"', 'Minimum', 60)", id = "p2", label = "postgres" }]]
      }
    },
    {
      type = "metric", x = 16, y = 20, width = 8, height = 6
      properties = {
        title   = "Status checks failed", region = local.rg, view = "timeSeries", stat = "Maximum", period = 60
        metrics = [["AWS/EC2", "StatusCheckFailed_Instance", "InstanceId", local.iid], [".", "StatusCheckFailed_System", ".", "."]]
      }
    },
    {
      type = "log", x = 0, y = 26, width = 24, height = 6
      properties = {
        title = "Monolith app + local PostgreSQL + timer logs (latest)", region = local.rg, view = "table"
        query = "SOURCE '${local.monolith_log_groups.app}' | SOURCE '${local.monolith_log_groups.postgresql}' | SOURCE '${local.monolith_log_groups.healthcheck}' | fields @timestamp, @log, @message | sort @timestamp desc | limit 25"
      }
    },
    merge(local.text, { y = 32, height = 1, properties = { markdown = "### ATMs: cash levels, withdrawals and refills (alarm below ${var.alarms.atm_low_fill_pct}% per cassette)" } }),
    {
      type = "metric", x = 0, y = 33, width = 8, height = 6
      properties = {
        title = "Lowest cassette fill % and ATMs low / out of cash", region = local.rg, view = "timeSeries", period = 60
        metrics = [
          concat([local.ns, "MinCassetteFillPct"], local.ec2_atmm, [{ stat = "Minimum", label = "lowest cassette %" }]),
          concat([local.ns, "AtmsLow"], local.ec2_atmm, [{ stat = "Maximum", label = "ATMs low", yAxis = "right" }]),
          concat([local.ns, "AtmsOutOfCash"], local.ec2_atmm, [{ stat = "Maximum", label = "ATMs out of cash", yAxis = "right" }]),
        ]
        annotations = { horizontal = [{ value = var.alarms.atm_low_fill_pct, label = "low alarm" }] }
      }
    },
    {
      type = "metric", x = 8, y = 33, width = 8, height = 6
      properties = {
        title   = "Cash in all ATMs (INR)", region = local.rg, view = "timeSeries", period = 60
        metrics = [concat([local.ns, "AtmCashTotalInr"], local.ec2_atmm, [{ stat = "Minimum", label = "cash loaded" }])]
      }
    },
    {
      type = "metric", x = 16, y = 33, width = 8, height = 6
      properties = {
        title = "Withdrawals, declines and refills per minute", region = local.rg, view = "timeSeries", stat = "Sum", period = 60
        metrics = [
          concat([local.ns, "AtmWithdrawals"], local.ec2_atmm, [{ label = "withdrawals" }]),
          concat([local.ns, "AtmDeclines"], local.ec2_atmm, [{ label = "declines" }]),
          concat([local.ns, "AtmRefills"], local.ec2_atmm, [{ label = "refills" }]),
        ]
      }
    },
  ]

  # ============================== Overview =================================
  overview_widgets = [
    merge(local.text, { y = 0, properties = { markdown = "# Kestrel Bank · observability overview (${local.rg})\nThree independent scopes: **[EKS microservices](${local.dash_url.eks})** · **[RDS database for EKS](${local.dash_url.rds})** · **[EC2 monolith + self-managed DB](${local.dash_url.ec2})**. Each has its own alarms and SNS topic." } }),
    { type = "alarm", x = 0, y = 2, width = 8, height = 5, properties = { title = "EKS alarms", alarms = module.monitoring_eks.all_alarm_arns } },
    { type = "alarm", x = 8, y = 2, width = 8, height = 5, properties = { title = "RDS alarms", alarms = module.monitoring_rds.all_alarm_arns } },
    { type = "alarm", x = 16, y = 2, width = 8, height = 5, properties = { title = "EC2 alarms", alarms = module.monitoring_ec2.all_alarm_arns } },
    {
      type = "metric", x = 0, y = 7, width = 8, height = 6
      properties = {
        title = "EKS checkout: availability and latency", region = local.rg, view = "timeSeries", period = 60
        metrics = [
          [local.ns, "Availability", "Application", "eks-banking-checkout", "Check", "checkout", { stat = "Average", label = "availability" }],
          [".", "Latency", ".", ".", ".", ".", { stat = "Average", label = "latency ms", yAxis = "right" }],
        ]
      }
    },
    {
      type = "metric", x = 8, y = 7, width = 8, height = 6
      properties = {
        title   = "RDS: DB load and CPU %", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [["AWS/RDS", "DBLoad", "DBInstanceIdentifier", local.db], [".", "CPUUtilization", ".", ".", { yAxis = "right" }]]
      }
    },
    {
      type = "metric", x = 16, y = 7, width = 8, height = 6
      properties = {
        title = "EC2: /stock and pg_isready availability", region = local.rg, view = "timeSeries", stat = "Average", period = 60
        metrics = [
          [local.ns, "Availability", "Application", "ec2-branch-monolith", "Check", "stock", { label = "/stock" }],
          ["...", "postgres-ready", { label = "pg_isready" }],
        ]
      }
    },
  ]

}
