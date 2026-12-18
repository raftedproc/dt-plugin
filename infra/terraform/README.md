# Terraform: стенды для замеров CDC

Воспроизводимые AWS-стенды для замеров скорости применения CDC (MariaDB 13.2.1 +
плагин DuckDB). Terraform создаёт только машины, их gp3-диски и security group;
MariaDB из `archive.mariadb.org/mariadb-13.2.1`, пару `ha_duckdb.so` и
`duckdb_cdc.so` и конфиги ставит Ansible (`ansible/`), замеры запускает роль `bench`
и harness `bench/`. Одна команда на весь цикл — `bench/aws/stand.sh`
([bench.md](../docs/bench.md) §7).

## Структура

```
terraform/
  modules/bench-cluster/   общий модуль: SG + N машин из map nodes + доп. тома
  envs/<shape>/            корневой конфиг формы: main.tf, variables.tf,
                           outputs.tf, backend.tf, terraform.tfvars
  envs/archive/            16 исторических tfvars, только как архив
  backends/                шаблоны backend: local (по умолчанию) и S3
  Makefile                 plan / apply / destroy / inventory / проверки
  README.md                этот файл
```

Рабочих форм четыре: `arm-article`, `fast-x86`, `build`, `one-node`. Состав
каждой задан в её `terraform.tfvars`, общий код — в модуле и в одинаковых
`main.tf` / `variables.tf` / `outputs.tf`.

Старый плоский `terraform/main.tf` удалён. Его воркспейсы были пустыми (0
ресурсов), поэтому state переносить не нужно: каждая форма начинает состояние в
своём `envs/<shape>/terraform.tfstate.d/<workspace>/`.

## Требования

- Terraform >= 1.9 (проверки переменных ссылаются друг на друга; тесты прогнаны
  на 1.9.8 и 1.12.2, CI закреплён на 1.12.2). Провайдер `hashicorp/aws` закреплён
  диапазоном `~> 5.40` (на проверке поставился 5.100.0).
- AWS-креды с правами на EC2: describe/create/delete инстансов, томов, SG,
  плюс чтение default VPC, подсетей и AMI. Удобно через `AWS_PROFILE` или SSO.
- Существующий EC2 key pair: в переменной передаётся только его имя.
- В регионе должна быть default VPC, а в выбранной AZ — её подсеть по умолчанию
  (`default-for-az`). Если сеть не default, передайте `vpc_id` и `subnet_id` вместе.
- Сеть до `registry.terraform.io` для `terraform init`.

## Формы кластеров

| Форма | cluster | Машины (роль: тип, gp3) | Зачем | Воркспейс прошлых прогонов |
|---|---|---|---|---|
| `arm-article` | `htap-cdc4` | src: m7g.2xlarge, 200 GiB 3000/125; rep: m7g.2xlarge, 200 GiB 3000/125; cli: m7g.xlarge, 40 GiB 3000/125 | Железо статьи, arm64, стенд S2 | `htap-cdc4` |
| `fast-x86` | `htap-cdc2` | src: m7i.8xlarge, 500 GiB 16000/1000; rep: r7a.2xlarge, 200 GiB 16000/1000; cli: m7i.4xlarge, 100 GiB 3000/125 | Быстрый x86, стенд S3 | `htap-cdc2` |
| `build` | `htap-cdcbuild` | build: c7i.8xlarge, 300 GiB 6000/500 | Сборка плагина x86 | `htap-cdcbuild` |
| `one-node` | `htap-as1` | bench: m7i.8xlarge, 200 GiB 3000/125 | `drain.py` на одной машине, стенд S1 | `htap-cdc-as1` |

Во всех формах `region = us-east-1`, `az = us-east-1c` — как в прошлых прогонах.
`fast-x86` собран из `cdc-limits2-r7a.tfvars` (реплика r7a.2xlarge): именно эта
форма указана в плане замеров, шаг 3. `cdc-limits2.tfvars` с репликой r7i и
saturation-ресайзы лежат в архиве.

## Переменные: что обязательно, что нет

