# Default backend: a state file sitting next to this environment directory,
# relative to it (no absolute paths from other machines). Workspaces are kept
# in terraform.tfstate.d/<workspace>/terraform.tfstate.
#
# To move a stand to S3, replace this file and init with the S3 settings:
#   cp ../../backends/s3.backend.tf backend.tf
#   cp ../../backends/s3.hcl.example backend.hcl   # then fill bucket/key
#   make init ENV=<shape> TF_WORKSPACE=<workspace> BACKEND_CONFIG=backend.hcl
terraform {
  backend "local" {
    path = "terraform.tfstate"
  }
}
