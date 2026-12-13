# Terraform: ревью

Дата: 2026-12-14. Ветка: `main` (`28503be`). Ревьюер: `rev-tf`.
Scope: `terraform/` — модуль `modules/bench-cluster`, `envs/*`, `backends/*`,
`terraform/Makefile`, плюс те цели корневого `Makefile`, которые вызывают Terraform
(без них нельзя ответить на вопрос «как из output получается инвентарь»).
Код не изменялся, коммитов нет.

## Как проверялось

- Прочитано всё дерево `terraform/` (52 файла), `terraform/README.md`,
  `modules/bench-cluster/README.md`, `envs/archive/README.md`,
  `ansible/inventory/from_terraform.py`, `.github/workflows/ci.yml`.
- `terraform fmt -check -recursive` → rc=0.
- `terraform -chdir=envs/arm-article init -backend=false && validate` →
  `Success! The configuration is valid.` (Terraform v1.9.3, провайдер aws 5.100.0).
- Поведение Makefile/workspace/state проверялось **на копиях дерева в `/tmp`**
  (`/tmp/tf-audit`, `/tmp/tf-exp`): репозиторий не менялся, `terraform init/plan/
  destroy` на копиях, AWS не вызывался (в `destroy` пустого state обращений к API нет).
- **Живой AWS не проверялся**: `aws sts get-caller-identity` → `ExpiredToken`
  (SSO-сессия истекла). Поэтому «apply на чистом аккаунте» разобран по коду и по
  документации AWS; выводы помечены, где это чтение кода, а не запуск.

Severity: **блокер** — операция не работает или тихо врёт про результат; **высокий** —
тихий неверный результат/потеря денег; **средний** — падение в конкретном сценарии;
**низкий** — неудобство, документация, будущий дрейф.

Часть пунктов прошлого ревью (`docs/reviews/2026-12-13-pre-bench-review.md`, §1)
закрыта в rework-коммите: lock-файл провайдера теперь игнорируется
(`terraform/.gitignore:11`), ключ и CIDR вынесены из дефолтов, формы разложены по
`envs/`. Ниже — то, что осталось, и то, что появилось в новой структуре.

## Сводка

| # | Severity | Проблема | Где |
|---|---|---|---|
| TF-01 | высокий | `make init` не умеет переключаться на другой воркспейс — второй стенд в том же env невозможен | `terraform/Makefile:74` |
| TF-02 | высокий | `make destroy` на пустом/чужом воркспейсе возвращает 0 и «0 destroyed» | `terraform/Makefile:88-90` |
| TF-03 | высокий | `make output`/`make inventory` при пустом state: exit 0, в stdout ANSI-предупреждение вместо YAML | `terraform/Makefile:92-96` |
| TF-04 | высокий | Потеря state: SG с фиксированным именем блокирует повторный apply, runbook отсутствует | `modules/bench-cluster/main.tf:35-43` |
| TF-05 | высокий | `backend-s3`/`backend-local` переносят только `default`; state стендов остаётся в старом backend | `terraform/Makefile:114-124` |
| TF-06 | средний | Нет валидации связки gp3 «IOPS ≤ 500×GiB» и «throughput ≤ 0.25×IOPS» | `modules/bench-cluster/variables.tf:87-95` |
| TF-07 | средний | `subnet_id` без `vpc_id`: SG создаётся в default VPC, инстанс — в чужой подсети | `modules/bench-cluster/main.tf:4,38` |
| TF-08 | средний | Нет IAM/SSM: при `associate_public_ip=false` стенд недостижим, инвентарь молча даёт приватный IP | `modules/bench-cluster/main.tf:72-113`, `envs/*/outputs.tf:10` |
| TF-09 | средний | Корневые и дополнительные тома не шифруются | `main.tf:87-98,115-128` |
| TF-10 | средний | Нет ограничителей стоимости: публичный IPv4 по умолчанию, 16k IOPS на двух томах, нет TTL/auto-stop | `main.tf:80`, `variables.tf:141-145` |
| TF-11 | средний | Плавающие версии: провайдер `~> 5.40`, lock в `.gitignore`, Terraform в CI без версии, AMI `most_recent` | `.gitignore:11`, `ci.yml:33-36`, `envs/*/main.tf:44` |
| TF-12 | средний | CI не запускает `terraform validate` (только secrets + check-repo, где лишь `fmt`) | `.github/workflows/ci.yml:75-79` |
| TF-13 | средний | Корневой `Makefile` — второй, несовместимый фасад Terraform: неверный путь к генератору инвентаря, независимые дефолты ENV/TF_WORKSPACE, plan без saved plan и с `curl` | `Makefile:7-8,53-68` |
| TF-14 | средний | Валидация `ssh_cidrs` обходится: `0.0.0.0/1` и `1.2.3.4/0` проходят | `modules/bench-cluster/variables.tf:51-54` |
| TF-15 | средний | Инвентарь для `build`/`one-node` падает: генератор требует группы source/replica/client | `ansible/inventory/from_terraform.py:31,208-218` |
| TF-16 | средний | Чистый аккаунт: квота On-Demand 5 vCPU против 20/32/56 нужных, key pair отсутствует, preflight нет | `envs/*/terraform.tfvars` |
| TF-17 | средний | План замеров ссылается на удалённые `-var-file=cdc-limits4-arm.tfvars` и старый плоский `terraform/` | `docs/CDC_APPLY_SPEED_AWS_PLAN.md:81,91` |
| TF-18 | низкий | `az` не проверяется на принадлежность `region`: пустой список подсетей → `Invalid index` | `main.tf:5,17-29` |
| TF-19 | низкий | Инвентарь пишет `az` из `var.az`, а не из фактической зоны узла | `envs/*/outputs.tf:28-31` |
| TF-20 | низкий | `ignore_changes = [ami, user_data]`: `user_data` мёртв, а игнор AMI даёт разные образы у узлов одного стенда | `main.tf:106-112` |
| TF-21 | низкий | `extra_volumes` не используется рабочими формами: том создаётся и аттачится, но ни одна роль его не форматирует и не монтирует; на Nitro `/dev/sdf` → `/dev/nvme1n1` | `main.tf:115-136` |
| TF-22 | низкий | JSON-инвентарь (`terraform/README.md:159`) без `TF_WORKSPACE` → `Error: Output "ansible_inventory" not found` | `terraform/README.md:159` |
| TF-23 | низкий | Проверка после сноса (`terraform/README.md:251`) без `TF_WORKSPACE` смотрит не тот воркспейс | `terraform/README.md:251` |
| TF-24 | низкий | Путь инвентаря из README (`ansible/inventories/<shape>/hosts.yml`) не покрыт `.gitignore` | `terraform/README.md:192-194` |
| TF-25 | низкий | После упавшего apply план остаётся и может быть применён повторно | `terraform/Makefile:83-86` |
| TF-26 | низкий | `make validate` тянет провайдера в каждый env (~600 МБ × 4) и сеет `.terraform*` в дереве | `terraform/Makefile:104-110` |

---

## 1. Что сломается при apply на чистом аккаунте

### TF-16 [средний] Квоты, ключ и default VPC: apply падает в середине, без preflight

- **Файлы**: `envs/arm-article/terraform.tfvars:22-43`, `envs/fast-x86/terraform.tfvars:25-46`,
  `envs/build/terraform.tfvars:24-31`, `envs/one-node/terraform.tfvars:24-31`,
  `modules/bench-cluster/variables.tf:27-35` (key_name), `main.tf:12-15` (default VPC).
