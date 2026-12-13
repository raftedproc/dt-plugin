cluster = "htap-as5"

region = "us-east-1"
az     = "us-east-1c"

ami_id = "ami-04766a25e3caffdc1"

nodes = {
  src = {
    role              = "source"
    instance_type     = "m7g.2xlarge"
    volume_size       = 200
    volume_iops       = 3000
    volume_throughput = 125
  }
  rep = {
    role              = "replica"
    instance_type     = "m7g.2xlarge"
    volume_size       = 200
    volume_iops       = 3000
    volume_throughput = 125
  }
  cli = {
    role              = "client"
    instance_type     = "m7g.xlarge"
    volume_size       = 40
    volume_iops       = 3000
    volume_throughput = 125
  }
}

extra_volumes = {
  rep = {
    size       = 100
    iops       = 3000
    throughput = 125
  }
}
