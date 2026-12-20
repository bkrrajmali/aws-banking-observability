output "region" { value = var.region }
output "cluster_name" { value = module.eks_cluster.cluster_name }
output "ecr_repository_url" { value = module.ecr.repository_url }
output "rds_endpoint" { value = module.rds.host }
output "rds_identifier" { value = module.rds.identifier }
output "rds_resource_id" { value = module.rds.resource_id }
output "rds_db_name" { value = var.rds.db_name }
output "rds_master_secret_arn" { value = module.rds.secret_arn }
output "monolith_instance_id" { value = module.monolith.instance_id }
output "sns_topic_arns" {
  value = { eks = module.monitoring_eks.sns_topic_arn, ec2 = module.monitoring_ec2.sns_topic_arn, rds = module.monitoring_rds.sns_topic_arn }
}
output "metric_namespace" { value = local.metric_ns }
output "alarm_prefix" { value = var.project }
output "dashboard_urls" { value = local.dash_url }
output "dashboard_url" { value = local.dash_url.overview }
output "artifacts_bucket" { value = aws_s3_bucket.artifacts.id }
