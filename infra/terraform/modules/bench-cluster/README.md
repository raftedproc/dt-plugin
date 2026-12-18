# Модуль `bench-cluster`

Один стенд для замеров CDC: security group и N EC2-машин из `var.nodes` плюс
дополнительные gp3-тома. Модуль ничего не знает про MariaDB, плагины и замеры:
он создаёт только машины и сетевой доступ, софт ставит `deploy/`.

## Что создаётся

- `aws_security_group.cluster` — одна SG на стенд. SSH (tcp/22) открыт **только**
  с адресов из `ssh_cidrs` (правило на каждый CIDR), внутри группы разрешён весь
  трафик, наружу — весь egress. Правила `0.0.0.0/0` для SSH не бывает: переменная
  обязательная, без дефолта, и значение `0.0.0.0/0` отклоняется валидацией.
- `aws_instance.node` — по одной машине на ключ `nodes`. У каждой:
  - корневой gp3-том (`volume_size` / `volume_iops` / `volume_throughput`);
  - IMDSv2 (`http_tokens = "required"`);
  - теги `Name`, `cluster`, `role`, `node`;
  - публичный IP (можно выключить через `associate_public_ip`);
  - `ignore_changes = [ami, user_data]`: стенд не пересоздаётся, когда выходит
    новый AMI Ubuntu. Чтобы сменить образ, машину надо заменить осознанно.
- `aws_ebs_volume.extra` + `aws_volume_attachment.extra` — по одному
  дополнительному gp3-тому на узел, ключ `extra_volumes` совпадает с ключом
  `nodes`. По умолчанию устройство `/dev/sdf`.

VPC и подсеть не создаются: по умолчанию берётся default VPC и первая подсеть в
`var.az`. Другую сеть можно передать через `vpc_id` / `subnet_id`; тогда `var.az`
используется только для выбора подсети по умолчанию, а AZ дополнительных томов
берётся из подсети, чтобы тома и машины оказались в одной зоне.

## Пример

```hcl
module "cluster" {
  source = "../../modules/bench-cluster"

  cluster   = "htap-cdc4"
  az        = "us-east-1c"
  ami_id    = "ami-0123456789abcdef0"
  key_name  = "my-key"
  ssh_cidrs = ["203.0.113.10/32"]

  nodes = {
    src = {
      role              = "source"
      instance_type     = "m7g.2xlarge"
      volume_size       = 200
      volume_iops       = 3000
      volume_throughput = 125
    }
  }
}
```

## Входные параметры

| Переменная | Тип | По умолчанию | Назначение |
|---|---|---|---|
| `cluster` | string | — (обязательна) | Префикс имён и тег `cluster`; `^[a-z][a-z0-9-]{2,31}$`. |
| `az` | string | `us-east-1a` | AZ для машин и доп. томов. |
| `ami_id` | string | — (обязательна) | AMI для всех машин; модуль всегда требует конкретный id. |
| `key_name` | string | — (обязательна) | Существующий EC2 key pair. |
| `ssh_cidrs` | list(string) | — (обязательна) | IPv4 CIDR для SSH; пустой список, IPv6 и `0.0.0.0/0` отклоняются. |
| `nodes` | map(object) | — (обязательна) | `role`, `instance_type`, `volume_size`, `volume_iops`, `volume_throughput`. Роли уникальны. |
| `extra_volumes` | map(object) | `{}` | `size`, `iops`, `throughput`, `device_name` (по умолчанию `/dev/sdf`); ключ — узел. |
| `vpc_id` | string | `null` | VPC; по умолчанию default VPC. |
| `subnet_id` | string | `null` | Подсеть; по умолчанию первая подсеть в `az`. |
| `associate_public_ip` | bool | `true` | Публичный IP каждой машине. |
| `tags` | map(string) | `{}` | Доп. теги ко всем ресурсам. |

Диапазоны gp3 (проверяются валидацией): `volume_size` 1–16384 GiB,
`volume_iops` 3000–16000, `volume_throughput` 125–1000 MB/s.

## Выходные параметры

| Выход | Назначение |
|---|---|
| `nodes` | map по имени узла: `role`, `public_ip`, `private_ip`, `instance_id`, `instance_type`, `availability_zone`, `name`. |
| `public_ip`, `private_ip`, `instance_id` | map по имени узла. |
| `public_ip_by_role`, `private_ip_by_role`, `instance_id_by_role` | map по роли (роли уникальны). |
| `security_group_id` | id общей SG. |

Корневые конфиги в `envs/` добавляют к этому Ansible-инвентарь
(`ansible_inventory` / `ansible_hosts_yml`).