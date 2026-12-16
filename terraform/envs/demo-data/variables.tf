variable "cluster" {
  description = "Name of the dataset store: prefix of the bucket, role and instance profile names and the value of the cluster tag. It must differ from every stand cluster, so stand teardown and sweeps never see it."
  type        = string
  default     = "htap-demo-data"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,31}$", var.cluster)) && !startswith(var.cluster, "twin-y")
    error_message = "cluster must be 3-32 characters of lowercase letters, digits or dashes, start with a letter and not belong to another project (twin-y)."
  }
}

variable "region" {
  description = "AWS region of the bucket; the demo stand must run in the same region (no transfer cost, fast restore)."
  type        = string
  default     = "us-east-1"
}

variable "prefix" {
  description = "Key prefix the node role may read and write."
  type        = string
  default     = "datasets"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.prefix))
    error_message = "prefix must be a plain lower-case name without slashes."
  }
}

variable "allowed_account_ids" {
  description = "AWS account ids the provider may act in; empty means no restriction. demo.sh passes CDC_BENCH_AWS_ACCOUNT here."
  type        = list(string)
  default     = []
}
