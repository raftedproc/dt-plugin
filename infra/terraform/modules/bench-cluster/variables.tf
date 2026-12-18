variable "cluster" {
  description = "Cluster name. Used as the prefix of every resource name and as the cluster tag."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,31}$", var.cluster))
    error_message = "cluster must be 3-32 characters of lowercase letters, digits or dashes and must start with a letter (e.g. htap-cdc4)."
  }
}

variable "az" {
  description = "Availability zone for every node and extra volume. Its default subnet in the selected VPC is used unless subnet_id is given."
  type        = string
  default     = "us-east-1a"
}

variable "ami_id" {
  description = "AMI id for every node. The root environment resolves it (explicit pin or the newest Ubuntu 24.04 image); the module always requires a concrete id."
  type        = string

  validation {
    condition     = can(regex("^ami-[0-9a-f]{8,17}$", var.ami_id))
    error_message = "ami_id must look like ami-0123456789abcdef0."
  }
}

variable "key_name" {
  description = "EC2 key pair installed on every node. There is no default: the operator must name their own key."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]{1,255}$", var.key_name))
    error_message = "key_name must be an existing EC2 key pair name (letters, digits, dot, underscore or dash)."
  }
}

variable "ssh_cidrs" {
  description = "CIDR blocks allowed to reach SSH (tcp/22). Required and without a default: no rule is created unless the operator names their addresses, and blocks wider than /16 (0.0.0.0/0 included) are rejected."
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

variable "nodes" {
  description = "Cluster machines keyed by a short node name. role is the Ansible group (source, replica, client, build, bench) and must be unique because the module also outputs per-role maps."
  type = map(object({
    role              = string
    instance_type     = string
    volume_size       = number
    volume_iops       = number
    volume_throughput = number
  }))

  validation {
    condition     = length(var.nodes) > 0
    error_message = "nodes must contain at least one node."
  }

  validation {
    condition     = length(distinct([for node in values(var.nodes) : node.role])) == length(var.nodes)
    error_message = "Every node role must be unique: the per-role outputs and the Ansible groups are keyed by role."
  }

  validation {
    condition     = alltrue([for node in values(var.nodes) : can(regex("^[a-z][a-z0-9-]{1,15}$", node.role))])
    error_message = "node role must be 2-16 characters of lowercase letters, digits or dashes and must start with a letter."
  }

  validation {
    condition     = alltrue([for node in values(var.nodes) : length(node.instance_type) > 0])
    error_message = "Every node needs an instance_type."
  }

  validation {
    condition = alltrue([
      for node in values(var.nodes) :
      node.volume_size >= 1 && node.volume_size <= 16384 &&
      node.volume_iops >= 3000 && node.volume_iops <= 16000 &&
      node.volume_throughput >= 125 && node.volume_throughput <= 1000
    ])
    error_message = "gp3 root volumes need volume_size 1-16384 GiB, volume_iops 3000-16000 and volume_throughput 125-1000 MB/s."
  }

  validation {
    condition = alltrue([
      for node in values(var.nodes) :
      node.volume_throughput <= node.volume_iops / 4 &&
      node.volume_iops <= max(3000, node.volume_size * 500)
    ])
    error_message = "gp3 root volumes allow at most 0.25 MB/s of volume_throughput per IOPS (3000 IOPS carry up to 750 MB/s, 1000 MB/s needs 4000 IOPS) and at most 500 IOPS per GiB of volume_size (3000 IOPS at any size)."
  }
}

variable "extra_volumes" {
  description = "Additional gp3 volumes keyed by the node they attach to (one extra volume per node)."
  type = map(object({
    size        = number
    iops        = number
    throughput  = number
    device_name = optional(string, "/dev/sdf")
  }))
  default = {}

  validation {
    condition     = alltrue([for key in keys(var.extra_volumes) : contains(keys(var.nodes), key)])
    error_message = "Every extra_volumes key must be an existing key of var.nodes."
  }

  validation {
    condition = alltrue([
      for volume in values(var.extra_volumes) :
      volume.size >= 1 && volume.size <= 16384 &&
      volume.iops >= 3000 && volume.iops <= 16000 &&
      volume.throughput >= 125 && volume.throughput <= 1000
    ])
    error_message = "Extra gp3 volumes need size 1-16384 GiB, iops 3000-16000 and throughput 125-1000 MB/s."
  }

  validation {
    condition = alltrue([
      for volume in values(var.extra_volumes) :
      volume.throughput <= volume.iops / 4 &&
      volume.iops <= max(3000, volume.size * 500)
    ])
    error_message = "Extra gp3 volumes allow at most 0.25 MB/s of throughput per IOPS (3000 IOPS carry up to 750 MB/s, 1000 MB/s needs 4000 IOPS) and at most 500 IOPS per GiB of size (3000 IOPS at any size)."
  }

  validation {
    condition     = alltrue([for volume in values(var.extra_volumes) : can(regex("^/dev/[a-z]+$", volume.device_name))])
    error_message = "device_name must look like /dev/sdf."
  }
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
  description = "Extra tags merged into every resource (in addition to cluster, role and Name). The cluster tag cannot be set here: teardown and the leftovers check find the stand by it."
  type        = map(string)
  default     = {}

  validation {
    condition     = !contains(keys(var.tags), "cluster")
    error_message = "tags must not contain the cluster key: the cluster tag always carries var.cluster."
  }
}

variable "max_lifetime_minutes" {
  description = "Minutes after first boot at which every node powers itself off; 0 disables the timer."
  type        = number
  default     = 0
}

variable "iam_instance_profile" {
  description = "IAM instance profile attached to every node; null (default) attaches none. The demo shape uses it to reach its dataset bucket."
  type        = string
  default     = null
}

variable "iam_instance_profile_roles" {
  description = "Node roles that get iam_instance_profile; null (default) gives it to every node."
  type        = list(string)
  default     = null
}

variable "extra_security_group_ids" {
  description = "Additional security group ids per node key, attached next to the shared cluster group. The demo shape uses it to open Grafana on the client node only."
  type        = map(list(string))
  default     = {}

  validation {
    condition     = alltrue([for key in keys(var.extra_security_group_ids) : contains(keys(var.nodes), key)])
    error_message = "Every extra_security_group_ids key must be an existing key of var.nodes."
  }
}