| Переменная | Где задана | По умолчанию | Смысл |
|---|---|---|---|
| `cluster` | tfvars формы | — (обязательна) | Префикс имён ресурсов и тег `cluster`. |
| `region` | tfvars формы | `us-east-1` | Регион AWS. |
| `az` | tfvars формы | `us-east-1a` | AZ для машин и выбора подсети по умолчанию. |
| `arch` | tfvars формы | `amd64` | `amd64` или `arm64`; выбирает Ubuntu AMI. |
| `ssh_cidrs` | оператор | — (обязательна) | Список IPv4 CIDR для SSH; пустой список, IPv6 и блоки шире `/16` (в том числе `0.0.0.0/0`) запрещены. |
| `key_name` | оператор | — (обязательна) | Имя существующего EC2 key pair. |
| `ami_id` | оператор (опц.) | `null` | `null` — новейший Canonical Ubuntu 24.04 LTS (noble) под `arch`; `ami-...` — пин. |
| `nodes` | tfvars формы | — (обязательна) | map узлов: `role`, `instance_type`, `volume_size`, `volume_iops`, `volume_throughput`. Тип машины должен соответствовать `arch`; для gp3 проверяются и диапазоны, и соотношения (см. ниже). |
| `extra_volumes` | tfvars формы | `{}` | Доп. gp3-тома: ключ — узел, поля `size`, `iops`, `throughput`, `device_name` (`/dev/sdf`). |
| `vpc_id`, `subnet_id` | оператор (опц.) | `null` | Своя сеть вместо default VPC и подсети по умолчанию в AZ. Подсеть фиксируется при создании машины: позже её смена существующие машины не переносит. |
| `associate_public_ip` | оператор (опц.) | `true` | Публичный IP каждой машине. |
| `tags` | оператор (опц.) | `{}` | Доп. теги ко всем ресурсам. Ключ `cluster` запрещён, остальные служебные теги (`project`, `managed_by`, `workspace`) перекрыть нельзя. |
| `ansible_user` | оператор (опц.) | `ubuntu` | Пользователь SSH в инвентаре. |
| `ansible_ssh_private_key_file` | оператор (опц.) | `null` | Путь к ключу в инвентаре; сам ключ в репозиторий не попадает. |

У `ssh_cidrs` и `key_name` намеренно нет дефолтов: раньше в конфиге стояли чужой
адрес `18.185.171.246/32` и чужое имя ключа `orthus-bench-20260728T1639Z`, из-за
чего стенд молча открывался не тому оператору. Блоки шире `/16` для SSH отклоняются
валидацией (это закрывает и `0.0.0.0/0`, и его половины вроде `0.0.0.0/1` +
`128.0.0.0/1`): если такой доступ действительно нужен, это должно быть осознанное
изменение конфига, а не унаследованный дефолт.

Формы `arm-article`, `fast-x86` и `demo` принимают ещё три переменные, которые пишет
`stand.sh`: `instance_type_overrides` (тип машины по ключу узла, должен
соответствовать `arch`: у Graviton буква `g` сразу после цифры поколения — m7g, c7gn,
r8gd, t4g), `volume_overrides` (IOPS и MB/s корневого gp3-тома) и
`max_lifetime_minutes` (по умолчанию 840; `stand.sh up` передаёт своё значение, `0`
выключает таймер). Правила gp3 проверяются на этапе плана: IOPS 3000–16000,
пропускная способность 125–1000 MB/s и не больше 0.25 MB/s на один IOPS (1000 MB/s —
от 4000 IOPS), IOPS не больше 500 на GiB (3000 доступны при любом размере).

`ami_id` не зашит в tfvars: по умолчанию ищется самый свежий официальный образ
Ubuntu 24.04 нужной архитектуры. Для повторяемого прогона образ лучше закрепить
явно (`ami_id` в `local.auto.tfvars` или `AMI_ID=...`). У машин стоит
`ignore_changes = [ami, user_data, subnet_id]`: выход нового AMI, другой таймер
или другая подсеть в более позднем плане не пересоздают работающий стенд.

## Ключ и адрес оператора

Свой внешний IP:

```bash
curl -s https://checkip.amazonaws.com
```

Имя ключа в регионе (если настроен AWS CLI):

```bash
aws ec2 describe-key-pairs --region us-east-1 --query "KeyPairs[].KeyName" --output table
```

Передать значения можно любым из трёх способов.

**1. Переменные окружения** (Terraform читает их сам):

```bash
export TF_VAR_ssh_cidrs='["203.0.113.10/32"]'
export TF_VAR_key_name=my-key
```

**2. Локальный git-ignored overlay** `envs/<shape>/local.auto.tfvars`
(Terraform подхватывает `*.auto.tfvars` автоматически):

```bash
cat > envs/arm-article/local.auto.tfvars <<'EOF'
ssh_cidrs = ["203.0.113.10/32"]
key_name  = "my-key"
# ami_id  = "ami-0123456789abcdef0"   # необязательный пин
EOF
```

**3. Короткие аргументы make**:

```bash
make plan ENV=arm-article TF_WORKSPACE=htap-cdc4 \
  KEY_NAME=my-key SSH_CIDRS='["203.0.113.10/32"]'
```

Overlay из п.2 действует только на свою форму: если поднимаете несколько стендов,
повторите файл в каждом каталоге или экспортируйте `TF_VAR_*` один раз.

