terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.40"
    }
  }
}

provider "aws" {
  region              = var.region
  allowed_account_ids = var.allowed_account_ids

  default_tags {
    tags = local.default_tags
  }
}

locals {
  default_tags = merge(
    {
      project    = "cdc-bench"
      cluster    = var.cluster
      managed_by = "terraform"
      workspace  = terraform.workspace
    },
    var.tags,
  )

  # Canonical publishes amd64/arm64 in AMI names and x86_64/arm64 in the
  # architecture filter; normalise both spellings here.
  arch_name     = var.arch == "arm64" ? "arm64" : "amd64"
  aws_arch_name = var.arch == "arm64" ? "arm64" : "x86_64"

  # ami_id has no hidden pin: null means "newest Canonical Ubuntu 24.04 for
  # var.arch at plan time". Set ami_id explicitly for byte-exact reruns.
  ami_id = var.ami_id != null ? var.ami_id : data.aws_ami.ubuntu[0].id

  proxy_nodes = var.enable_proxy ? {
    prx = {
      role              = "proxy"
      instance_type     = var.proxy_instance_type
      volume_size       = 40
      volume_iops       = 3000
      volume_throughput = 125
    }
  } : {}

  nodes = {
    for key, node in merge(var.nodes, local.proxy_nodes) :
    key => merge(node, { instance_type = lookup(var.instance_type_overrides, key, node.instance_type) }, try(var.volume_overrides[key], {}))
  }
}

data "aws_ami" "ubuntu" {
  count = var.ami_id == null ? 1 : 0

  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd*/ubuntu-noble-24.04-${local.arch_name}-server-*"]
  }

  filter {
    name   = "architecture"
    values = [local.aws_arch_name]
  }

  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }
}

module "cluster" {
  source = "../../modules/bench-cluster"

  cluster       = var.cluster
  az            = var.az
  ami_id        = local.ami_id
  key_name      = var.key_name
  ssh_cidrs     = var.ssh_cidrs
  nodes         = local.nodes
  extra_volumes = var.extra_volumes

  max_lifetime_minutes = var.max_lifetime_minutes

  vpc_id              = var.vpc_id
  subnet_id           = var.subnet_id
  associate_public_ip = var.associate_public_ip
  tags                = var.tags
}
