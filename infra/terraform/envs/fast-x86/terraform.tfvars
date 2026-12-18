# Shape: fast x86_64 stand (AWS plan stand S3), gp3 16000 IOPS / 1000 MB/s source and replica.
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
# Ported from cdc-limits2-r7a.tfvars, the shape used in the AWS plan, step 3.
# The older cdc-limits2.tfvars (r7i replica) and the saturation resizes
# (cdc-limits2-big, cdc-limits2-r7a4x) are kept in ../archive/.
cluster = "htap-cdc2"
region  = "us-east-1"
az      = "us-east-1c"
arch    = "amd64"

nodes = {
  src = {
    role              = "source"
    instance_type     = "m7i.8xlarge"
    volume_size       = 500
    volume_iops       = 16000
    volume_throughput = 1000
  }
  rep = {
    role              = "replica"
    instance_type     = "r7a.2xlarge"
    volume_size       = 200
    volume_iops       = 16000
    volume_throughput = 1000
  }
  cli = {
    role              = "client"
    instance_type     = "m7i.4xlarge"
    volume_size       = 100
    volume_iops       = 3000
    volume_throughput = 125
  }
}
