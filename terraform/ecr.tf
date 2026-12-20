# One image holds all five services plus the two Jobs; APP_SERVICE selects the role.
module "ecr" {
  source = "git::https://github.com/bkrrajmali/aws-terraform-modules.git//modules/ecr?ref=v1.3.0"

  name                 = "${local.name}/bankapp"
  image_tag_mutability = var.ecr.image_tag_mutability
  scan_on_push         = var.ecr.scan_on_push
  force_delete         = var.ecr.force_delete
  keep_last_images     = var.ecr.keep_last_images
}
