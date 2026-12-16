cluster = "htap-demo"
region  = "us-east-1"
az      = "us-east-1c"
arch    = "arm64"

iam_instance_profile = "htap-demo-data-node"

tags = {
  purpose = "demo"
}

nodes = {
  src = {
    role              = "source"
    instance_type     = "m7g.2xlarge"
    volume_size       = 200
    volume_iops       = 3000
    volume_throughput = 500
  }
  rep = {
    role              = "replica"
    instance_type     = "m7g.2xlarge"
    volume_size       = 200
    volume_iops       = 3000
    volume_throughput = 500
  }
  cli = {
    role              = "client"
    instance_type     = "m7g.xlarge"
    volume_size       = 40
    volume_iops       = 3000
    volume_throughput = 125
  }
}
