# S3 backend template. Copy it over envs/<shape>/backend.tf, put the S3
# settings into envs/<shape>/backend.hcl (see s3.hcl.example) and run:
#
#   make init ENV=<shape> TF_WORKSPACE=<workspace> BACKEND_CONFIG=backend.hcl
#
# Terraform asks to migrate the existing local state to S3. The bucket, key,
# region and locking settings come from -backend-config, never from this file.
terraform {
  backend "s3" {}
}
