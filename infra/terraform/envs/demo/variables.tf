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
  description = "Availability zone for every node and extra volume. Its default subnet in the selected VPC is used unless subnet_id is given."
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
  description = "CIDR blocks allowed to reach SSH (tcp/22). Required, no default; blocks wider than /16 (0.0.0.0/0 included) are rejected. Example: [\"203.0.113.10/32\"]."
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
    condition     = alltrue([for cidr in var.ssh_cidrs : try(tonumber(split("/", cidr)[1]) >= 16, false)])
    error_message = "ssh_cidrs must not contain blocks wider than /16 (0.0.0.0/0 or parts of it such as 0.0.0.0/1): SSH is restricted to the operator addresses."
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

  validation {
    condition     = alltrue([for node in values(var.nodes) : (var.arch == "arm64") == can(regex("^(a1|[a-z]+[0-9]+g[a-z0-9-]*)[.]", node.instance_type))])
    error_message = "Every nodes instance_type must match arch: arm64 needs a Graviton family (a 'g' right after the generation digit: m7g, c7gn, r8gd, t4g) and amd64 must not use one."
  }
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
  description = "VPC to launch into. Defaults to the account default VPC. Only the default VPC has default subnets, so give subnet_id together with another VPC."
  type        = string
  default     = null
}

variable "subnet_id" {
  description = "Subnet to launch into. Defaults to the default subnet of var.az (default-for-az) in the selected VPC. It is fixed when a node is created: a later change does not move existing nodes."
  type        = string
  default     = null
}

variable "associate_public_ip" {
  description = "Assign a public IP to every node. Bench nodes are reached over SSH from the operator host, so this is on by default."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Extra tags merged into every resource (in addition to project, cluster, workspace and role). The fixed tags win over a tag of the same name, and the cluster tag cannot be set here: teardown and the leftovers check find the stand by it."
  type        = map(string)
  default     = {}

  validation {
    condition     = !contains(keys(var.tags), "cluster")
    error_message = "tags must not contain the cluster key: the cluster tag always carries var.cluster."
  }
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

  validation {
    condition     = !var.enable_proxy || (var.arch == "arm64") == can(regex("^(a1|[a-z]+[0-9]+g[a-z0-9-]*)[.]", var.proxy_instance_type))
    error_message = "proxy_instance_type must match arch: arm64 needs a Graviton family (m7g, c7gn, r8gd, t4g) and amd64 must not use one."
  }
}

variable "instance_type_overrides" {
  description = "Instance type per node key that replaces the shape default (saturation resize). Written by stand.sh resize."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for key in keys(var.instance_type_overrides) : contains(concat(keys(var.nodes), ["prx"]), key)])
    error_message = "instance_type_overrides may only name nodes of the shape (or prx)."
  }

  validation {
    condition     = alltrue([for type in values(var.instance_type_overrides) : (var.arch == "arm64") == can(regex("^(a1|[a-z]+[0-9]+g[a-z0-9-]*)[.]", type))])
    error_message = "Every instance_type_overrides type must match arch: arm64 needs a Graviton family (a 'g' right after the generation digit: m7g, c7gn, r8gd, t4g) and amd64 must not use one. AWS rejects the other architecture only after the node is stopped."
  }
}

variable "volume_overrides" {
  description = "gp3 IOPS and throughput per node key that replace the shape default. Written by stand.sh up --volume."
  type = map(object({
    volume_iops       = number
    volume_throughput = number
  }))
  default = {}

  validation {
    condition     = alltrue([for key in keys(var.volume_overrides) : contains(concat(keys(var.nodes), ["prx"]), key)])
    error_message = "volume_overrides may only name nodes of the shape (or prx)."
  }

  validation {
    condition = alltrue([
      for volume in values(var.volume_overrides) :
      volume.volume_iops >= 3000 && volume.volume_iops <= 16000 &&
      volume.volume_throughput >= 125 && volume.volume_throughput <= 1000
    ])
    error_message = "volume_overrides need volume_iops 3000-16000 and volume_throughput 125-1000 MB/s (gp3)."
  }

  validation {
    condition = alltrue(concat(
      [for volume in values(var.volume_overrides) : volume.volume_throughput <= volume.volume_iops / 4],
      [for key, node in var.nodes : try(var.volume_overrides[key].volume_iops, 3000) <= max(3000, node.volume_size * 500)],
    ))
    error_message = "volume_overrides allow at most 0.25 MB/s of volume_throughput per IOPS (3000 IOPS carry up to 750 MB/s, 1000 MB/s needs 4000 IOPS) and at most 500 IOPS per GiB of the node's volume_size."
  }
}

variable "allowed_account_ids" {
  description = "AWS account ids the provider may act in; empty means no restriction. stand.sh passes CDC_BENCH_AWS_ACCOUNT here."
  type        = list(string)
  default     = []
}

variable "max_lifetime_minutes" {
  description = "Each node powers itself off, and so terminates, this many minutes after first boot; 0 disables the timer. The default covers a plan made without stand.sh; stand.sh up passes its own value (CDC_BENCH_MAX_HOURS plus two hours)."
  type        = number
  default     = 840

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
