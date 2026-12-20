# EKS Pod Identity: each Kubernetes ServiceAccount gets its own IAM role.
data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

locals {
  app_namespace = "banking"

  # service account => PostgreSQL role it may log in as with IAM auth
  data_services = {
    orders    = "svc_orders"
    customers = "svc_customers"
    catalog   = "svc_catalog"
    inventory = "svc_inventory"
  }
}

# ---- One role per data service: rds-db:connect for exactly one DB user ----
resource "aws_iam_role" "data_service" {
  for_each           = local.data_services
  name               = "${local.name}-pod-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "data_service_connect" {
  for_each = local.data_services
  name     = "rds-iam-connect-${each.value}"
  role     = aws_iam_role.data_service[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ConnectAsOwnDbRoleOnly"
      Effect   = "Allow"
      Action   = "rds-db:connect"
      Resource = "arn:${local.partition}:rds-db:${var.region}:${local.account}:dbuser:${module.rds.resource_id}/${each.value}"
    }]
  })
}

resource "aws_eks_pod_identity_association" "data_service" {
  for_each        = local.data_services
  cluster_name    = module.eks_cluster.cluster_name
  namespace       = local.app_namespace
  service_account = each.key
  role_arn        = aws_iam_role.data_service[each.key].arn
}

# ---- DB bootstrap Job: read the RDS-managed master secret ----
resource "aws_iam_role" "db_bootstrap" {
  name               = "${local.name}-pod-db-bootstrap"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "db_bootstrap" {
  name = "read-rds-master-secret"
  role = aws_iam_role.db_bootstrap.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = module.rds.secret_arn
    }]
  })
}

resource "aws_eks_pod_identity_association" "db_bootstrap" {
  cluster_name    = module.eks_cluster.cluster_name
  namespace       = local.app_namespace
  service_account = "db-bootstrap"
  role_arn        = aws_iam_role.db_bootstrap.arn
}

# ---- Checkout canary CronJob: PutMetricData into one namespace only ----
resource "aws_iam_role" "checkout_canary" {
  name               = "${local.name}-pod-checkout-canary"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "checkout_canary" {
  name = "put-synthetic-metrics"
  role = aws_iam_role.checkout_canary.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "cloudwatch:PutMetricData"
      Resource  = "*"
      Condition = { StringEquals = { "cloudwatch:namespace" = local.metric_ns } }
    }]
  })
}

resource "aws_eks_pod_identity_association" "checkout_canary" {
  cluster_name    = module.eks_cluster.cluster_name
  namespace       = local.app_namespace
  service_account = "checkout-canary"
  role_arn        = aws_iam_role.checkout_canary.arn
}
