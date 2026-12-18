locals {
  backstop_user_data = var.max_lifetime_minutes > 0 ? "#!/bin/bash\nshutdown -P +${var.max_lifetime_minutes} 'cdc-bench max lifetime'\n" : null

  cluster_tags = merge(var.tags, { cluster = var.cluster })

  vpc_id    = var.vpc_id != null ? var.vpc_id : data.aws_vpc.default[0].id
  subnet_id = var.subnet_id != null ? var.subnet_id : data.aws_subnet.default_for_az[0].id

  # The subnet is the source of truth: var.az only picks the default subnet.
  # Extra volumes must live in the same AZ as the instance.
  availability_zone = data.aws_subnet.selected.availability_zone
}

data "aws_vpc" "default" {
  count   = var.vpc_id == null ? 1 : 0
  default = true
}

data "aws_subnet" "default_for_az" {
  count = var.subnet_id == null ? 1 : 0

  vpc_id            = local.vpc_id
  availability_zone = var.az
  default_for_az    = true
}

data "aws_subnet" "selected" {
  id = local.subnet_id
}

resource "aws_security_group" "cluster" {
  name        = "${var.cluster}-sg"
  description = "${var.cluster}: SSH only from the operator CIDRs, all traffic allowed between the cluster nodes"
  vpc_id      = local.vpc_id

  tags = merge(local.cluster_tags, {
    Name = "${var.cluster}-sg"
  })
}

# SSH is opened only for the addresses the operator listed. There is no
# 0.0.0.0/0 rule: the variable has no default and rejects the world CIDR.
resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each = toset(var.ssh_cidrs)

  security_group_id = aws_security_group.cluster.id
  description       = "SSH from ${each.value}"
  cidr_ipv4         = each.value
  from_port         = 22
  to_port           = 22
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "cluster" {
  security_group_id            = aws_security_group.cluster.id
  description                  = "All traffic between the cluster nodes"
  referenced_security_group_id = aws_security_group.cluster.id
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.cluster.id
  description       = "Egress for packages, NTP and measurement traffic"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

locals {
  node_instance_profile = {
    for key, node in var.nodes : key => (var.iam_instance_profile_roles == null || contains(coalesce(var.iam_instance_profile_roles, []), node.role) ? var.iam_instance_profile : null)
  }
}

resource "aws_instance" "node" {
  for_each = var.nodes

  ami                         = var.ami_id
  instance_type               = each.value.instance_type
  key_name                    = var.key_name
  subnet_id                   = local.subnet_id
  vpc_security_group_ids      = concat([aws_security_group.cluster.id], lookup(var.extra_security_group_ids, each.key, []))
  associate_public_ip_address = var.associate_public_ip
  iam_instance_profile        = local.node_instance_profile[each.key]

  instance_initiated_shutdown_behavior = "terminate"

  user_data = local.backstop_user_data

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required" # IMDSv2 only
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = each.value.volume_size
    iops                  = each.value.volume_iops
    throughput            = each.value.volume_throughput
    delete_on_termination = true

    tags = merge(local.cluster_tags, {
      Name = "${var.cluster}-${each.key}-root"
      role = each.value.role
    })
  }

  tags = merge(local.cluster_tags, {
    Name = "${var.cluster}-${each.key}"
    role = each.value.role
    node = each.key
  })

  lifecycle {
    # A stand must keep the image it was created with: the root environment
    # resolves the newest Ubuntu 24.04 AMI by default, so ignoring AMI drift
    # prevents a replacement on every Canonical rollout. Replace a node
    # explicitly when the image really has to change.
    ignore_changes = [ami, user_data, subnet_id]
  }
}

resource "aws_ebs_volume" "extra" {
  for_each = var.extra_volumes

  availability_zone = local.availability_zone
  type              = "gp3"
  size              = each.value.size
  iops              = each.value.iops
  throughput        = each.value.throughput

  tags = merge(local.cluster_tags, {
    Name = "${var.cluster}-${each.key}-extra"
    role = var.nodes[each.key].role
  })
}

resource "aws_volume_attachment" "extra" {
  for_each = var.extra_volumes

  device_name = each.value.device_name
  volume_id   = aws_ebs_volume.extra[each.key].id
  instance_id = aws_instance.node[each.key].id
}