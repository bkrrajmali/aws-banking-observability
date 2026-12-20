module "rds" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/rds?ref=v1.3.0"

  name           = local.rds_id
  db_name        = var.rds.db_name
  username       = var.rds.username
  engine_version = var.rds.engine_version
  instance_class = var.rds.instance_class

  allocated_storage     = var.rds.allocated_storage
  max_allocated_storage = var.rds.max_allocated_storage

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.private_subnets.subnet_ids
  # Managed node groups without a launch template use the cluster security group,
  # so pods (VPC CNI) reach PostgreSQL through it.
  allowed_security_group_id = module.eks_cluster.cluster_security_group_id
  publicly_accessible       = false

  multi_az                = var.rds.multi_az
  backup_retention_period = var.rds.backup_retention_period
  skip_final_snapshot     = var.rds.skip_final_snapshot
  deletion_protection     = var.rds.deletion_protection
  secret_recovery_days    = var.rds.secret_recovery_days

  # Monitoring and access (settings added to the module in v1.3.0)
  iam_database_authentication_enabled   = var.rds.iam_database_authentication
  monitoring_interval                   = var.rds.monitoring_interval
  performance_insights_enabled          = var.rds.performance_insights
  performance_insights_retention_period = var.rds.database_insights_mode == "advanced" ? 465 : var.rds.performance_insights_days
  database_insights_mode                = var.rds.database_insights_mode
  enabled_cloudwatch_logs_exports       = var.rds.log_exports
  parameters                            = { for k, v in var.rds.parameters : k => { value = v } }

  depends_on = [module.logging_rds] # exported log groups exist first, with retention
}