## План и применение

```bash
cd terraform
export TF_VAR_ssh_cidrs='["203.0.113.10/32"]'
export TF_VAR_key_name=my-key

make plan  ENV=arm-article TF_WORKSPACE=htap-cdc4   # сохраняет план
make apply ENV=arm-article TF_WORKSPACE=htap-cdc4   # применяет именно его
```

`TF_WORKSPACE` обязателен для всех целей Makefile: состояние ведётся по
воркспейсам, а `.terraform/environment` легко забыть переключить. `make init`
сам создаёт воркспейс, если его ещё нет; `plan` / `apply` / `destroy` вызывают
`init` автоматически, отдельный `make init` нужен редко.

План складывается в `envs/<shape>/<workspace>.tfplan` и удаляется после
успешного `apply`/`destroy`. `make apply` без сохранённого плана падает с
подсказкой: сначала `make plan`. Автоматического `-auto-approve` нет.

## Выходы и инвентарь для Ansible

```bash
make output    ENV=arm-article TF_WORKSPACE=htap-cdc4
make inventory ENV=arm-article TF_WORKSPACE=htap-cdc4 > hosts.yml
```

`make inventory` печатает готовый YAML-инвентарь Ansible (шум `init` уходит в
stderr, поэтому редирект чистый). JSON-вариант:

```bash
terraform -chdir=envs/arm-article output -json ansible_inventory
```

Выходы корневого конфига: `cluster`, `workspace`, `nodes`, `public_ips_by_role`,
`private_ips_by_role`, `instance_ids_by_role`, `ansible_inventory`,
`ansible_hosts_yml`. Группы инвентаря — роли (`source`, `replica`, `client`,
`build`, `bench`), в `all.vars` лежат `cluster`, `region`, `az`, `ansible_user` и,
если задан, `ansible_ssh_private_key_file`.

Пример `hosts.yml` (ключи могут быть отсортированы):

```yaml
all:
  vars:
    ansible_user: ubuntu
    az: us-east-1c
    cluster: htap-cdc4
    region: us-east-1
  children:
    client:
      hosts:
        cli:
          ansible_host: 203.0.113.30
          instance_id: i-0123456789abcdef0
          private_ip: 172.31.5.30
          role: client
    replica:
      hosts:
        rep:
          ansible_host: 203.0.113.20
          ...
```

Куда класть файл, решает Ansible-часть проекта (каталог `ansible/` — чужой
scope для terraform). Из каталога `terraform/` это, например,
`../ansible/inventories/arm-article/hosts.yml`.

## Backend: local по умолчанию, S3 через `-backend-config`

По умолчанию backend `local` с относительным путём: состояние лежит в
`envs/<shape>/terraform.tfstate` (воркспейсы — в
`envs/<shape>/terraform.tfstate.d/<workspace>/terraform.tfstate`). Чужих
абсолютных путей в конфиге нет.

Переезд на S3 (на каждый стенд отдельный state-объект):

```bash
cp backends/s3.hcl.example envs/arm-article/backend.hcl
$EDITOR envs/arm-article/backend.hcl       # bucket, key, region, encrypt, locking
make backend-s3 ENV=arm-article TF_WORKSPACE=htap-cdc4
```

`make backend-s3` кладёт `backends/s3.backend.tf` на место `backend.tf` и
запускает `terraform init -migrate-state -backend-config=backend.hcl`; Terraform
спросит, переносить ли локальный state в S3. Дальше `make plan/apply/destroy`
работают как обычно: пока `backend.tf` — S3-шаблон, Makefile сам передаёт
`backend.hcl` в `init`. Вернуть local:

```bash
make backend-local ENV=arm-article TF_WORKSPACE=htap-cdc4
```

Цель вернёт `backends/local.backend.tf`, проведёт миграцию state обратно и
удалит `backend.hcl`. `backend.hcl` и состояние в git не попадают; бакет и
ключ в репозитории не хранятся. Для блокировок: на Terraform >= 1.10 —
`use_lockfile = true`, на более старом — DynamoDB-таблица из примера.

## Проверки без AWS

```bash
make fmt-check    # terraform fmt -check -recursive
make check        # fmt-check + init -backend=false + validate модуля и всех форм
```

`init -backend=false` и `validate` не обращаются к AWS и не требуют значений
обязательных переменных: проверяется синтаксис, типы и ссылки. Провайдер при
этом скачивается, поэтому нужна сеть до registry.terraform.io.

## Снос

```bash
make destroy ENV=arm-article TF_WORKSPACE=htap-cdc4
```

