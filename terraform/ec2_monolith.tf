data "aws_ssm_parameter" "al2023" {
  name = var.monolith.ami_ssm_parameter
}

# ---- Artifacts bucket: the instance pulls the monolith code from here at boot ----
resource "random_id" "suffix" {
  byte_length = 3
}

resource "aws_s3_bucket" "artifacts" {
  bucket        = "${local.name}-artifacts-${local.account}-${random_id.suffix.hex}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket                  = aws_s3_bucket.artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

locals {
  monolith_src = "${path.module}/../apps/monolith"
  monolith_files = [
    "branch_monolith.py",
    "seed.sql",
    "branch-healthcheck.sh",
    "chaos_ec2.py",
    "amazon-cloudwatch-agent.json",
    "static/index.html",
    "systemd/branch-monolith.service",
    "systemd/branch-healthcheck.service",
    "systemd/branch-healthcheck.timer",
  ]

  monolith_log_groups = {
    app         = "/${local.name}/ec2/branch-monolith/app"
    postgresql  = "/${local.name}/ec2/branch-monolith/postgresql"
    healthcheck = "/${local.name}/ec2/branch-monolith/healthcheck"
  }
}

resource "aws_s3_object" "monolith" {
  for_each = toset(local.monolith_files)
  bucket   = aws_s3_bucket.artifacts.id
  key      = "monolith/${each.value}"
  source   = "${local.monolith_src}/${each.value}"
  etag     = filemd5("${local.monolith_src}/${each.value}")
}

# ---- IAM: SSM Session Manager, CloudWatch Agent, metrics, artifact read ----
module "monolith_role" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/iam-role?ref=v1.3.0"

  name        = "${local.name}-ec2-monolith"
  description = "Branch monolith: SSM Session Manager and CloudWatch Agent"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ec2.amazonaws.com" } }]
  })
  policy_arns = [
    "${local.policy_arn}/AmazonSSMManagedInstanceCore",
    "${local.policy_arn}/CloudWatchAgentServerPolicy",
  ]
}

resource "aws_iam_role_policy" "monolith_inline" {
  name = "artifacts-and-synthetic-metrics"
  role = module.monolith_role.role_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = "${aws_s3_bucket.artifacts.arn}/monolith/*" },
      { Effect = "Allow", Action = ["s3:ListBucket"], Resource = aws_s3_bucket.artifacts.arn },
      {
        Effect    = "Allow"
        Action    = "cloudwatch:PutMetricData"
        Resource  = "*"
        Condition = { StringEquals = { "cloudwatch:namespace" = local.metric_ns } }
      },
    ]
  })
}

module "monolith_profile" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/iam-instance-profile?ref=v1.3.0"

  name      = "${local.name}-ec2-monolith"
  role_name = module.monolith_role.role_name
}

# No inbound rules at all: administration is through SSM Session Manager only.
module "monolith_sg" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/security-group-custom?ref=v1.3.0"

  name        = "${local.name}-ec2-monolith"
  description = "No inbound. Administration via SSM Session Manager only."
  vpc_id      = module.vpc.vpc_id
  ingress     = {}
}

module "monolith" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/ec2?ref=v1.3.0"

  name                        = "${local.name}-branch-monolith"
  ami                         = data.aws_ssm_parameter.al2023.value
  instance_type               = var.monolith.instance_type
  subnet_id                   = module.private_subnets.subnet_ids[0]
  vpc_security_group_ids      = [module.monolith_sg.security_group_id]
  associate_public_ip_address = false
  iam_instance_profile        = module.monolith_profile.name
  volume_size                 = var.monolith.volume_size
  metadata_hop_limit          = 1 # also turns on IMDSv2-only

  # user_data runs at first boot only. After changing apps/monolith, push the new
  # files with scripts/01-deploy-infra.sh, then load them with scripts/06-refresh-monolith.sh
  # (no instance restart). To rebuild from scratch instead:
  #   terraform apply -replace='module.monolith.aws_instance.this'
  user_data = templatefile("${path.module}/templates/ec2_user_data.sh.tftpl", {
    region           = var.region
    bucket           = aws_s3_bucket.artifacts.id
    metric_namespace = local.metric_ns
    log_group_app    = local.monolith_log_groups.app
    log_group_pg     = local.monolith_log_groups.postgresql
    log_group_hc     = local.monolith_log_groups.healthcheck
  })

  depends_on = [aws_s3_object.monolith, module.logging_ec2, aws_iam_role_policy.monolith_inline, module.private_route_table]
}
