variable "cluster" {
  description = "Cluster name. Used as the resource name prefix and as the cluster tag; must be unique in the AWS account and region while the stand exists."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,31}$", var.cluster))
    error_message = "cluster must be 3-32 characters of lowercase letters, digits or dashes and must start with a letter (e.g. htap-cdc4)."
  }
}

variable "region" {
  description = "AWS region for every resource."
  type        = string
  default     = "us-east-1"
}

variable "az" {
  description = "Availability zone for every node and extra volume. It needs a subnet in the selected VPC."
  type        = string
  default     = "us-east-1a"
}

variable "arch" {
  description = "CPU architecture of the nodes: amd64 (x86_64) or arm64. Selects the default Ubuntu 24.04 AMI."
  type        = string
  default     = "amd64"

  validation {
    condition     = contains(["amd64", "x86_64", "arm64"], var.arch)
    error_message = "arch must be one of: amd64, x86_64, arm64."
  }
}

variable "ssh_cidrs" {
  description = "CIDR blocks allowed to reach SSH (tcp/22). Required, no default; 0.0.0.0/0 is rejected. Example: [\"203.0.113.10/32\"]."
  type        = list(string)

  validation {
    condition     = length(var.ssh_cidrs) > 0
    error_message = "ssh_cidrs must contain at least one CIDR block."
  }

  validation {
    condition     = alltrue([for cidr in var.ssh_cidrs : can(cidrhost(cidr, 0)) && !can(regex(":", cidr))])
    error_message = "Every ssh_cidrs entry must be a valid IPv4 CIDR block (e.g. 203.0.113.10/32)."
  }

  validation {
    condition     = alltrue([for cidr in var.ssh_cidrs : cidr != "0.0.0.0/0"])
    error_message = "ssh_cidrs must not contain 0.0.0.0/0: SSH is restricted to the operator addresses."
  }
}

variable "key_name" {
  description = "EC2 key pair installed on every node. Required; must already exist in the region."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]{1,255}$", var.key_name))
    error_message = "key_name must be an existing EC2 key pair name (letters, digits, dot, underscore or dash)."
  }
}

variable "ami_id" {
  description = "AMI id for every node. Null (default) resolves the newest Canonical Ubuntu 24.04 LTS (noble) image for var.arch and var.region at plan time; set an explicit ami-... to pin a run."
  type        = string
  default     = null

  validation {
    condition     = var.ami_id == null || can(regex("^ami-[0-9a-f]{8,17}$", var.ami_id))
    error_message = "ami_id must be null or look like ami-0123456789abcdef0."
  }
}

variable "nodes" {
  description = "Cluster machines keyed by a short node name. role becomes the Ansible group and must be unique."
  type = map(object({
    role              = string
    instance_type     = string
    volume_size       = number
    volume_iops       = number
    volume_throughput = number
  }))
}

variable "extra_volumes" {
  description = "Additional gp3 volumes keyed by the node they attach to."
  type = map(object({
    size        = number
    iops        = number
    throughput  = number
    device_name = optional(string, "/dev/sdf")
  }))
  default = {}
}

variable "vpc_id" {
  description = "VPC to launch into. Defaults to the account default VPC."
  type        = string
  default     = null
}

variable "subnet_id" {
  description = "Subnet to launch into. Defaults to the first subnet of var.az in the selected VPC."
  type        = string
  default     = null
}

variable "associate_public_ip" {
  description = "Assign a public IP to every node. Bench nodes are reached over SSH from the operator host, so this is on by default."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Extra tags merged into every resource (in addition to project, cluster, workspace and role)."
  type        = map(string)
  default     = {}
}

variable "ansible_user" {
  description = "SSH user written into the generated Ansible inventory. Canonical Ubuntu AMIs use ubuntu."
  type        = string
  default     = "ubuntu"
}

variable "ansible_ssh_private_key_file" {
  description = "Optional path to the SSH private key written into the generated Ansible inventory. Leave null to use the Ansible defaults; the key itself must never be committed."
  type        = string
  default     = null
}

variable "enable_proxy" {
  description = "Create the dedicated ProxySQL node (role proxy). Off by default: the source placement of ProxySQL needs no extra machine."
  type        = bool
  default     = false
}

variable "proxy_instance_type" {
  description = "Instance type of the dedicated ProxySQL node; used only when enable_proxy is true."
  type        = string
  default     = "m7g.xlarge"
}

variable "instance_type_overrides" {
  description = "Instance type per node key that replaces the shape default (saturation resize). Written by stand.sh resize."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for key in keys(var.instance_type_overrides) : contains(concat(keys(var.nodes), ["prx"]), key)])
    error_message = "instance_type_overrides may only name nodes of the shape (or prx)."
  }
}

variable "allowed_account_ids" {
  description = "AWS account ids the provider may act in; empty means no restriction. stand.sh passes CDC_BENCH_AWS_ACCOUNT here."
  type        = list(string)
  default     = []
}

variable "max_lifetime_minutes" {
  description = "Each node powers itself off, and so terminates, this many minutes after first boot; 0 disables the timer."
  type        = number
  default     = 0

  validation {
    condition     = var.max_lifetime_minutes >= 0
    error_message = "max_lifetime_minutes must not be negative."
  }
}

variable "grafana_cidrs" {
  description = "IPv4 CIDR blocks that may open Grafana on the client node directly. Empty (default) opens nothing: Grafana is then reached through the SSH tunnel only. 0.0.0.0/0 is rejected."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.grafana_cidrs : can(cidrhost(cidr, 0)) && !can(regex(":", cidr))])
    error_message = "Every grafana_cidrs entry must be a valid IPv4 CIDR block (e.g. 203.0.113.10/32)."
  }

  validation {
    condition     = alltrue([for cidr in var.grafana_cidrs : tonumber(split("/", cidr)[1]) >= 8])
    error_message = "grafana_cidrs must not contain blocks wider than /8: Grafana is opened only to named addresses."
  }
}

variable "grafana_port" {
  description = "TCP port of Grafana on the client node (grafana_http_port of the Ansible role)."
  type        = number
  default     = 3000
}

variable "iam_instance_profile" {
  description = "Instance profile that lets the nodes read and write the saved dataset (output instance_profile of envs/demo-data)."
  type        = string
  default     = null
}
