cluster = "htap-as1"

region = "us-east-1"
az     = "us-east-1c"

ami_id = "ami-0b9493369813fed42"

nodes = {
  bench = {
    role              = "bench"
    instance_type     = "m7i.8xlarge"
    volume_size       = 200
    volume_iops       = 3000
    volume_throughput = 125
  }
}
