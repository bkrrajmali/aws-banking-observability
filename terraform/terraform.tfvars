# =============================================================================
# Kestrel Bank observability lab: every setting in one place.
# Values shown are the defaults. Change what you need; delete a line to fall
# back to the default in variables.tf.
#
# MUST CHANGE before the first apply:
#   observability.alarm_email   -> your email (confirm 3 SNS emails afterwards)
#   eks.public_access_cidrs     -> your public IP: curl -s https://checkip.amazonaws.com
# =============================================================================

# ------------------------------- General -------------------------------------
region      = "ap-south-1"  # Mumbai
project     = "banking-obs" # prefix for every resource, alarm, dashboard, log group
environment = "sandbox"

tags = {
  Owner = "your-name"
  # CostCenter = "training"
}

# ------------------------------- Network -------------------------------------
network = {
  vpc_cidr             = "10.42.0.0/16"
  az_count             = 2
  public_subnet_cidrs  = ["10.42.0.0/24", "10.42.1.0/24"]   # NAT gateway only
  private_subnet_cidrs = ["10.42.16.0/20", "10.42.32.0/20"] # EKS, RDS, EC2
}

# --------------------------------- EKS ---------------------------------------
eks = {
  kubernetes_version      = "1.33" # check: aws eks describe-cluster-versions
  endpoint_public_access  = true
  endpoint_private_access = true
  public_access_cidrs     = ["0.0.0.0/0"]    # CHANGE to ["<your-ip>/32"]
  control_plane_logs      = ["api", "audit"] # also: authenticator, controllerManager, scheduler

  node_instance_types = ["t3.large"]
  node_ami_type       = "AL2023_x86_64_STANDARD"
  node_disk_size      = 20
  node_min_size       = 2
  node_desired_size   = 2
  node_max_size       = 3

  # Pin add-on versions; anything not listed gets the latest for the cluster version.
  addon_versions = {
    # "vpc-cni"                         = "v1.19.2-eksbuild.1"
    # "amazon-cloudwatch-observability" = "v3.0.0-eksbuild.1"
  }

  # null = add-on defaults (enhanced Container Insights + Application Signals on)
  cloudwatch_addon_configuration = null
}

# --------------------------------- RDS ---------------------------------------
rds = {
  instance_class          = "db.t4g.medium" # supports Performance Insights / Database Insights
  engine_version          = "16"            # major only: AWS picks the minor
  db_name                 = "bankdb"
  username                = "bankadmin"
  allocated_storage       = 20 # GiB
  max_allocated_storage   = 50 # GiB, storage autoscaling ceiling
  multi_az                = false
  backup_retention_period = 1
  skip_final_snapshot     = true  # lab only: data is deleted on destroy
  deletion_protection     = false # lab only
  secret_recovery_days    = 0     # 0 lets you destroy and recreate the lab at once

  # Monitoring and access
  iam_database_authentication = true                      # services log in with IAM tokens, no passwords
  monitoring_interval         = 60                        # Enhanced Monitoring seconds: 0, 1, 5, 10, 15, 30, 60
  performance_insights        = true                      # needed for Database Insights and DBLoad
  performance_insights_days   = 7                         # 7 = free tier (advanced mode forces 465)
  database_insights_mode      = "standard"                # or "advanced" (extra cost)
  log_exports                 = ["postgresql", "upgrade"] # sent to CloudWatch Logs

  # PostgreSQL parameters (a parameter group is created from these)
  parameters = {
    log_min_duration_statement = "1000" # ms: slow-query log (Drill 2 shows up here)
    log_connections            = "1"
    log_disconnections         = "1"
    log_lock_waits             = "1"
    track_io_timing            = "1"
    "rds.force_ssl"            = "1"
  }
}

# ---------------------------- EC2 monolith -----------------------------------
monolith = {
  instance_type     = "t3.small"
  volume_size       = 20 # GiB
  ami_ssm_parameter = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# --------------------------------- ECR ---------------------------------------
ecr = {
  keep_last_images     = 10
  scan_on_push         = true
  image_tag_mutability = "MUTABLE"
  force_delete         = true # lab only: lets destroy remove pushed images
}

# ---------------------------- Observability ----------------------------------
observability = {
  alarm_email        = "" # CHANGE: e.g. "you@example.com" (empty = no email subscriptions)
  log_retention_days = 7  # all lab log groups
  metric_namespace   = "BankingObs/Synthetics"

  # X-Ray sampling
  xray_checkout_reservoir  = 1    # traced requests/second for GET /checkout
  xray_checkout_fixed_rate = 0.1  # plus 10% of the rest
  xray_default_fixed_rate  = 0.05 # 5% of everything else
}

# --------------------------- Alarm thresholds --------------------------------
alarms = {
  # EKS
  checkout_latency_ms = 2000 # must stay < 2500 so Drill 2 fires
  eks_node_cpu_pct    = 80

  # EC2 host
  ec2_cpu_pct    = 80
  ec2_memory_pct = 85
  ec2_disk_pct   = 80

  # EC2 self-managed PostgreSQL
  ec2_pg_connections_pct    = 80
  ec2_pg_long_query_seconds = 30
  ec2_pg_cache_hit_pct      = 90

  # RDS
  rds_cpu_pct             = 80
  rds_connections         = 100
  rds_free_storage_gib    = 2
  rds_read_latency_ms     = 20
  rds_write_latency_ms    = 20
  rds_freeable_memory_mib = 256
  rds_disk_queue_depth    = 10
  rds_db_load             = 2 # = vCPUs of the instance class
}