Подтверждение вводится вручную; для неинтерактивного запуска (CI, автоматика)
добавьте `AUTO_APPROVE=1`. Нужны те же значения `ssh_cidrs` и `key_name`, что и
при создании: конфиг вычисляется и при `destroy`, поэтому проще держать их в
`local.auto.tfvars` или в `TF_VAR_*`.

После сноса проверьте:

```bash
terraform -chdir=envs/arm-article state list       # пусто для воркспейса
aws ec2 describe-instances --filters "Name=tag:cluster,Values=htap-cdc4" \
  --query "Reservations[].Instances[].InstanceId"
```

Должны исчезнуть инстансы, EBS-тома (включая `extra_volumes`) и security group
`<cluster>-sg`. Данные на корневых томах удаляются вместе с машинами: сначала
сохраните артефакты замеров (`measure/`), потом сносите. `make clean-plan`
удаляет забытый сохранённый план.

## Как добавить новую форму

1. Скопируйте каталог рабочей формы:

```bash
cp -r envs/fast-x86 envs/my-shape
```

2. В `envs/my-shape/terraform.tfvars` задайте `cluster` (уникальный в аккаунте
   и регионе), `arch` и `nodes`.
3. Удалите из копии `terraform.tfstate*`, `local.auto.tfvars` и `*.tfplan`,
   если они там оказались.
4. Запускайте: `make plan ENV=my-shape TF_WORKSPACE=<workspace>`.

## Архив старых форм

`envs/archive/` — 16 исторических `tfvars` из старого плоского `terraform/`.
Они не подключены к корневым конфигам и служат справкой: какие стенды были,
какие цифры с них сняты. Как перенести форму из архива и про конфликты имён
`cluster` — в `envs/archive/README.md`.

## Ограничения и правила

- Terraform не ставит MariaDB, движок и CDC-плагин и не настраивает DuckDB:
  это делает Ansible. Он создаёт только машины и доступ.
- `enable_proxy = true` (формы `arm-article` и `fast-x86`) добавляет узел `prx` с ролью
  `proxy` под выделенный ProxySQL; по умолчанию выключено. `proxy_instance_type`
  задаёт размер.
- `make test` (входит в `make check`) запускает `terraform test` на mock-провайдере AWS
  для модуля и каждой формы: состав формы, выбор подсети, правила SSH, соответствие
  типов машин архитектуре, правила gp3, теги, таймер жизни. К AWS не обращается.
  В CI то же самое делает `tests/tf.sh` с `SMOKE_TF_STRICT=1`.
- Состояние при запуске с Mac лежит рядом с формой (local backend) и пропадёт вместе
  с каталогом; рядом `stand.sh` ставит маркер `<workspace>.active` (игнорируется git).
  Для общего состояния — `make backend-s3`.
- В репозитории нет секретов: `key_name` — это имя ключа, а не файл; `*.pem`,
  `secrets.env`, `backend.hcl`, `local.auto.tfvars` и `*.tfstate*` игнорируются.
- `cluster` должен быть уникален в аккаунте и регионе, пока стенд существует:
  имя security group — `<cluster>-sg`. Два стенда с одинаковым `cluster`
  одновременно не поднимутся.
- Роли узлов уникальны: по ним строятся выходы `*_by_role` и группы Ansible.
  Для нескольких реплик используйте роли `replica-a`, `replica-b` и т.п.
- SSH открыт только с `ssh_cidrs`; внутри группы разрешён весь трафик, наружу —
  весь egress. IMDSv2 обязателен.
- gp3-диапазоны проверяются валидацией: 1–16384 GiB, 3000–16000 IOPS,
  125–1000 MB/s.
- Lock-файлы провайдера не коммитятся: диапазон версии закреплён в `main.tf`,
  `terraform init` разрешает его в каждом окружении заново.

## Если что-то не так

- `No value for required variable` — не заданы `ssh_cidrs` / `key_name`;
  экспортируйте `TF_VAR_*` или создайте `local.auto.tfvars`.
- `no saved plan` — сначала `make plan` с тем же `ENV` и `TF_WORKSPACE`.
- Ошибки авторизации AWS — `aws sts get-caller-identity`; профиль через
  `AWS_PROFILE`, SSO-сессия могла истечь.
- Не находится AMI (редкий регион) — закрепите `ami_id` явно.
- `no matching EC2 Subnet found` — в выбранной AZ нет подсети по умолчанию в default
  VPC: смените `az` или задайте `vpc_id` и `subnet_id`.
- Security group уже существует — другой стенд с тем же `cluster`; смените
  `cluster` или снесите старый.
- Воркспейс не тот — Makefile требует `TF_WORKSPACE` и передаёт его в каждую
  команду; не полагайтесь на `.terraform/environment`.