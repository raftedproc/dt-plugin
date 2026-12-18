# Shape: single x86_64 machine for drain.py and single-host experiments (AWS plan stand S1).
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
# 32 vCPU on a slow gp3 volume (3000 IOPS / 125 MB/s): the same disk profile as
# the article hardware, but enough cores to run source and replica together.
cluster = "htap-as1"
region  = "us-east-1"
az      = "us-east-1c"
arch    = "amd64"

nodes = {
  bench = {
    role              = "bench"
    instance_type     = "m7i.8xlarge"
    volume_size       = 200
    volume_iops       = 3000
    volume_throughput = 125
  }
}
