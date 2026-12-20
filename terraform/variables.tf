# Every setting of this lab lives here and is set in terraform.tfvars.
# Each block below is one section of terraform.tfvars; any key you leave out
# keeps the default shown here.

# =============================== General ===================================
variable "region" {
  description = "AWS region for everything."
  type        = string
  default     = "ap-south-1"
}

variable "project" {
  description = "Name prefix for every resource, alarm, dashboard and log group."
  type        = string
  default     = "banking-obs"
}

variable "environment" {
  description = "Value of the Environment tag."
  type        = string
  default     = "sandbox"
}

variable "tags" {
  description = "Extra tags added to every resource (e.g. Owner, CostCenter)."
  type        = map(string)
  default     = {}
}

# =============================== Network ===================================
variable "network" {
  description = "VPC, subnets and NAT. One NAT gateway serves all private subnets (sandbox cost)."
  type = object({
    vpc_cidr             = optional(string, "10.42.0.0/16")
    az_count             = optional(number, 2)
    public_subnet_cidrs  = optional(list(string), ["10.42.0.0/24", "10.42.1.0/24"])
    private_subnet_cidrs = optional(list(string), ["10.42.16.0/20", "10.42.32.0/20"])
    # AZ IDs to skip. Defaults are zones where EKS can't run its control plane.
    exclude_zone_ids = optional(list(string), ["use1-az3", "usw1-az2", "cac1-az3"])
  })
  default = {}

  validation {
    condition     = length(var.network.public_subnet_cidrs) == var.network.az_count && length(var.network.private_subnet_cidrs) == var.network.az_count
    error_message = "Give exactly az_count public and az_count private subnet CIDRs."
  }
}

# ================================= EKS =====================================
variable "eks" {
  description = "EKS cluster, node group and add-ons."
  type = object({
    kubernetes_version      = optional(string, "1.33")
    endpoint_public_access  = optional(bool, true)
    endpoint_private_access = optional(bool, true)
    public_access_cidrs     = optional(list(string), ["0.0.0.0/0"])
    control_plane_logs      = optional(list(string), ["api", "audit"])

    node_instance_types = optional(list(string), ["t3.large"])
    node_ami_type       = optional(string, "AL2023_x86_64_STANDARD")
    node_disk_size      = optional(number, 20)
    node_min_size       = optional(number, 2)
    node_desired_size   = optional(number, 2)
    node_max_size       = optional(number, 3)

    # Pin add-on versions, e.g. { coredns = "v1.11.4-eksbuild.2" }. Unlisted = latest for the cluster version.
    addon_versions = optional(map(string), {})
    # Configuration JSON for the CloudWatch Observability add-on. null = add-on defaults
    # (enhanced Container Insights + Application Signals on).
    cloudwatch_addon_configuration = optional(string, null)
  })
  default = {}
}

# ================================= RDS =====================================
variable "rds" {
  description = "Managed PostgreSQL used by the EKS services, and its monitoring."
  type = object({
    instance_class          = optional(string, "db.t4g.medium")
    engine_version          = optional(string, "16")
    db_name                 = optional(string, "bankdb")
    username                = optional(string, "bankadmin")
    allocated_storage       = optional(number, 20)
    max_allocated_storage   = optional(number, 50)
    multi_az                = optional(bool, false)
    backup_retention_period = optional(number, 1)
    skip_final_snapshot     = optional(bool, true)
    deletion_protection     = optional(bool, false)
    secret_recovery_days    = optional(number, 0) # 0 lets you destroy and recreate the lab at once

    iam_database_authentication = optional(bool, true)
    monitoring_interval         = optional(number, 60)
    performance_insights        = optional(bool, true)
    performance_insights_days   = optional(number, 7)
    database_insights_mode      = optional(string, "standard")
    log_exports                 = optional(list(string), ["postgresql", "upgrade"])

    parameters = optional(map(string), {
      log_min_duration_statement = "1000"
      log_connections            = "1"
      log_disconnections         = "1"
      log_lock_waits             = "1"
      track_io_timing            = "1"
      "rds.force_ssl"            = "1"
    })
  })
  default = {}

  validation {
    condition     = contains(["standard", "advanced"], var.rds.database_insights_mode)
    error_message = "rds.database_insights_mode must be standard or advanced."
  }
}

# ============================ EC2 monolith =================================
variable "monolith" {
  description = "The EC2 branch monolith with its own PostgreSQL."
  type = object({
    instance_type     = optional(string, "t3.small")
    volume_size       = optional(number, 20)
    ami_ssm_parameter = optional(string, "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64")
  })
  default = {}
}

# ================================= ECR =====================================
variable "ecr" {
  description = "Container registry for the bankapp image."
  type = object({
    keep_last_images     = optional(number, 10)
    scan_on_push         = optional(bool, true)
    image_tag_mutability = optional(string, "MUTABLE")
    force_delete         = optional(bool, true)
  })
  default = {}
}

# ============================ Observability ================================
variable "observability" {
  description = "Notifications, log retention, custom metrics and trace sampling."
  type = object({
    alarm_email        = optional(string, "")
    runbook_base_url   = optional(string, "https://github.com/bkrrajmali/aws-banking-observability/blob/main/docs/runbooks")
    log_retention_days = optional(number, 7)
    metric_namespace   = optional(string, "BankingObs/Synthetics")

    xray_checkout_reservoir  = optional(number, 1)    # traced requests/second for GET /checkout
    xray_checkout_fixed_rate = optional(number, 0.1)  # plus this share of the rest
    xray_default_fixed_rate  = optional(number, 0.05) # everything else
  })
  default = {}
}

# =========================== Alarm thresholds ==============================
variable "alarms" {
  description = "Thresholds for every alarm. Drill 2 adds 2.5 s, so checkout_latency_ms must stay below 2500 for it to fire."
  type = object({
    # EKS
    checkout_latency_ms = optional(number, 2000)
    eks_node_cpu_pct    = optional(number, 80)
    # EC2 host
    ec2_cpu_pct    = optional(number, 80)
    ec2_memory_pct = optional(number, 85)
    ec2_disk_pct   = optional(number, 80)
    # EC2 self-managed PostgreSQL
    ec2_pg_connections_pct    = optional(number, 80)
    ec2_pg_long_query_seconds = optional(number, 30)
    ec2_pg_cache_hit_pct      = optional(number, 90)
    # EC2 ATMs (cash simulation)
    atm_low_fill_pct     = optional(number, 20) # alarm when any cassette drops below this %
    atm_declines_per_min = optional(number, 5)  # alarm when ATMs decline more withdrawals than this
    # RDS
    rds_cpu_pct             = optional(number, 80)
    rds_connections         = optional(number, 100)
    rds_free_storage_gib    = optional(number, 2)
    rds_read_latency_ms     = optional(number, 20)
    rds_write_latency_ms    = optional(number, 20)
    rds_freeable_memory_mib = optional(number, 256)
    rds_disk_queue_depth    = optional(number, 10)
    rds_db_load             = optional(number, 2) # average active sessions; set to the instance's vCPU count
  })
  default = {}

  validation {
    condition     = var.alarms.checkout_latency_ms < 2500
    error_message = "alarms.checkout_latency_ms must be below 2500 or Drill 2 cannot trigger the latency alarm."
  }
}
