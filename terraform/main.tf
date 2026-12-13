terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.40"
    }
  }

  backend "local" {
    workspace_dir = "/home/ubuntu/aurora-gg-orthus-tidb-perftest/perf_comparsion_scrpts/infra/cdc-limits/terraform.tfstate.d"
  }
}

variable "cluster" {
  type = string
  validation {
    condition     = can(regex("^htap-[a-z0-9-]{1,24}$", var.cluster))
    error_message = "cluster must start with htap-, e.g. htap-duck."
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "az" {
  type    = string
  default = "us-east-1c"
}

variable "ssh_cidrs" {
  type    = list(string)
  default = ["18.185.171.246/32"]
}

variable "key_name" {
  type    = string
  default = "orthus-bench-20260728T1639Z"
}

variable "ami_id" {
  type = string
}

variable "nodes" {
  type = map(object({
    role              = string
    instance_type     = string
    volume_size       = number
    volume_iops       = number
    volume_throughput = number
  }))
}

variable "extra_volumes" {
  type = map(object({
    size       = number
    iops       = number
    throughput = number
  }))
  default = {}
}

locals {
  tags = {
    project = "cdc-limits"
    cluster = var.cluster
    module  = "cdc-limits"
  }
  subnet_id = sort(data.aws_subnets.az.ids)[0]
}

provider "aws" {
  region = var.region
  default_tags {
    tags = local.tags
  }
}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "az" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "availability-zone"
    values = [var.az]
  }
}

resource "aws_security_group" "net" {
  name        = "${var.cluster}-sg"
  description = "${var.cluster}: SSH from the control host, all traffic inside the group"
  vpc_id      = data.aws_vpc.default.id
  tags        = { Name = "${var.cluster}-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each          = toset(var.ssh_cidrs)
  security_group_id = aws_security_group.net.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_ingress_rule" "self" {
  security_group_id            = aws_security_group.net.id
  referenced_security_group_id = aws_security_group.net.id
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.net.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_instance" "node" {
  for_each                    = var.nodes
  ami                         = var.ami_id
  instance_type               = each.value.instance_type
  key_name                    = var.key_name
  subnet_id                   = local.subnet_id
  vpc_security_group_ids      = [aws_security_group.net.id]
  associate_public_ip_address = true

  root_block_device {
    volume_type           = "gp3"
    volume_size           = each.value.volume_size
    iops                  = each.value.volume_iops
    throughput            = each.value.volume_throughput
    delete_on_termination = true
    tags                  = merge(local.tags, { Name = "${var.cluster}-${each.key}-root", Role = each.value.role })
  }

  metadata_options {
    http_tokens = "required"
  }

  lifecycle {
    ignore_changes = [ami, associate_public_ip_address, user_data]
  }

  tags = { Name = "${var.cluster}-${each.key}", Role = each.value.role }
}

resource "aws_ebs_volume" "extra" {
  for_each          = var.extra_volumes
  availability_zone = var.az
  type              = "gp3"
  size              = each.value.size
  iops              = each.value.iops
  throughput        = each.value.throughput
  tags              = merge(local.tags, { Name = "${var.cluster}-${each.key}-extra" })
}

resource "aws_volume_attachment" "extra" {
  for_each    = var.extra_volumes
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.extra[each.key].id
  instance_id = aws_instance.node[each.key].id
}

output "hosts" {
  value = {
    for k, v in aws_instance.node : k => {
      name       = v.tags["Name"]
      role       = v.tags["Role"]
      public_ip  = v.public_ip
      private_ip = v.private_ip
      id         = v.id
    }
  }
}
