# Shape: single x86_64 machine for building the DuckDB engine and the CDC plugin.
#
# Terraform only creates the machines, their gp3 root volumes and the
# security group; MariaDB 13.2.1, the DuckDB engine and the CDC plugin are
# installed by deploy/ afterwards.
#
# Operator-specific values are intentionally absent (no defaults, nothing
# shared between operators). See ../../README.md:
#   ssh_cidrs - addresses allowed to SSH (required, no default)
#   key_name  - existing EC2 key pair (required, no default)
#   ami_id    - optional pin; null resolves the newest Ubuntu 24.04 for arch
# Provide them with TF_VAR_* or a git-ignored local.auto.tfvars next to this
# file, e.g.:
#   ssh_cidrs = ["203.0.113.10/32"]
#   key_name  = "my-key"
#
# There is no dedicated replica or client: the build host only needs CPU and
# room for the checkout and the build tree.
cluster = "htap-cdcbuild"
region  = "us-east-1"
az      = "us-east-1c"
arch    = "amd64"

nodes = {
  build = {
    role              = "build"
    instance_type     = "c7i.8xlarge"
    volume_size       = 300
    volume_iops       = 6000
    volume_throughput = 500
  }
}