- **Что не так**: на новом аккаунте одновременно не хватает трёх вещей, и ни одна не
  проверяется до apply:
  1. **Квота vCPU.** Дефолт для `Running On-Demand Standard` — 5 vCPU на регион
     ([AWS-дефолт, цит. по Red Hat](https://docs.redhat.com/en/documentation/red_hat_openshift_service_on_aws/4/html/prepare_your_environment/rosa-sts-required-aws-service-quotas)).
     Формы просят: `arm-article` 8+8+4 = **20**, `build` **32**, `one-node` **32**,
     `fast-x86` 32+8+16 = **56** vCPU. Любая форма упирается в `VcpuLimitExceeded`.
  2. **Key pair.** `key_name` — только имя, ресурса `aws_key_pair` нет; в чистом
     аккаунте EC2 key pair не существует → `InvalidKeyPair.NotFound` **после** того,
     как SG уже создана (SG — первый ресурс, см. `main.tf:35`).
  3. **Default VPC.** `data.aws_vpc.default` требует default VPC; если он удалён
     (или аккаунт в другой организации), падение на data source — причём даже если
     оператор задал `subnet_id` (см. TF-07).
  Базовый сценарий «SG создана, инстансы нет» описан в §2 (полу-применённое состояние).
- **Доказательство**: квоты — арифметика по tfvars (8+8+4; 32+8+16); у AWS дефолт 5 vCPU;
  отсутствие key pair валидацией не ловится (`variables.tf:31-34` проверяет только
  синтаксис имени). `aws sts get-caller-identity` в этом окружении даёт `ExpiredToken`,
  поэтому живой `plan` не запускался — вывод из кода и документации AWS.
- **Как исправить**: добавить `scripts/tf-preflight.sh` (`aws service-quotas get-service-quota
  --service-code ec2 --quota-code L-1216C47A`, `describe-key-pairs`, `describe-vpcs
  --filters Name=isDefault,Values=true`, `describe-instance-type-offerings`) и вызывать его
  из `make plan`; в README — таблица «сколько vCPU нужно форме»; для `key_name` —
  `data.aws_key_pair` (проверка существования) вместо голой строки.

### Про AMI, регион, IAM

- AMI ищется data source'ом (`envs/*/main.tf:41-71`, Canonical `099720109477`,
  `most_recent = true`): на чистом аккаунте это работает (нужен только
  `ec2:DescribeImages`), но результат не закреплён — см. TF-11/TF-20.
- Регион зашит в tfvars (`us-east-1`), AZ — `us-east-1c` во всех четырёх формах;
  валидации «AZ принадлежит региону» нет (TF-18), выбора AZ/фолбэка при
  `InsufficientInstanceCapacity` нет.
- IAM-ресурсов Terraform не создаёт вообще (`grep -rn 'aws_iam\|iam_instance_profile'`
  по `terraform/` → пусто). Для apply это плюс (не нужны права на IAM), но см. TF-08:
  без instance profile нет SSM, единственный путь — SSH по публичному IP.
- Права, которые реально нужны (`terraform/README.md:32-34` перечисляет неполно): к перечисленному
  добавьте `ec2:DescribeVpcs`, `ec2:DescribeSubnets`, `ec2:DescribeSecurityGroups`,
  `ec2:DescribeSecurityGroupRules`, `ec2:RevokeSecurityGroupIngress`,
  `ec2:DescribeVolumes` — иначе destroy/повторный apply упадут на чтении.

## 2. Состояние: backend, workspace, потеря state, полу-применённое состояние

### TF-01 [высокий] `make init` не может переключить воркспейс — второй стенд в том же env невозможен

- **Файл**: `terraform/Makefile:74` (и комментарий 75-78, который сам описывает причину).
- **Что не так**: Make экспортирует command-line переменные, поэтому `TF_WORKSPACE`
  попадает в окружение `terraform init` (строка 74). Комментарий на 75-76 говорит, что
  для `workspace select/new` переменную надо снять — и её снимают (77-78), **но не для
  самого `init`**. А `terraform init` с `TF_WORKSPACE=<w>` создаёт `<w>` только пока в
  backend нет ни одного состояния; как только `terraform.tfstate.d/<ws>/` появился,
  init требует, чтобы `<w>` уже существовал (проверено, см. ниже). Поэтому цель `init`
  мертва для любого воркспейса, кроме первого, — а на ней висят `plan`, `apply`,
  `destroy`, `output`, `inventory`.
- **Доказательство** (копия дерева; поведение воспроизведено и на «голом» Terraform
  1.9.3 с local backend):
  ```
  # 1) пустой backend: init сам создаёт воркспейс
  $ TF_WORKSPACE=w1 terraform init          # exit=0, появился terraform.tfstate.d/w1
  # 2) теперь в backend есть состояние: новый воркспейс init уже не создаёт
  $ TF_WORKSPACE=w2 terraform init
  Error: Currently selected workspace "w2" does not exist        # exit=1
  # 3) а если удалить terraform.tfstate.d целиком — снова создаёт
  $ rm -rf terraform.tfstate.d && TF_WORKSPACE=w9 terraform init # exit=0, w9 создан
  # 4) существующий воркспейс проходит: TF_WORKSPACE=w1 terraform init → exit=0

  # то же через Makefile на копии репозитория:
  $ make init ENV=arm-article TF_WORKSPACE=newA   # exit=0, *newA
  $ make init ENV=arm-article TF_WORKSPACE=newB
  Error: Currently selected workspace "newB" does not exist
  make: *** [init] Error 1
  (так же `make plan ... TF_WORKSPACE=probe1`: тот же текст, exit 2)
  ```
  Обход: `terraform -chdir=envs/arm-article workspace new newC` вручную, после этого
  `make init ... TF_WORKSPACE=newC` проходит (проверено). Удаление
  `.terraform/environment` **не помогает**: решает наличие `terraform.tfstate.d`.
- **Следствие**: заявленный в `terraform/README.md:139-142` сценарий «состояние по воркспейсам, `make
  init` сам создаёт воркспейс» работает только для **первого** воркспейса в каталоге.
  Второй стенд той же формы (например, два прогона S2) поднять нельзя без ручных команд,
  и ошибка («Currently selected workspace ... does not exist» на шаге init) не описана в
  troubleshooting (`terraform/README.md:300-312`).
- **Как исправить**: в `init` снимать переменную для всех команд:
  ```make
  init: guard
	@test -f "$(ENV_DIR)/backend.tf" || cp backends/local.backend.tf "$(ENV_DIR)/backend.tf"
	@env -u TF_WORKSPACE $(TF) -chdir=$(ENV_DIR) init -input=false $(if $(strip $(BACKEND_CONFIG)),-backend-config=$(BACKEND_CONFIG),) 1>&2
	@env -u TF_WORKSPACE $(TF) -chdir=$(ENV_DIR) workspace select $(TF_WORKSPACE) >/dev/null 2>&1 || \
	  { echo "new workspace $(TF_WORKSPACE) in $(ENV_DIR)" >&2; env -u TF_WORKSPACE $(TF) -chdir=$(ENV_DIR) workspace new $(TF_WORKSPACE) >/dev/null; }
  ```
  плюс тест на два воркспейса в `tests/tf.sh` (сейчас там только `init -backend=false`).

### TF-02 [высокий] `make destroy` не проверяет, что в воркспейсе есть состояние

- **Файл**: `terraform/Makefile:88-90`.
- **Что не так**: `destroy` вызывает `init` (который на свежей копии молча создаёт
  воркспейс с опечаткой — см. TF-01), затем `terraform destroy`. Пустой state для
  Terraform — это успех: «No changes. No objects need to be destroyed», exit 0.
  Оператор видит `Destroy complete!` и считает, что стенд снесён; инстансы и
  gp3-тома продолжают работать (для `fast-x86` это ~$3.4/ч, см. §4).
- **Доказательство** (копия дерева, первый `init` на чистой копии создал воркспейс):
  ```
  $ make destroy ENV=arm-article TF_WORKSPACE=htap-cdc44 AUTO_APPROVE=1
  TF_WORKSPACE=htap-cdc44 terraform -chdir=envs/arm-article destroy -auto-approve
  No changes. No objects need to be destroyed.
  Destroy complete! Resources: 0 destroyed.
  make destroy exit=0
  $ terraform workspace list   # htap-cdc44 существует и *выбран*, state пуст
  ```
  Это ровно тот сценарий, который `terraform/README.md:244-246` и раздел «Снос» не рассматривают:
  там предполагается, что `destroy` либо сносит стенд, либо падает.
- **Как исправить**: перед destroy проверять непустой state и подтверждать адрес:
  ```make
  destroy: init
	@n=$$(TF_WORKSPACE=$(TF_WORKSPACE) $(TF) -chdir=$(ENV_DIR) state list 2>/dev/null | wc -l | tr -d ' '); \
	if [ "$$n" = 0 ]; then echo "ERROR: workspace $(TF_WORKSPACE) has no state; nothing to destroy" >&2; exit 3; fi; \
	echo "destroying $$n resources of $(TF_WORKSPACE) in $(ENV_DIR)" >&2
  ```
  Плюс `terraform destroy` без состояния стоит считать ошибкой, а не успехом.

### TF-03 [высокий] `make output`/`make inventory` на пустом state: exit 0 и предупреждение вместо YAML

- **Файл**: `terraform/Makefile:92-96`; обещание обратного — `terraform/README.md:155-156`
  («шум `init` уходит в stderr, поэтому редирект чистый»).
- **Что не так**: `terraform output` при пустом state печатает **в stdout** рамку
  `Warning: No outputs found` (с ANSI-кодами) и завершается с кодом 0. Значит
  `make inventory > hosts.yml` создаёт файл из 559 байт предупреждения, `make`
  возвращает успех, а Ansible получает не YAML-инвентарь, а мусор — и падает уже
  на разборе или молча работает с пустым набором хостов. То же для `make output`.
- **Доказательство** (копия дерева, пустой воркспейс):
  ```
  $ make inventory ENV=arm-article TF_WORKSPACE=htap-cdc44 > /tmp/hosts-typo.yml
  make inventory exit=0
  $ wc -c < /tmp/hosts-typo.yml
         559
  $ head -1 /tmp/hosts-typo.yml | cat -v
  ^[[33m╷^[[0m            <- рамка Warning: No outputs found, а не all:/children:
  $ make output ENV=arm-article TF_WORKSPACE=newC > /tmp/out.txt; echo $?
  0                       # и те же 559 байт в stdout
  ```
- **Как исправить**: не полагаться на stdout `terraform output` как на файл. Варианты:
  (а) `make inventory` пишет через `ansible/inventory/from_terraform.py` (он падает
  громко: «terraform returned invalid JSON»), (б) проверять непустоту и наличие
  `children`, (в) `export NO_COLOR=1` и `set -o pipefail`, (г) в Makefile —
  `@out=$$(... output -raw ansible_hosts_yml) || exit 1; [ -n "$$out" ] || { echo ...; exit 1; }; printf '%s\n' "$$out"`.

### TF-04 [высокий] Потеря state: SG с фиксированным именем блокирует восстановление

- **Файл**: `modules/bench-cluster/main.tf:35-43` (`name = "${var.cluster}-sg"`),
  `terraform/README.md:286-290` (уникальность имени), `terraform/README.md:300-312`.
- **Что не так**: state — локальный файл (`envs/<shape>/terraform.tfstate.d/<ws>/`),
  бэкапа, версионирования и удалённого хранения по умолчанию нет. При потере state
  повторный `apply` сначала пытается создать SG с тем же именем: `InvalidGroup.Duplicate`
  (имя уникально в VPC), и падает вся операция. Документированный совет
  (`terraform/README.md:310-311`) — «смените `cluster` или снесите старый» — то есть предлагает
  оставить работающие машины без управления и завести дубли. Команд `terraform import`,
  `state rm`, `force-unlock` в README нет вообще (`grep` по `terraform/README.md`).
- **Доказательство**: чтение кода + `grep -n 'import\|force-unlock\|state rm'
  terraform/README.md` → только `state list` (строка 251). Сценарий воспроизводим
  логически: план при пустом state покажет `create` для SG и всех узлов (ошибка
  проявится только на apply, потому что проверка имени — на стороне API).
- **Как исправить**: добавить раздел «восстановление» в `terraform/README.md`:
  ```bash
  terraform -chdir=envs/arm-article import 'module.cluster.aws_security_group.cluster' sg-...
  terraform -chdir=envs/arm-article import 'module.cluster.aws_vpc_security_group_ingress_rule.ssh["203.0.113.10/32"]' sgr-...
  terraform -chdir=envs/arm-article import 'module.cluster.aws_instance.node["src"]' i-...
  terraform -chdir=envs/arm-article import 'module.cluster.aws_ebs_volume.extra["rep"]' vol-...
  ```
  (импорт правил SG — по `sgr-…`; проверено по докам провайдера; для тома-аттачмента
  id формата `device:volume:instance`); плюс `prevent_destroy` на SG как опция и
  `terraform force-unlock` для осиротевшего `.terraform.tfstate.lock.info`.

### TF-05 [высокий] Переезд на S3 переносит только `default`; state стендов остаётся в старом backend

- **Файл**: `terraform/Makefile:114-118` (`backend-s3`) и `120-124` (`backend-local`),
  `backends/local.backend.tf:9-13`, `backends/s3.hcl.example:6-15`.
- **Что не так**: локальный backend хранит состояние воркспейса в
  `envs/<shape>/terraform.tfstate.d/<workspace>/terraform.tfstate` (`workspace_dir` в
  backend-кэше = `null`, т.е. каталог относительно cwd). `terraform init -migrate-state`
  переносит **только state текущего (default) воркспейса** — а `make backend-s3` не
  выбирает воркспейс и не проверяет результат. Все реальные стенды живут в
  не-default воркспейсах, поэтому миграция для них — no-op: в S3 окажется пустой state,
  а следующий `make plan` предложит создать всё заново (и упадёт на имени SG, TF-04).
- **Доказательство** (локальный backend → другой локальный backend, аналог local→S3):
  ```
  # default: a.tfstate с ресурсом; ws1: terraform.tfstate.d/ws1/terraform.tfstate
  $ terraform init -migrate-state -force-copy   # текущий воркспейс = default
  $ find . -name '*tfstate*'
  ./a.tfstate  ./b.tfstate  ./terraform.tfstate.d/ws1/terraform.tfstate
  # b.tfstate.d/ws1 НЕ создан; если убрать старый каталог terraform.tfstate.d,
  # TF_WORKSPACE=ws1 terraform state list → "No state file was found!" (rc=1) — state не перенесён
  ```
  Второй `init -migrate-state` с `TF_WORKSPACE=ws1` тоже ничего не переносит
  (backend-кэш пишет `workspace_dir: null`, c.tfstate не появляется).
- **Как исправить**: не полагаться на `-migrate-state` в многовариантном сценарии:
  ```bash
  for ws in htap-cdc4 htap-cdc2; do
    TF_WORKSPACE=$ws terraform -chdir=envs/arm-article state pull > /tmp/$ws.tfstate
  done
  # переключить backend, затем для каждого воркспейса:
  for ws in ...; do TF_WORKSPACE=$ws terraform -chdir=... state push /tmp/$ws.tfstate; done
  ```
  и в `backend-s3` после миграции печатать `state list` по каждому воркспейсу
  (`make backend-s3` должен падать, если перенос пуст).
  Альтернатива для короткоживущих стендов: отказаться от воркспейсов и держать
  отдельный env-каталог на стенд (тогда `-migrate-state` ведёт себя предсказуемо).

### TF-25 [низкий] После упавшего apply остаётся сохранённый план

- **Файл**: `terraform/Makefile:83-86`: `rm -f $(PLAN)` выполняется только при успехе.
- **Что не так**: при падении apply план остаётся; повторный `make apply` применит
  старый план. Terraform обычно ответит «Saved plan is stale», но это лишний шаг,
  которого нет в README: после сбоя нужно `make clean-plan && make plan`.
- **Доказательство**: чтение Makefile; поведение `terraform apply <plan>` при
  изменившемся state — известная проверка Terraform, но в Makefile сценария нет.
- **Как исправить**: `rm -f $(PLAN)` в trap/на выходе (`@$(TF) ... apply ... || { rm -f $(PLAN); exit 1; }`),
  либо в README — обязательный `make clean-plan` перед повторным планом.

### TF-23 [низкий] Проверка после сноса смотрит не тот воркспейс

- **Файл**: `terraform/README.md:251` — `terraform -chdir=envs/arm-article state list`
  без `TF_WORKSPACE`.
- **Что не так**: воркспейс берётся из `.terraform/environment` (его пишут `workspace
  select/new`), а не из команды. На свежей копии файла нет → `terraform state list`
  печатает `No state file was found!` и rc=1 (это выглядит как «state потерян»);
  после работы с другим стендом — молча читает чужой воркспейс. Проверка «пусто для
  воркспейса» из README не выполняется.
- **Доказательство** (локально):
  ```
  $ terraform workspace new ws9 && TF_WORKSPACE=ws9 terraform apply ...
  $ rm .terraform/environment && terraform state list
  No state file was found!            # rc=1
  $ TF_WORKSPACE=ws9 terraform state list
  terraform_data.x
  ```
- **Как исправить**: в README — `TF_WORKSPACE=htap-cdc4 terraform -chdir=... state list`
  (и та же правка для проверки через `state pull | jq length`).

### Полу-применённое состояние: что делать (runbook, которого нет)

Порядок ресурсов: `aws_security_group` → правила SG → `aws_instance` → `aws_ebs_volume`
→ `aws_volume_attachment`. Реалистичные обрывы и лечение:

| Обрыв | Что в state | Действие |
|---|---|---|
| Нет прав/квоты на RunInstances, key pair не найден | SG + правила | устранить причину, `make plan && make apply` (доедет) |
| Apply убит (Ctrl-C, ssh) во время создания инстанса | инстанс может существовать без записи в state | `aws ec2 describe-instances --filters Name=tag:cluster,...`; либо терминировать, либо `terraform import` |
| `terraform.tfstate.lock.info` остался | блокировка | `terraform -chdir=... force-unlock <lock-id>` (в README не описано) |
| `apply` упал на середине после смены `cluster` | старые ресурсы + новые | сначала `make plan` и глазами: лишние `create` = признак потерянного state, не применять |
| Потерян state | пусто | импорт SG → правил → инстансов → томов (TF-04), иначе дубли и двойная стоимость |

## 3. Безопасность

### TF-09 [средний] Тома не шифруются

- **Файлы**: `modules/bench-cluster/main.tf:87-98` (`root_block_device`), `115-128`
  (`aws_ebs_volume`). `grep -rn 'encrypted\|kms' terraform/` → пусто.
- **Что не так**: и корневые, и дополнительные gp3-тома создаются без `encrypted = true`.
  Если в аккаунте не включено EBS-шифрование по умолчанию, данные стенда (MariaDB,
  binlog, дампы замеров) лежат на незашифрованных томах и в незашифрованных снапшотах.
  Для бенч-данных это не секрет, но политика «шифруем всё» ломается тихо; обнаружить
  это можно только через `aws ec2 describe-volumes --query 'Volumes[].Encrypted'`
- **Доказательство**: `grep` выше + аргументы ресурсов в `main.tf:87-98,115-128`.
- **Как исправить**: `encrypted = true` в `root_block_device` и `aws_ebs_volume`, при
  необходимости `kms_key_id` из переменной; либо `data`-проверка
  `aws_ebs_encryption_by_default` и падение плана, если шифрование выключено.

### TF-14 [средний] `ssh_cidrs`: защита от `0.0.0.0/0` обходится

- **Файл**: `modules/bench-cluster/variables.tf:51-54` (та же логика в
  `envs/*/variables.tf:50-53`), заявление — `terraform/README.md:62,73-77` и
  `modules/bench-cluster/README.md:9-12` («0.0.0.0/0 не бывает»).
- **Что не так**: проверка сравнивает **строку** с `"0.0.0.0/0"`. Любая запись того же
  диапазона другим способом проходит: `0.0.0.0/1` (половина интернета),
  `1.2.3.4/0` (канонизируется в `0.0.0.0/0`). Фактически SSH можно открыть миру, не
  нарушая валидацию, — то есть гарантия из README не выполняется.
- **Доказательство** (копия валидаций, `terraform plan -var 'ssh_cidrs=[...]'`):
  ```
  0.0.0.0/0        -> REJECTED (must not contain 0.0.0.0/0.)
  1.2.3.4/0        -> PASS
  0.0.0.0/1        -> PASS
  ::/0             -> REJECTED (valid IPv4 CIDR block.)
  203.0.113.10/32  -> PASS
  ```
- **Как исправить**: проверять нормализованный адрес и префикс, а не строку:
  ```hcl
  condition = alltrue([for cidr in var.ssh_cidrs : cidrhost(cidr, 0) != "0.0.0.0" && tonumber(split("/", cidr)[1]) >= 8])
  ```
  (минимум `/8` — уже осознанное решение; можно строже, например `/16`).

### TF-08 [средний] Нет IAM/SSM: единственный путь в стенд — SSH по публичному IP

- **Файлы**: `modules/bench-cluster/main.tf:72-113` (нет `iam_instance_profile`),
  `variables.tf:141-145` (`associate_public_ip = true` по умолчанию),
  `envs/*/outputs.tf:10` (fallback на private_ip в инвентаре).
- **Что не так**: `grep -rn 'aws_iam\|iam_instance_profile\|ssm' terraform/` → пусто.
  Значит: (а) при `associate_public_ip = false` стенд недостижим вообще — SSM и
  bastion отсутствуют, а инвентарь молча подставит приватный IP, недоступный с ноутбука;
  (б) при смене IP оператора (мобильный/динамический) доступ теряется на середине
  прогона, восстановление — только `apply` с новым `ssh_cidrs`; (в) ключ один на все
  машины, ротации и аудита доступа нет.
- **Доказательство**: grep + `outputs.tf:10` (`node.public_ip != "" ? node.public_ip : node.private_ip`) —
  проверка на «а дотянемся ли» отсутствует.
- **Как исправить**: `aws_iam_instance_profile` + `AmazonSSMManagedInstanceCore` и
  `ansible_connection: aws_ssm` как опция инвентаря; либо в README явно: «без
  публичного IP стенд недостижим, нужен VPN/bastion». В инвентаре — предупреждение,
  если у узла нет публичного IP.

### Остальное по безопасности (проверено, приемлемо или замечание)

- **3306 наружу закрыт**: в SG только 22/tcp с `ssh_cidrs` и `-1` внутри группы
  (`main.tf:47-63`). Доступ к MariaDB — только с узлов кластера/через SSH-туннель;
  это правильное решение, но означает, что ноутбучные скрипты, ходящие в 3306
  напрямую, работать не будут (в `bench/` и `docs/` это надо держать в голове).
- **Egress открыт** (`main.tf:65-70`) — для установки пакетов нужен; исходящий трафик
  не ограничен, для стенда с внешним миром это нормально.
- **IMDSv2 обязателен** (`main.tf:82-85`) — хорошо.
- **Публичный IPv4 у всех узлов** (`var.associate_public_ip`, default `true`) —
  машины видны из интернета на 22/tcp; это осознанно (SSH с ноутбука), но стоит
  денег (§4) и расширяет поверхность атаки. Альтернатива — SSM (TF-08).
- **`terraform.tfstate` и `*.tfplan`** лежат в рабочем дереве (gitignored) и содержат
  IP-адреса и id; секретов нет (ключ не передаётся). Права 0644 — на общей машине
  стоит `chmod 600` или S3 с шифрованием (§5).
- **Правила SG без тегов** (`main.tf:47-56`): `aws_vpc_security_group_ingress_rule`
  поддерживает `tags`, но они не заданы — мелочь для cost/audit-разметки.

## 4. Стоимость

### Что реально поднимается (us-east-1, on-demand, list price)

| Форма | Машины | Часы (compute) | gp3, GiB | Доп. IOPS | Доп. throughput |
|---|---|---|---|---|---|
| `arm-article` | 2 × m7g.2xlarge + m7g.xlarge | 0.8160 $/ч | 440 | 0 | 0 |
| `fast-x86` | m7i.8xlarge + r7a.2xlarge + m7i.4xlarge | 3.0278 $/ч | 800 | 2 × 13000 | 2 × 875 MB/s |
| `build` | c7i.8xlarge | 1.4280 $/ч | 300 | 3000 | 375 MB/s |
| `one-node` | m7i.8xlarge | 1.6128 $/ч | 200 | 0 | 0 |

Цены: m7i.8xlarge $1.6128 ([Vantage](https://instances.vantage.sh/aws/ec2/m7i.8xlarge)),
m7i.4xlarge $0.8064, r7a.2xlarge $0.6086, m7g.2xlarge $0.3264, m7g.xlarge $0.1632,
c7i.8xlarge $1.4280 (сверено с публичными прайс-листами на 2026-12-14; живой
Price List API не вызывался — SSO истёк). gp3: $0.08/GiB-мес, дополнительные IOPS
$0.005/IOPS-мес сверх 3000, дополнительный throughput $0.04/MB/s-мес сверх 125
([CloudBolt](https://www.cloudbolt.io/guide-to-aws-cost-optimization/aws-ebs-pricing/)).
Публичный IPv4 — $0.005/ч за адрес ([AWS](https://aws.amazon.com/blogs/aws/new-aws-public-ipv4-address-charge-public-ip-insights/)).

### Сколько это в час и в месяц (730 ч)

| Форма | compute, $/мес | диски (storage+IOPS+throughput), $/мес | IPv4, $/мес | Итого, $/ч | Итого, $/мес |
|---|---|---|---|---|---|
| `arm-article` | 596 | 35 | 11 | **0.879** | **642** |
| `fast-x86` | 2210 | 264 | 11 | **3.404** | **2485** |
| `build` | 1042 | 54 | 4 | **1.507** | **1100** |
| `one-node` | 1177 | 16 | 4 | **1.640** | **1197** |
| **все четыре** | 5025 | 369 | 30 | **7.43** | **5424** |

Для контекста: часовой прогон всех четырёх стендов — ~$7.4; восьмичасовой — ~$59;
забытый на месяц `fast-x86` — ~$2.5k, все четыре — ~$5.4k. План замеров
(`docs/CDC_APPLY_SPEED_AWS_PLAN.md:115`) предполагает все три стенда одновременно и
прогоны по 30 минут — то есть типичная сессия это единицы часов, а не месяцы; но
ничто в конфигурации не напоминает про снос.

### TF-10 [средний] Нет ограничителей стоимости

- **Файлы**: `modules/bench-cluster/main.tf:72-113` (нет
  `instance_initiated_shutdown_behavior`, нет срока жизни), `variables.tf:141-145`
  (публичный IP по умолчанию), `envs/*/terraform.tfvars` (16k IOPS на двух томах
  `fast-x86`).
- **Что не так**: нет ни одного механизма, который остановит стенд: ни TTL-тега и
  скрипта-уборщика, ни `instance_initiated_shutdown_behavior = "terminate"` (если
  машину погасить изнутри, EBS продолжает оплачиваться), ни AWS Budgets, ни
  `prevent_destroy` предупреждений в обратную сторону. Дорогие элементы поднимаются
  молча: 2 × 13 000 доп. IOPS = **$130/мес** только за IOPS, плюс $70/мес за
  throughput — это втрое больше, чем стоит само хранилище `fast-x86` ($64).
- **Доказательство**: расчёт выше; `grep` по `instance_initiated_shutdown_behavior`,
  `budget`, `prevent_destroy` по `terraform/` → пусто.
- **Как исправить**: (1) тег `ttl`/`expires_at` и cron/скрипт `scripts/tf-sweep.sh`,
  который сносит стенды старше N часов; (2) `instance_initiated_shutdown_behavior =
  "terminate"` для бенч-форм; (3) `AWS Budgets` на тег `project=cdc-bench`;
  (4) в README — таблица «сколько стоит форма в час» (её сейчас нет).

Про «случайно большие машины»: в рабочих формах больших машин нет — максимум
`m7i.8xlarge` (32 vCPU), и это осознанный выбор плана (`one-node` — «много ядер на
медленном диске», `fast-x86` — источник). Опасность в другом: архивные tfvars
(`envs/archive/cdc-limits2-big.tfvars`, `cdc-as3-big.tfvars`) содержат `m7i.24xlarge`
($4.8384/ч) и `r7a.4xlarge`; они не подключены к конфигам, но копируются в рабочие
формы по инструкции `envs/archive/README.md:37-48` — если скопировать и не заметить,
счёт вырастет втрое.

## 5. Воспроизводимость

### TF-11 [средний] Четыре плавающих входа: провайдер, Terraform, AMI, тег воркспейса

- **Файлы**: `modules/bench-cluster/versions.tf:5-8` и `envs/*/main.tf:4-9`
  (`version = "~> 5.40"`); `terraform/.gitignore:9-11` (lock-файл игнорируется);
  `.github/workflows/ci.yml:33-36` (`hashicorp/setup-terraform@v3` без
  `terraform_version`); `envs/*/main.tf:41-71` (`most_recent = true`);
  `envs/*/main.tf:20-29` (`workspace = terraform.workspace` в `default_tags`).
- **Что не так**: `~> 5.40` — это диапазон `>=5.40,<6.0`, то есть любой 5.x (сейчас
  локально 5.100.0). Lock-файл не коммитится, поэтому у двух операторов/двух машин
  будут разные версии провайдера и разное поведение при полном совпадении конфига.
  Terraform CLI в CI не закреплён («latest» на момент запуска; локально 1.9.3, при
  этом уже вышла 1.17.3 — предупреждение самого terraform). AMI `most_recent` меняется
  при каждом релизе Canonical, а `ignore_changes = [ami]` скрывает это от plan —
  значит, новый узел, добавленный/заменённый позже, получит другой образ, чем соседи
  по стенду (и другие цифры замеров).
- **Доказательство**: `git ls-files terraform | grep lock` → пусто;
  `envs/arm-article/.terraform.lock.hcl` существует только локально (5.100.0);
  `terraform version` → v1.9.3 + сообщение «latest 1.17.3»;
  `terraform/.gitignore:11` — `.terraform.lock.hcl`.
- **Как исправить**: (1) коммитить один `.terraform.lock.hcl` (у env одинаковый
  набор провайдера — разумно держать один общий корень или один lock в `backends/`,
  но git-путь для lock должен быть явный); (2) `terraform_version: 1.9.3` в CI;
  (3) `required_version = "~> 1.9.0"` вместо `>= 1.5.0` (или указать проверенную
  линейку); (4) в README — «для серии замеров пиньте `ami_id` в `local.auto.tfvars`»
  (сейчас это есть, строка 79-82, но не обязательно и легко забыть).

### TF-12 [средний] CI не валидирует Terraform

- **Файл**: `.github/workflows/ci.yml:75-79` — job `checks` выполняет только
  `./scripts/check-secrets.sh` и `./scripts/check-repo.sh`. В `check-repo.sh:104-125`
  только `terraform fmt -check`; `init -backend=false` + `validate` живут в
  `tests/tf.sh` (suite `tf`), который CI не запускает (`grep smoke ci.yml` → пусто).
- **Что не так**: сломанная ссылка в модуле, неверный тип переменной или невалидный
  HCL пройдут CI зелёными: проверяется только форматирование. `terraform validate`
  ловит такие ошибки без AWS и без сети (после `init -backend=false`).
- **Доказательство**: чтение workflow и скриптов; `make check` (fmt+validate) в CI не
  вызывается; `tests/tf.sh:95-123` умеет SKIP при недоступном registry — это ровно
  то, что нужно CI.
- **Как исправить**: добавить шаг `bash tests/smoke.sh tf` (или `make check`) в
  `ci.yml`; провайдер уже скачивается в job (setup-terraform), кэш — `TF_PLUGIN_CACHE_DIR`.

### TF-20 [низкий] `ignore_changes = [ami, user_data]`

- **Файл**: `modules/bench-cluster/main.tf:106-112`, обещание —
  `modules/bench-cluster/README.md:18-19`.
- **Что не так**: `user_data` в модуле не задаётся нигде — строка мёртвая (и вводит
  в заблуждение: кажется, что user_data управляется). Игнор `ami` — сознательное
  решение, но его следствие (узлы одного стенда, созданные в разное время, на разных
  образах) в README не описано.
- **Доказательство**: `grep -n user_data terraform/` → только `main.tf:111`.
- **Как исправить**: убрать `user_data` из `ignore_changes`; в README — «для серии
  замеров пиньте AMI, иначе замена одного узла приносит другой OS-патч».

### TF-26 [низкий] `make validate` сеет `.terraform*` в дереве и качает провайдера 4 раза

- **Файл**: `terraform/Makefile:104-110`.
- **Что не так**: `init -backend=false` выполняется в каждом env-каталоге без
  `TF_PLUGIN_CACHE_DIR`, поэтому в `terraform/envs/*/.terraform` появляется по копии
  провайдера (~600 МБ на env по факту в `envs/arm-article/.terraform`), плюс
  `.terraform.lock.hcl` в каждом каталоге. Каталоги gitignored, но диск и время
  тратятся; `tests/tf.sh:55-64` делает правильно — приватный общий кэш на прогон.
- **Доказательство**: `du -sh 648M terraform/envs/arm-article/.terraform`;
  `tests/tf.sh` использует `TF_PLUGIN_CACHE_DIR`.
- **Как исправить**: `export TF_PLUGIN_CACHE_DIR ?= $(CURDIR)/.plugin-cache` в Makefile
  или валидировать один env (остальные идентичны по `main.tf/variables.tf/outputs.tf`, что
  подтверждено хешами) + модуль.

### TF-17 [средний] План замеров ссылается на удалённые файлы и старый layout

- **Файл**: `docs/CDC_APPLY_SPEED_AWS_PLAN.md:81` (`terraform apply -var-file=cdc-limits4-arm.tfvars`),
  `:91` (`-var-file=cdc-limits2-r7a.tfvars`), `:70` (`-var-file=cdc-as1.tfvars`).
- **Что не так**: после rework этих файлов в `terraform/` нет — формы лежат в
  `envs/<shape>/terraform.tfvars`, а исторические имена переехали в `envs/archive/`
  (`envs/archive/README.md:9-12`). Команда из плана падает с `no such file`; оператор
  начинает импровизировать (и, судя по `git log`, так и было: старые цифры снимались
  ещё плоским конфигом).
- **Доказательство**: `ls terraform/cdc-limits4-arm.tfvars` → нет; `git ls-files` → нет.
- **Как исправить**: переписать шаги плана на `make plan ENV=arm-article
  TF_WORKSPACE=htap-cdc4` и сослаться на `terraform/README.md`; или добавить в
  `envs/archive/README.md` явную миграционную таблицу «старый tfvars → ENV»
  (частично есть, но в самом плане нет).

### Дрейф между четырьмя env-каталогами

`main.tf`, `variables.tf`, `outputs.tf`, `backend.tf` в четырёх env идентичны
(проверено md5), то есть это копия модуля-обвязки ×4. Любая правка (например, фикс
TF-14) должна быть внесена 4 раза вручную, и расхождение не заметит ни один тест.
Стоит либо оставить один env-каталог с параметром формы, либо добавить тест
«хеши `main.tf/variables.tf/outputs.tf` во всех env совпадают» (5 строк в
`tests/tf.sh`).

## 6. Output → инвентарь Ansible и что будет, если output пустой

### Как это устроено сейчас

1. `envs/<shape>/outputs.tf:77-85` отдаёт `ansible_inventory` (объект) и
   `ansible_hosts_yml` (`yamlencode` того же объекта).
2. `terraform/Makefile:95-96` (`make inventory`) печатает `terraform output -raw
   ansible_hosts_yml` в **stdout** — предполагается `... > hosts.yml`
   (`terraform/README.md:148-153`).
3. Параллельно есть второй путь: `ansible/inventory/from_terraform.py` читает
   `terraform output -json`, предпочитает `ansible_hosts_yml`, проверяет группы и
   атомарно пишет `ansible/inventories/aws/hosts.yml`.
4. Корневой `Makefile:66-68` (`make inventory`) вызывает **не тот путь** (TF-13).

### TF-03 (см. §2) — пустой state: успех и мусор вместо YAML

Это главный ответ на вопрос: если output пустой, `make inventory` возвращает **0** и
пишет в файл 559 байт ANSI-предупреждения. Дальше `ansible-playbook -i hosts.yml`
падает на разборе YAML (или, если файл перезаписан частично, работает с пустым
инвентарём). Проверено, см. §2.

### TF-13 [средний] Корневой `Makefile` — второй фасад: неверный путь к генератору и опасные дефолты

- **Файл**: `Makefile:7-8` (дефолты `ENV=arm-article`, `TF_WORKSPACE=htap-cdc4`),
  `:53-56` (`plan` без сохранения плана и с `curl -4 -s ifconfig.me` в `-var`),
  `:58-60` (`apply` без saved plan), `:62-64` (`destroy` без `ssh_cidrs`),
  `:66-68` (`inventory`).
- **Что не так**:
  1. `inventory` ссылается на `../../inventory/from_terraform.py` — такого каталога нет
     (генератор в `ansible/inventory/`), поэтому цель падает; но **редирект `>` уже
     обрезал** `ansible/inventories/aws/hosts.yml`, то есть предыдущий рабочий инвентарь
     уничтожен, а следующий `ansible-playbook` получит пустой файл.
  2. Пара дефолтов `ENV=arm-article` / `TF_WORKSPACE=htap-cdc4` разъезжается, а
     `terraform/Makefile` требует их как пару. Стенд идентифицируется **парой**
     (каталог env, воркспейс), и ничего не проверяет, что `cluster` из tfvars совпадает
     с именем воркспейса. Сценарий: `make apply ENV=fast-x86` (забыли
     `TF_WORKSPACE=htap-cdc2`) поднимет `htap-cdc2` в воркспейсе `htap-cdc4`; теги и
     выход `workspace` будут врать, а последующий «правильный»
     `make plan ENV=fast-x86 TF_WORKSPACE=htap-cdc2` увидит пустой state и попытается
     создать второй такой же стенд — и упадёт на `InvalidGroup.Duplicate` (SG
     `htap-cdc2-sg` уже в VPC). Обратный эффект: `make destroy ENV=fast-x86` по
     дефолтному воркспейсу снесёт не тот стенд или, если стенд в другом воркспейсе,
     вернёт «0 destroyed» (TF-02).
  3. `apply` корневого Makefile не требует сохранённого плана и не передаёт `key_name`
     (`make plan` — тоже), то есть либо интерактивный вопрос, либо ошибка;
     `destroy` не передаёт `ssh_cidrs` → «No value for required variable».
  4. `curl ifconfig.me` в `plan`: без сети/с прокси получится `ssh_cidrs=["/32"]` и
     невнятная ошибка валидации; IP за спиной NAT/прокси может быть не тот.
- **Доказательство**: `test -f terraform/inventory/from_terraform.py` → нет;
  нормализация путей из каталога `terraform/envs/arm-article` даёт
  `terraform/inventory/from_terraform.py` (не существует); дефолты — строки 7-8.
- **Как исправить**: оставить один вход (`terraform/Makefile`) и превратить корневые
  цели в обёртки:
  ```make
  plan: ; $(MAKE) -C terraform plan ENV=$(ENV) TF_WORKSPACE=$(TF_WORKSPACE)
  inventory: ; $(MAKE) -C terraform inventory ENV=$(ENV) TF_WORKSPACE=$(TF_WORKSPACE) > $(INVENTORY)
  ```
  с обязательными `ENV`/`TF_WORKSPACE` (без дефолтов) и без `curl`.

### TF-15 [средний] Инвентарь для `build`/`one-node` не генерируется

- **Файл**: `ansible/inventory/from_terraform.py:31` — `REQUIRED_GROUPS = ("source",
  "replica", "client")`, проверка на `:208-218`; роли заданы в
  `envs/build/terraform.tfvars:26` (`role = "build"`) и
  `envs/one-node/terraform.tfvars:26` (`role = "bench"`).
- **Что не так**: генератор по умолчанию требует наличие всех трёх групп, поэтому для
  однохостовых форм он падает, хотя инвентарь валиден. Обход `--allow-missing-groups`
  нигде не описан в `terraform/README.md` (и корневой Makefile его не передаёт).
- **Доказательство** (реальный запуск генератора с подставным `terraform`, дающим
  вывод ровно в формате `envs/*/outputs.tf`):
  ```
  $ FAKE_SHAPE=one-node python3 ansible/inventory/from_terraform.py --tf-dir /tmp \
      --terraform /tmp/fake-tf/terraform --stdout
  inventory from terraform has no 'source' group; check the roles in terraform/envs/<env>/terraform.tfvars
  exit=1
  $ ... --allow-missing-groups            → exit=0, YAML с группой bench
  $ FAKE_SHAPE=arm-article ...            → exit=0 (source/replica/client на месте)
  ```
- **Как исправить**: либо требовать группы в зависимости от формы (`--env`), либо
  разрешать формы без source/replica (`--allow-missing-groups` по умолчанию для
  `one-node`/`build`), либо дополнить `REQUIRED_GROUPS` значениями `build`/`bench`
  и проверять только непустоту `children`.

### TF-22 [низкий] Команда JSON-инвентаря из README не работает без воркспейса

- **Файл**: `terraform/README.md:159` — `terraform -chdir=envs/arm-article output -json ansible_inventory`.
- **Что не так**: воркспейс не указан → читается `default` (пустой) → ошибка. В отличие
  от `-raw`-варианта, `-json <имя>` падает громко, но команда в README всё равно
  нерабочая; `TF_WORKSPACE` в примере нет, а Makefile его требует.
- **Доказательство**:
  ```
  $ env -u TF_WORKSPACE terraform -chdir=envs/arm-article output -json ansible_inventory
  Error: Output "ansible_inventory" not found        (exit=1)
  ```
- **Как исправить**: `TF_WORKSPACE=htap-cdc4 terraform -chdir=envs/arm-article output -json ansible_inventory`
  или `make output ENV=arm-article TF_WORKSPACE=htap-cdc4`.

### TF-24 [низкий] Инвентарь может попасть в git

- **Файл**: `terraform/README.md:192-194` предлагает класть файл в
  `../ansible/inventories/arm-article/hosts.yml`.
- **Что не так**: игнорируется только `ansible/inventories/aws/hosts.yml`
  (`ansible/inventories/aws/.gitignore:2`) и `terraform/hosts*.yml`
  (`terraform/.gitignore:17-19`). Путь `ansible/inventories/<shape>/hosts.yml` **не**
  игнорируется (проверено `git check-ignore`) → `git add -A` закоммитит публичные
  IP-адреса стенда и путь к приватному ключу (`ansible_ssh_private_key_file`).
- **Доказательство**:
  ```
  $ git check-ignore -v ansible/inventories/aws/hosts.yml
  ansible/inventories/aws/.gitignore:2:hosts.yml   ...
  $ git check-ignore -v ansible/inventories/arm-article/hosts.yml
  (пусто) — не игнорируется
  ```
- **Как исправить**: добавить в корневой `.gitignore` `ansible/inventories/*/hosts.yml`
  (кроме `!hosts.example.yml`) или переписать README на путь, который уже игнорируется.

### Сопутствующие мелочи инвентаря

- **TF-19** `envs/*/outputs.tf:28-31`: `all.vars.az = var.az` — при заданном
  `subnet_id` фактическая зона берётся из подсети (`main.tf:9`), а инвентарь
  продолжает писать `var.az`. Разъезд тихий; лечится `node.availability_zone`
  (он уже есть в выходе модуля, `modules/bench-cluster/outputs.tf:10`).
- Инвентарь не содержит имени воркспейса, поэтому два сгенерированных файла от разных
  стендов неразличимы; после `stop/start` без EIP адреса меняются, а файл остаётся
  старым (нужен повторный `make inventory`, это нигде не сказано).
- `role` как host-var (`source`/`replica`/`client`) в Ansible не зарезервирован, но
  имена групп и имена хостов совпадают (`src`/`rep`/`cli`) — работает, просто учтите
  при написании `hosts:` в плейбуках.

## 7. Модуль: остальные замечания

### TF-06 [средний] Нет валидации связки gp3: «IOPS ≤ 500×GiB» и «throughput ≤ 0.25×IOPS»

- **Файл**: `modules/bench-cluster/variables.tf:87-95` (корневые тома) и `:113-121`
  (доп. тома).
- **Что не так**: проверяются только независимые диапазоны (size 1–16384, IOPS
  3000–16000, throughput 125–1000). AWS же ограничивает **отношения**: до 500
  дополнительных IOPS на GiB и до 0.25 MiB/s на IOPS
  ([EBS docs](https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html):
  «…at a ratio of 500 IOPS per GiB of volume size», «…at a ratio of 0.25 MiB/s per
  provisioned IOPS»). Комбинации, проходящие валидацию модуля, но невалидные для
  AWS: `size 20` + `iops 16000` (20 × 500 = 10000 < 16000), `size 1` + `iops 3000`
  (500 < 3000), `iops 3000` + `throughput 1000` (3000 × 0.25 = 750 < 1000) — такие
  значения проходят `terraform validate` и падают уже на apply.
- **Доказательство**: цитаты AWS выше; текущие формы все укладываются (500 GiB/16000,
  200/16000, 40/3000, 300/6000 — проверено арифметикой), поэтому дефект проявится
  только на новой форме или ресайзе из архива; расчёты см. в §4.
- **Как исправить**:
  ```hcl
  node.volume_iops <= node.volume_size * 500 &&
  node.volume_throughput <= node.volume_iops * 0.25
  ```
  (и то же для `extra_volumes`).

### TF-07 [средний] `subnet_id` без `vpc_id`: SG создаётся в default VPC

- **Файл**: `modules/bench-cluster/main.tf:4` (VPC по умолчанию), `:38`
  (`vpc_id = local.vpc_id` у SG), `:78` (инстанс в `local.subnet_id`);
  `terraform/README.md:36-37` и `modules/bench-cluster/README.md:24-27` подают
  `vpc_id`/`subnet_id` как независимые опции.
- **Что не так**: если задан только `subnet_id` (а `vpc_id` — null), SG уходит в
  **default VPC**, а инстанс — в указанную подсеть. В чужой VPC это
  `InvalidParameter: security group and subnet belong to different networks`; если
  default VPC в аккаунте нет — падение на `data.aws_vpc.default[0]` ещё до создания
  чего-либо, хотя подсеть оператор указал явно.
- **Доказательство**: чтение кода: `local.vpc_id` не зависит от `var.subnet_id`;
  `data.aws_vpc.default` включается при `var.vpc_id == null` (строки 12-15).
- **Как исправить**: выводить VPC из подсети, когда она задана:
  ```hcl
  vpc_id = var.vpc_id != null ? var.vpc_id : (var.subnet_id != null ? data.aws_subnet.selected.vpc_id : data.aws_vpc.default[0].id)
  ```
  либо требовать `vpc_id` при заданном `subnet_id` (validation в переменных).

### TF-18 [низкий] `az` не привязан к региону, а пустая выборка подсетей даёт `Invalid index`

- **Файл**: `modules/bench-cluster/main.tf:5` (`sort(data.aws_subnets.in_az[0].ids)[0]`),
  `:17-29` (фильтр по `var.az`), `envs/*/variables.tf:11-21` (дефолты `region`/
  `az` независимы).
- **Что не так**: при `region = eu-west-1` и оставшемся `az = us-east-1a` (или если
  в AZ нет подсети) список пуст, и Terraform падает с `Invalid index` — сообщение не
  говорит, что не так. `terraform/README.md:308-309` честно предупреждает об ошибке, но не даёт
  проверки заранее.
- **Доказательство**: чтение кода; `terraform validate` такое не ловит (значения
  неизвестны до plan).
- **Как исправить**: validation `can(regex("^${var.region}-", var.az))` в env и
  `one(data.aws_subnets.in_az[0].ids)` + `precondition` с текстом «нет подсети в AZ X
  региона Y; задайте subnet_id или другую AZ».

### TF-21 [низкий] `extra_volumes` — путь, которого никто не использует

- **Файл**: `modules/bench-cluster/main.tf:115-136`; документация —
  `modules/bench-cluster/README.md:20-22,63` и `terraform/README.md:66`.
- **Что не так**: ни одна рабочая форма не задаёт `extra_volumes` (есть только в
  архивном `envs/archive/cdc-as5.tfvars`), ни одна ansible-роль не форматирует и не
  монтирует добавочный том: `grep -rn 'sdf\|nvme1n1\|mkfs\|extra_volumes'` по
  `ansible/ terraform/ scripts/` не находит обработки, кроме исторического
  `measure/threads_rerun2/setup5b.sh`, который ищет диск **по размеру** через
  `lsblk` (потому что на Nitro `/dev/sdf` виден как `/dev/nvme1n1`). То есть ресурс
  создаётся, оплачивается и остаётся пустым.
- **Доказательство**: grep выше + отсутствие `extra_volumes` в `envs/*/terraform.tfvars`.
- **Как исправить**: либо убрать ресурсы до первого реального использования, либо
  добавить в роль шаг «найти том по `volume-id` из тега, `mkfs`, `mount`» и описать,
  что имя устройства на Nitro не совпадает с `/dev/sdf`.

## 8. Что проверено и подтвердилось

- **Синтаксис и типы**: `terraform fmt -check -recursive` → rc=0; `terraform
  -chdir=envs/arm-article init -backend=false && validate` → `Success!`.
- **Обязательные переменные без дефолтов** (`ssh_cidrs`, `key_name`): действительно
  нет дефолтов ни в env, ни в модуле (`envs/*/variables.tf:36-66`,
  `modules/bench-cluster/variables.tf:27-55`); `plan` без них падает до AWS.
- **`make plan`/`apply` дисциплина**: `apply` без сохранённого плана падает с
  подсказкой (`terraform/Makefile:84`), `-auto-approve` по умолчанию нет — проверено
  запуском: `make apply ENV=arm-article TF_WORKSPACE=newC` →
  `ERROR: no saved plan for workspace newC; run make plan ... first`, exit 2.
- **IMDSv2 обязателен** (`http_tokens = "required"`, `main.tf:84`).
- **3306 наружу не открыт**: в SG только 22/tcp по `ssh_cidrs` и `-1` внутри группы.
- **Валидация узлов**: уникальность ролей, формат роли, диапазоны gp3 — на текущих
  формах проходят; `0.0.0.0/0` и IPv6 в `ssh_cidrs` отклоняются (но см. TF-14 про
  `/1` и `/0`).
- **Lock-файл провайдера** теперь игнорируется (`terraform/.gitignore:11`,
  `git check-ignore` подтверждает) — прошлое замечание T11 закрыто, но само решение
  (не коммитить lock) даёт дрейф версий, см. TF-11.
- **`tests/tf.sh`** корректно изолирован: копия дерева в tmp, удаление
  `.terraform`/state/lock, приватный `TF_PLUGIN_CACHE_DIR`, `unset TF_WORKSPACE`, SKIP
  при недоступном registry — сам тест AWS не трогает.
- **Четыре env идентичны** по `main.tf`/`variables.tf`/`outputs.tf` (md5), поэтому
  замечания по этим файлам относятся ко всем формам сразу.
- **Стоимость посчитана** по публичным ценам (таблица §4) и сходится с составом
  tfvars; «случайно большой машины» в рабочих формах нет (максимум 32 vCPU у
  `m7i.8xlarge`, осознанно).

## 9. Приоритетный план исправлений

1. **TF-01 + TF-02** (make: снять `TF_WORKSPACE` для `init`; guard непустого state в
   `destroy`) — самые дешёвые правки с максимальным эффектом: без них операции
   «второй стенд» и «снос» врут.
2. **TF-03 + TF-13 + TF-15** (инвентарь: не писать warning в файл, один вход, группы
   по форме) — иначе Ansible молча работает не с тем стендом.
3. **TF-05 + TF-04** (backend/state: перенос по воркспейсам, runbook import) —
   предотвращает дубли ресурсов и двойную стоимость.
4. **TF-11 + TF-12** (lock/версии/CI validate) — воспроизводимость и защита от
   регрессий в модуле.
5. **TF-09, TF-14, TF-08, TF-10** — безопасность и стоимость.
6. **TF-06, TF-07, TF-16, TF-17, TF-18..TF-26** — по мере правок конфигурации и
   документации.

## 10. Ограничения этого ревью

- Живой AWS не вызывался: SSO-токен истёк (`ExpiredToken`), поэтому не проверены
  фактические квоты аккаунта, наличие default VPC/подсетей в `us-east-1c`, key pairs и
  доступность `m7g`/`m7i`/`r7a`/`c7i` в этой AZ. Всё это — из кода и документации AWS.
- Цены — публичные list-price на 2026-12-14, без скидок/RI/Spot; фактический счёт
  может отличаться (регион, скидки аккаунта).
- Проверки выполнялись на копиях дерева в `/tmp`; репозиторий не изменялся.
- Ansible/deploy/локальный стенд — вне scope (другие ревьюеры); учтены только в части
  «terraform output → инвентарь».
