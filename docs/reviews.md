# Независимые ревью: архив

Каждый раздел — отчёт отдельного ревью, как он был написан. Найденные проблемы исправлены; что именно — в истории коммитов, а не здесь. Новые ревью в этот файл дописываются разделом, отдельные файлы не заводятся.

| отчёт | о чём |
|---|---|
| `2026-12-13-pre-bench-review.md` | Ревью инфраструктуры перед замерами (pre-bench) |
| `ansible-review.md` | Ревью Ansible-слоя (`ansible/`) |
| `bench-fixes-review.md` | Ревью фиксов харнесса `bench/` после `de0d5c1` |
| `bench-harness-review.md` | Ревью харнесса `bench/` (CDC apply + ProxySQL) |
| `branching-harness-review.md` | Ревью харнесса `bench/branching` (ветвление MariaDB на CoW-снапшотах) |
| `docs-consistency-review.md` | Сверка документации с кодом (docs consistency review) |
| `docs-fixes-applied.md` | Документация: что исправлено по сверке (docs consistency review) |
| `final-fixes-review.md` | Ревью финальных фиксов: `86b5bf5`, `56636f3`, `ecea325`, `c9c4e9a` |
| `gpu-harness-review.md` | Ревью харнесса GPU-замера `liqlos/duckdb-gpu-bench` |
| `local-stand-review.md` | Ревью локального стенда (`local/`) |
| `measure-code-review.md` | Ревью: код измерения после правок по ревью статистики |
| `paired-design-review.md` | Ревью: парный A/B-драйвер и методика `bench/paired_ab.py` |
| `perf-optimizations.md` | Отчёт: скорость и точность локальных замеров (`bench/`, `local/`, настройки стека) |
| `plan-vs-reality.md` | План работ против фактического состояния |
| `pr24-code.md` | Ревью кода PR #24 (`cdc-apply-speed`): CDC apply-путь, stage-счётчики, vacuum |
| `pr24-commits.md` | Ревью гигиены коммитов PR #24 (`cdc-apply-speed`) |
| `pr24-merge.md` | PR #24 `cdc-apply-speed` → `foundry`: готовность к мержу и совместимость |
| `security-review.md` | Security review: cdc-bench-infra и локальный стенд |
| `terraform-review.md` | Terraform: ревью |

## Ревью инфраструктуры перед замерами (pre-bench)

> Источник: `docs/reviews/2026-12-13-pre-bench-review.md`

> **Статус на 2026-12-14.** Это снимок 2026-12-13; часть замечаний уже
> закрыта. Проверено по дереву: A1 (`regex_search` в
> `cdc_plugin/tasks/position.yml`) — исправлено; L1 (конфигов
> `99-local-*.cnf` не было в git) — исправлено, оба файла в индексе и
> исключены из правила `*.cnf`; H1-аналог (лока харнесса не было) —
> исправлено в `bench/lib/common.sh`. Остаются открытыми: A2 (ключ TLS
> `0600 root:root` в `common/tasks/tls.yml`), A11 (`vars_prompt`
> вычисляется и в check mode — текст `ansible/README.md` поправлен,
> комментарий в `_secrets.yml` ещё нет) и M1–M3 (имена счётчиков сведены
> только на стороне харнесса: `bench/` понимает оба набора имён, роли
> по-прежнему используют `pending_records`/`received`).

- Дата: 2026-12-13
- Репозиторий: `cdc-bench-infra`, ветка `main`
- Что смотрели: HEAD `4ce6fec` **плюс незакоммиченная правка** рабочего дерева (`local/compose.yaml`, `local/images/mariadb/Dockerfile` — добавлена стадия `analytics-pair`). Ревью относится к рабочему дереву, а не к коммиту: часть выводов ниже применима только к этой правке.
- Режим: статические проверки, без запуска docker, БД и AWS. Всё, что требует живого стенда, помечено как гипотеза с указанием, чем её проверить.
- **Рабочее дерево редактируется параллельно.** Пока шло ревью, другой агент переписал `local/up.sh`, `local/status.sh`, `local/check-routing.sh` (режим `--pair`, проверка sha256 модулей), добавил `bench/`, `docs/bench-methodology.md` и `docs/local-stand.md`. Всё это не закоммичено и в ревью не входит, кроме прямых замечаний ниже: номера строк в `local/*.sh` соответствуют состоянию на момент проверки и могут сдвинуться.

## Как проверялось

| Проверка | Команда | Результат |
|---|---|---|
| Формат Terraform | `terraform fmt -check -recursive terraform/` | rc=0 |
| Валидация Terraform | `terraform -chdir=envs/arm-article validate` | `Success! The configuration is valid.` |
| Ansible syntax | `ansible-playbook --syntax-check` для всех 7 плейбуков с `inventories/test/hosts.yml` | все OK |
| Баг шаблонов Jinja | воспроизведение `position.yml` на `ansible-core 2.20.5` | падение, см. A1 |
| Снятие ложных срабатываний | прочитан код `module_utils` из `ansible.mysql 5.2.1` | `priv`-строка с `/` валидна; `update_password: always` даёт `changed=0` на повторном прогоне — **не дефекты**, в отчёт не попали |

**Как читать ссылки на файлы.** Пути ролей даны от `ansible/roles/` (например `cdc_plugin/tasks/position.yml`), пути `playbooks/…` и `group_vars/…` — от `ansible/`, пути `modules/…` и `envs/…` — от `terraform/`, всё остальное — от корня репозитория. `files/…` внутри строки таблицы означает `files/` той роли, о которой идёт речь в этой же строке.

Сводка: **5 блокеров, 32 major, 25 minor**. Пять пунктов, без которых прогон либо не встанет, либо даст неверные числа: A1, A2, L1, B1, B2; сразу за ними M1, M2, M3 и M5, из-за которых числа будут несравнимы даже на поднявшемся стенде.

---

## 1. Terraform

### Сводная таблица

| ID | Severity | Где | Суть |
|---|---|---|---|
| T1 | major | `terraform/Makefile:83-90`, `envs/arm-article/variables.tf:36-66` | `destroy` требует те же operator-переменные, что `apply`, и не работает неинтерактивно |
| T2 | major | `Makefile:53-64` (корень) | второй, противоречащий вход в Terraform: без saved plan, `ssh_cidrs` из `curl`, опасные дефолты |
| T3 | major | `Makefile:68` (корень) | `make inventory` ссылается на несуществующий скрипт |
| T4 | major | `terraform/Makefile:77-78`, `modules/bench-cluster/main.tf:35-43` | опечатка в `TF_WORKSPACE` создаёт пустой воркспейс и полу-применённый стенд; выхода из состояния нет в документации |
| T5 | major | `terraform/Makefile:80-86` | после упавшего `apply` остаётся устаревший план; повторный `apply` применяет его |
| T6 | minor | `modules/bench-cluster/main.tf:106-112` | `ignore_changes` содержит `user_data`, которого у ресурса нет (мёртвая настройка) |
| T7 | minor | `modules/bench-cluster/main.tf:115-136` | `extra_volumes` создаются и аттачатся, но нигде не форматируются, не монтируются и не используются |
| T8 | minor | `modules/bench-cluster/main.tf:5,17-29` | при пустой выборке подсетей — `Invalid index` вместо понятной ошибки |
| T9 | minor | `modules/bench-cluster/main.tf:47-113` | инстанс не ждёт SG-правил: первые секунды после `apply` SSH может быть закрыт |
| T10 | minor | `envs/arm-article/backend.tf:9-13` | локальный backend без описания восстановления после stale-lock |
| T11 | minor | `.gitignore`, `terraform/README.md:297` | политика lock-файлов заявлена, но единственный `.terraform.lock.hcl` не игнорируется и разъехался по env |
| T12 | minor | `envs/{arm-article,fast-x86,build,one-node}` | четыре байт-в-байт копии `main.tf`/`variables.tf`/`outputs.tf` (`diff` пуст) — правка нужна в 4 местах |

### Детали

**T1. `destroy` требует переменных создания и не годится для автоматики.**
`ssh_cidrs` и `key_name` объявлены без дефолтов (`terraform/envs/arm-article/variables.tf:36-66`, `modules/bench-cluster/variables.tf:27,37`), а конфиг вычисляется и при `destroy`:

```makefile
destroy: init
	TF_WORKSPACE=$(TF_WORKSPACE) $(TF) -chdir=$(ENV_DIR) destroy $(VARS) $(APPROVE)
```

`VARS` наполняется только из `KEY_NAME`/`SSH_CIDRS`/`AMI_ID` (`terraform/Makefile:25-34`), `-input=false` не передаётся. Последствия: (а) в CI с `AUTO_APPROVE=1` команда встанет на вопросе про обязательную переменную; (б) оператор, у которого не сохранены `local.auto.tfvars`, обязан вручную вспомнить оба значения, чтобы просто снести стенд.

Как исправить: дать `ssh_cidrs` и `key_name` дефолты, не влияющие на destroy (например `["127.0.0.1/32"]` и `placeholder`), а использование дефолта запретить `precondition` на `aws_instance`; либо сделать отдельную цель сноса, которая не передаёт `-var` и добавляет `-input=false`.

**T2. Корневой `Makefile` — второй, несовместимый фасад Terraform.**

```makefile
ENV ?= arm-article
TF_WORKSPACE ?= htap-cdc4
plan:  cd $(TERRAFORM_DIR) && ... terraform plan -var-file=terraform.tfvars -var=ssh_cidrs=...$(curl -4 -s ifconfig.me)/32...
destroy: cd $(TERRAFORM_DIR) && ... terraform destroy -var-file=terraform.tfvars
```

Проблемы: `plan` не сохраняет план и не передаёт `key_name` → интерактивный вопрос; без сети `curl` вернёт пусто и `ssh_cidrs=["/32"]` провалидируется в невнятную ошибку; `apply` не использует saved plan, хотя `terraform/Makefile` его требует (`terraform/README.md:144-146`); `destroy` не передаёт `ssh_cidrs` вообще; дефолты `arm-article`+`htap-cdc4` означают, что `make apply` без аргументов поднимает (а `make destroy` — сносит) конкретный стенд. Два разных workflow в одном репозитории — источник «применил не тот план».

Как исправить: оставить один вход (`terraform/Makefile`), а корневые цели превратить в тонкие обёртки `make -C terraform plan ENV=$(ENV) TF_WORKSPACE=$(TF_WORKSPACE)`, убрав `curl` и безусловные дефолты `ENV`/`TF_WORKSPACE`.

**T3. `make inventory` не работает.**

```makefile
inventory:
	cd $(TERRAFORM_DIR) && ... terraform output -json | python3 ../../inventory/from_terraform.py > ../../../ansible/inventories/aws/hosts.yml
```

Из `terraform/envs/arm-article` путь `../../inventory` — это `terraform/inventory`, такого каталога нет; скрипт лежит в `ansible/inventory/from_terraform.py` (`ansible/README.md:73-78`). Цель падает на «can't open file», а редирект успевает создать/обрезать `ansible/inventories/aws/hosts.yml` — то есть следующий `ansible-playbook` получит **пустой инвентарь** вместо ошибки. Лечится удалением цели в пользу `python3 ansible/inventory/from_terraform.py --env ...`.

**T4. `TF_WORKSPACE` с опечаткой → дубликат стенда и полу-применённое состояние.**
`make init` делает `workspace select || workspace new` (`terraform/Makefile:77-78`), поэтому новый воркспейс создаётся молча, с пустым состоянием. Дальше `plan` покажет «создать всё», а `apply` упадёт на первом же `aws_security_group`: имя `<cluster>-sg` уникально в VPC (`modules/bench-cluster/main.tf:35-43`). В состоянии останутся частично созданные ресурсы, и штатного выхода в документации нет — `terraform/README.md:310-311` советует «смените cluster или снесите старый», но не говорит про `terraform import aws_security_group.cluster <sg-id>` и `terraform state rm`.

Как исправить: (1) в `init` требовать существующий воркспейс (`workspace select` без fallback) либо предупреждать о создании нового; (2) добавить в `terraform/README.md` раздел «apply упал посередине»: `state list` → `plan` → при `AlreadyExists` — `import`, при зависшем ресурсе — ручное удаление + `state rm`, для недособранного стенда — `destroy -target`.

**T5. Устаревший saved plan после падения.**
`apply` удаляет план только при успехе — `rm -f $(PLAN)` стоит следующей строкой после `terraform apply` (`terraform/Makefile:83-86`). После падения файл остаётся, и повторный `make apply` применит старый план (Terraform ответит «Saved plan is stale» либо попытается применить действия, посчитанные от прежнего состояния). Правильная последовательность после падения — `make plan` заново; она нигде не описана.

**T6-T12, коротко.** `ignore_changes = [ami, user_data]` — `user_data` в модуле не задаётся, строка мертва. `extra_volumes` — grep по `ansible/`, `local/`, `terraform/` не находит ни `mkfs`, ни `mount`, ни `/dev/sd*` вне самого модуля: том создаётся, аттачится как `/dev/sdf` и остаётся неразмеченным (на Nitro он ещё и виден как `/dev/nvme1n1`). Пустая выборка подсетей даёт `Invalid index` (`main.tf:5`). Зависимости `aws_instance` от правил SG нет — только от самого SG. Локальный backend: при убитом `apply` остаётся `terraform.tfstate.lock.info`, и следующий запуск падает на захвате лока; как это снять — не написано. Lock-файл провайдера есть только в `envs/arm-article/.terraform.lock.hcl` и при этом не покрыт `.gitignore` (там только `.terraform.lock.hcl.bak`), что противоречит `terraform/README.md:297`. Четыре env-каталога идентичны — либо слить в один с параметром формы, либо оставить один рабочий.

---
## 2. Ansible

### Сводная таблица

| ID | Severity | Где | Суть |
|---|---|---|---|
| A1 | blocker | `cdc_plugin/tasks/position.yml:2-19` | `regex_search` с backreference падает, когда позиции в конфиге ещё нет → роль CDC не проходит на первом же прогоне |
| A2 | blocker | `common/tasks/tls.yml:44-61,162-171`, `mariadb/templates/99-cdc-source.cnf.j2:26-28` | ключ TLS `0600 root:root`, mariadbd работает под `mysql` → SSL не поднимается, `have_ssl=YES` не выполняется |
| A3 | major | `group_vars/all.yml:106,119,120` | три переменные-пустышки, которые никуда не рендерятся |
| A4 | major | `cdc_plugin/tasks/enable.yml:67-117`, `cdc_plugin/templates/z90-duckdb-cdc.cnf.j2:5` | успех CDC не проверяется: принимается `STOPPED`; после рестарта CDC не включается |
| A5 | major | `bench/tasks/prepare.yml:39-86` + `cdc_plugin/tasks/snapshot.yml:2-10` | маркер `cdc-snapshot.done` переживает пересоздание фикстуры → снапшот остаётся от старых таблиц |
| A6 | major | `cdc_plugin/tasks/position.yml:35-99`, `files/verify_counts.sh` | «тихий источник» проверяется 5 секунд, снапшот снимается без консистентного чтения; сверка — только `COUNT(*)` |
| A7 | major | `mariadb/templates/users.sql.j2` | мёртвый шаблон с паролями в открытом виде; используется модуль, а не он |
| A8 | major | `proxysql/tasks/verify.yml:34,62`, `bench/tasks/run.yml:46-54`, `local/up.sh:143` | пароли в argv → видны в `ps`/`/proc`, `no_log` от этого не спасает |
| A9 | major | `bench/tasks/paced.yml:27-36,169-184` | `duckdb_max_threads` выставляется и не восстанавливается — утекает в следующие прогоны |
| A10 | major | `playbooks/site.yml:14-18` | `build`-хост (env `build`) не входит ни в один плейбук; `common_build_packages` ставятся на source/replica/client |
| A11 | major | `_secrets.yml:14-30`, `ansible/README.md:68-69`, `Makefile:86-88` | заявлено, что `--check` не спрашивает пароли; `vars_prompt` спрашивает всегда |
| A12 | major | ни одна роль | нет лока на прогон: два `bench.yml` на одном стенде перемешаются |
| A13 | minor | `bench/tasks/*.yml` | `changed_when: true` на prepare/run/live/paced/drain/снапшоте — идемпотентность держится только маркерами |
| A14 | minor | `bench/defaults/main.yml:12`, `.gitignore` | результаты `make bench` пишутся в `<repo>/results`, который не в `.gitignore` (игнорируется только `ansible/results/`) |
| A15 | minor | `mariadb/tasks/install.yml:20-30` | жёсткое сравнение версии пакета строкой с epoch — хрупко, тестом не покрыто |
| A16 | minor | `ansible/ansible.cfg:5` | `host_key_checking = False` для всех инвентарей, включая локальный стенд |
| A17 | minor | `cdc_plugin/tasks/install.yml:105-123` | `cdc_plugin_so_sha256` пуст → контрольная сумма артефакта не проверяется никогда |
| A18 | minor | `deploy/`, `measure/` | 41 bash-скрипт прошлых замеров остаются источником логики, но не сверяются с ролями |

### Детали

**A1. Блокер: роль `cdc_plugin` не проходит на чистом хосте.**

```yaml
- name: Extract the existing binlog file
  ansible.builtin.set_fact:
    cdc_plugin_existing_file: >-
      {{ (cdc_plugin_existing_config.content | default('') | b64decode
          | regex_search('(?m)^duckdb-cdc-source-file=(\\S+)', '\\1')
          | default([]) | first) | default('', true) }}
```

На пустом `content` (файла `z90-duckdb-cdc.cnf` ещё нет) фильтр `regex_search` с группой падает **внутри себя**, до `default([])`:

```
Error while resolving value for 'existing': The filter plugin 'ansible.builtin.regex_search' failed:
'NoneType' object has no attribute 'group'
```

Воспроизведено на установленном `ansible-core 2.20.5` (задача `set_fact` с этой же конструкцией). `main.yml:6-8` ставит `position.yml` **до** `snapshot.yml` и `configure.yml`, поэтому это происходит в любом первом прогоне `site.yml`, `cdc.yml`, `local.yml`. Второй прогон не спасает: если в конфиге нет строки `duckdb-cdc-source-file` (а её не будет, пока позиция не поймана), регулярка снова не находит совпадения.

Как исправить: убрать backreference и работать со списком — `regex_findall` возвращает список (пустой при отсутствии совпадений), а `first` от пустого списка уже безопасен:

```yaml
    cdc_plugin_existing_file: >-
      {{ ((cdc_plugin_existing_config.content | default('') | b64decode)
          | regex_findall('(?m)^duckdb-cdc-source-file=(\\S+)') | first) | default('', true) }}
```

**A2. Блокер: MariaDB не прочитает ключ TLS, а без SSL не подключится `duckdb_cdc`.**
Ключ кладётся `owner: root, group: root, mode: "0600"` — и в тестовом варианте, и в сгенерированном (`common/tasks/tls.yml:52-58`, `162-171`). В конфиге источника он прописан явно (`99-cdc-source.cnf.j2:26-28`: `ssl-cert/ssl-key/ssl-ca`), а `mariadbd` на Ubuntu стартует под пользователем `mysql`. Итог: либо сервер не поднимется с ошибкой SSL, либо поднимется с `have_ssl=NO`; в обоих случаях падает проверка `mariadb/tasks/verify.yml:25` (`have_ssl == 'YES'`), а аккаунт `duckdb_cdc` создаётся с `REQUIRE SSL` (`users.sql.j2:12`, `mariadb_accounts_source` в `mariadb/defaults/main.yml:84-90`), то есть CDC не сможет подключиться.
Показательно: `local/images/mariadb/entrypoint.sh:21-23` делает ровно то, чего не делает роль — `chown root:mysql` и `chmod 0640` на `server-key.pem`; на локальном стенде поэтому работает, а на AWS нет. Grep по ролям не находит ни одного `group: mysql` для TLS-файлов.

Как исправить: в `tls.yml` для `server-key.pem` ставить `owner: root, group: mysql, mode: "0640"` (то же для `ca-key.pem`, если он нужен на хосте). Проверка `@@have_ssl` в `verify.yml` уже ловит эту поломку — её оставить.

**A3. Переменные, которые ничего не делают.**
`duckdb_engine_disabled_compression_methods` (`group_vars/all.yml:106`) не используется ни в одном шаблоне: `99-duckdb-tuning.cnf.j2` рендерит только `dml-in-batch`, `memory-limit`, `checkpoint-threshold`, а в `duckdb_engine/defaults/main.yml:35-36` прямо написано «leave it unset unless a release explicitly documents the variable». `cdc_plugin_apply_hold` (`:119`) и `cdc_plugin_reader_max_tps` (`:120`) отсутствуют в `z90-duckdb-cdc.cnf.j2`. Оператор, выставив `-e cdc_plugin_apply_hold=true`, получит тишину и неверную интерпретацию прогона. Особенно опасно для §4: план (`CDC_APPLY_SPEED_AWS_PLAN.md:38`) требует `disabled_compression dict_fsst,fsst`, а инфраструктура этот параметр молча игнорирует.

**A4. Успех CDC не проверяется по существу.**

```yaml
until: "(cdc_plugin_state.query_result | default([]) | flatten | join(' ')) is search('RUNNING|ERROR|STOPPED')"
```

`STOPPED` — терминальное состояние для `until`, ошибкой не считается; следующий assert ищет только подстроку `ERROR`; финальная проверка (`enable.yml:96-117`) смотрит `information_schema.PLUGINS` на `DUCKDB_CDC`+`ACTIVE`, то есть статус **плагина**, а не потока применения. Роль может отрапортовать успех при неработающем CDC. Дополнительно в конфиг рендерится `duckdb-cdc-enabled=OFF` (`z90-duckdb-cdc.cnf.j2:5`), а включается CDC только `SET GLOBAL` в рантайме — после любого рестарта MariaDB поток остаётся выключенным.

Как исправить: `until: state == 'RUNNING'` с отдельным сообщением для `STOPPED`; финальный assert на `Duckdb_cdc_state == RUNNING` и `Duckdb_cdc_received > 0`; для рестартов либо `duckdb-cdc-enabled=ON` в конфиге с явным стопом перед снапшотом, либо отдельная задача включения после старта.

**A5. Маркер снапшота переживает фикстуру.**
`snapshot.yml:2-10` пропускает снапшот, если существует `{{ cdc_bench_root }}/cdc-snapshot.done`, а `bench/tasks/prepare.yml:39-86` при `bench_force=true` делает `sysbench ... cleanup` и создаёт таблицы заново, маркер не трогая. Дальше CDC включается на таблицах, содержимое которых не совпадает со снятым снапшотом, а `verify_counts` уже не запустится (он внутри пропущенного блока). Прогон будет «зелёным» с неверными числами.

Как исправить: снимать маркер в `prepare.yml` при cleanup/пересоздании таблиц и в `teardown`, либо класть в маркер `sha256` от DDL+позиции и сверять.

**A6. Снапшот не консистентен by design и не проверяется.**
`position.yml:50-89` ловит позицию и требует, чтобы бинарный лог не двигался **5 секунд** (`pause: seconds: 5`). Сам снапшот идёт позже и может длиться часы: `snapshot_load.sh` делает по одному `mariadb-dump --single-transaction` на таблицу, каждую в своей транзакции, без `--source-data`/`WITH CONSISTENT SNAPSHOT`. Любая запись между проверкой и концом дампа даёт дубликаты INSERT при воспроизведении из позиции (или потерянные строки), а `verify_counts.sh` сравнивает только `COUNT(*)` и такого расхождения не увидит. Требование плана «sha256 всех 8 таблиц, COUNT = DISTINCT = 10M» (`CDC_APPLY_SPEED_AWS_PLAN.md:83`) не реализовано вовсе.

Как исправить: снимать позицию и данные в одной транзакции (`START TRANSACTION WITH CONSISTENT SNAPSHOT` + `SHOW MASTER STATUS` + дампы из этой же сессии) либо `mariadb-dump --single-transaction --source-data=2` и брать позицию из дампа; вместо `COUNT(*)` сверять `CHECKSUM TABLE`/sha256 по строкам и `COUNT(DISTINCT id)`.

**A7. Мёртвый шаблон с паролями.** `mariadb/templates/users.sql.j2` содержит `IDENTIFIED BY` с `bench_password` и комментарий про 0600, но `tasks/users.yml` использует `ansible.mysql.mysql_user`/`mysql_db` и шаблон никто не рендерит. Это ловушка: любой, кто вернётся к «простому» способу, получит файл с паролями на диске и в логе (`no_log` в шаблоне нет). Удалить либо переписать на `template` + `no_log` + `dest: /root/`, если понадобится.

**A8. Пароли в argv.** `no_log: true` скрывает задачу из вывода, но не из `ps`. Места: `proxysql/tasks/verify.yml:34` и `:62` (`-p` с паролем), `bench/tasks/run.yml:49`, `live.yml:49`, `prepare.yml:48,72`, `paced.yml:71`, `drain.yml:58`, `local/up.sh:143`, `local/status.sh:27,30`, `local/check-routing.sh:13`. Роль `proxysql` сама показывает правильный способ — `--defaults-extra-file=/root/.cdc-bench-proxysql.cnf` (`apply.yml:34`), им же пользуется `bench` для `query_stream.sh`. Для sysbench проще генерировать временный `--defaults-file` (sysbench читает его как MySQL-клиент) или выставлять `MYSQL_PWD` в окружении задачи.

**A9. `duckdb_max_threads` утекает.** `paced.yml:27-36` ставит его из `bench_paced_max_threads`, а `paced.yml:169-184` («Reset the replica pacing») восстанавливает только `reader_max_tps` и `apply_hold`. Дефолт `bench_paced_max_threads: 0` делает условие `when: ... | int >= 0` (`:36`) всегда истинным. Следующий `live`-прогон наследует чужое число потоков и не запишет его в `meta.txt`.

**A10. Хост сборки не обслуживается.** `playbooks/site.yml:14-18` — `hosts: source:replica:client`; группы `build` нет ни в одном плейбуке, при этом `common_build_packages` (`common/defaults/main.yml:36-47`: cmake, gcc, `libmariadbd-dev`, `libssl-dev`) ставятся на source/replica/client. Env `build` (`c7i.8xlarge`) остаётся голой Ubuntu, а инструменты сборки лежат на измерительных машинах.

**A11. `--check` не неинтерактивен.** `ansible/README.md:68-69` и `_secrets.yml:9-10` утверждают, что в check mode prompts пропускаются. Проверено: `vars_prompt` вычисляется и в `--check` (при закрытом stdin подставляется пустой default, а assert на длину пароля в check mode отключён — `when: not ansible_check_mode`). Значит `make ansible-check` (`Makefile:86-88`) в терминале встанет на четырёх вопросах, а в CI пройдёт с пустыми паролями. Исправить: заменить `vars_prompt` на assert наличия переменных, секреты передавать только через `-e @secrets.yml`/vault.

**A12. Нет лока на прогон.** План (`CDC_APPLY_SPEED_AWS_PLAN.md:45`, §3a) требует «на каждом стенде свой лок, ничего не гоняем вдвоём». В ролях лока нет; единственный `flock` — в `local/up.sh:27-39`. Два `bench.yml` на одном стенде (или `bench.yml` и `site.yml`) перемешают sysbench, сборщики и счётчики, а маркеры результатов (`summary.json`) будут записаны частично.

**A13-A18, коротко.** `changed_when: true` на `snapshot_create/load`, `prepare`, `run`, `live`, `paced`, `drain` — единственная защита от повторного прогона это файлы-маркеры; при `bench_force` каталог результата переиспользуется, а `query_stream.sh` дописывает `q.$ID`, поэтому файлы двух прогонов смешиваются. `bench_controller_results` = `<repo>/results` (`bench/defaults/main.yml:12`) не покрыт корневым `.gitignore` (там есть `artifacts/` и `runs/`, но не `results/`), хотя `README.md:60` обещает, что сырые данные не попадут в git. Сравнение версии пакета строкой с epoch (`mariadb/tasks/install.yml:23-24`) зависит от того, как `package_facts` отдаёт epoch, — проверять на живом хосте. `host_key_checking = False` глобально. `cdc_plugin_so_sha256: ""` — единственная проверка артефакта отключена по умолчанию.

---
## 3. local/ (compose, Dockerfile, скрипты)

### Сводная таблица

| ID | Severity | Где | Суть |
|---|---|---|---|
| L1 | blocker | `local/up.sh:239-240` + `.gitignore` (`*.cnf`) | двух `.cnf`, без которых `up.sh` падает, нет в git → свежий клон не поднимает стенд |
| L2 | major | `local/` — нет `.dockerignore` | build-контекст = весь `local/`, включая `.env`, `secrets.yml`, `runtime/tls/ca-key.pem`, `artifacts/` |
| L3 | исправлено | `local/*.sh` | пароли в argv локальных скриптов — в рабочем дереве уже переведены на `MYSQL_PWD` (см. детали) |
| L4 | major | `compose.yaml:26,51,80-81` | порты (включая admin ProxySQL 16032) опубликованы на 0.0.0.0 |
| L5 | major | `reset.sh:5-6`, `down.sh` | `--context` не передаётся в `down.sh`; `down`/`reset` не берут лок |
| L6 | major | `up.sh:311,333` | каждый запуск перезапускает ProxySQL и перезаливает runtime (`DELETE FROM mysql_servers/users`) |
| L7 | major | `up.sh:173-182` | `.env` пишется неатомарно и никогда не перегенерируется; частичная запись остаётся навсегда |
| L8 | minor | `up.sh:235`, `compose.yaml:56` | `artifacts/` не создаётся → docker создаёт bind-mount как root |
| L9 | minor | `compose.yaml:30,55`, `entrypoint.sh:20-24` | приватный ключ CA попадает внутрь контейнеров БД |
| L10 | minor | `down.sh:27` | `--purge` удаляет несуществующий тег `mariadb-analytics:13.2.1` |
| L11 | minor | `local/.gitignore` | `images/mariadb/duckdb-pair/` не игнорируется → 100+ МБ `.so` можно закоммитить |
| L12 | minor | `entrypoint.sh:26` | `chown -R mysql:mysql /var/lib/mysql` на каждом старте |
| L13 | minor | `up.sh:260-261` | `sed`-подстановка пароля без экранирования амперсанда, вертикальной черты и обратного слэша |
| L14 | minor | `local/config/proxysql.cnf.tmpl:6` | admin-интерфейс слушает `0.0.0.0:6032` внутри сети контейнеров |

### Детали

**L1. Блокер: свежий клон не поднимается.**

```bash
# local/up.sh:239-240
cp config/99-local-source.cnf runtime/config/99-local-source.cnf
cp config/99-local-replica.cnf runtime/config/99-local-replica.cnf
```

Оба файла **не отслеживаются git**: `git ls-files local/config` содержит только четыре `.tmpl`; корневой `.gitignore` игнорирует `*.cnf`. `up.sh` работает с `set -euo pipefail`, поэтому первый же `cp` завершает скрипт с «cannot stat», не доходя до сборки. `tests/compose.sh` этого не видит (валидирует только YAML), `tests/ansible.sh` — тоже.

Как исправить: либо переименовать в `99-local-source.cnf.tmpl` и рендерить (как остальные конфиги), либо добавить точечные исключения `!local/config/99-local-*.cnf` в `.gitignore`.

**L2. Секреты и артефакты уезжают в build-контекст.**
Контекст — `local/` (`compose.yaml:17`), `.dockerignore` нет. В контексте: `.env` (пароли), `secrets.yml` (пароли), `runtime/tls/ca-key.pem` и `server-key.pem`, `runtime/proxysql/*` (admin-пароль), `artifacts/` (там ожидается `.so` в сотни МБ). В слои они не попадают (нет `COPY` этих путей), но уходят на демон целиком при каждом `build`, а с `--context homelab` (`up.sh:12,23`) — по сети на удалённую машину, где остаются в его build-кэше. Плюс копирование сотен мегабайт на каждый `up.sh`.

Как исправить: `local/.dockerignore` с `.env`, `secrets.yml`, `runtime/`, `artifacts/`, `*.tgz`; для pair-артефактов — узкий контекст (`context: images/mariadb/duckdb-pair`) или монтирование вместо COPY.

**L3. Пароли в argv локальных скриптов — уже исправлено.** В состоянии HEAD было три места с `-p` в аргументах; в текущем рабочем дереве `grep -n -- ' -p' local/*.sh` не даёт совпадений, а `MYSQL_PWD` встречается в `up.sh`, `status.sh` и `check-routing.sh` (по два раза) — то есть замечание закрыто другим агентом до сдачи отчёта. Остаётся то же самое в Ansible (A8), где `-p` всё ещё в argv (`proxysql/tasks/verify.yml:34,62` и команды sysbench).

**L4. Порты наружу.** `compose.yaml`: `13306`/`13307` (MariaDB), `16032` (admin ProxySQL), `16033` (MySQL ProxySQL) — все биндятся на `0.0.0.0`, то есть доступны всей LAN. Для homelab-машины это лишний риск: admin-интерфейс ProxySQL = полный контроль над маршрутизацией, а `bench`-пользователь имеет `BINLOG ADMIN`. Исправить: `127.0.0.1:13306:3306` и так далее — доступ из контейнеров идёт по сети `cdc-bench`, публикация нужна только для отладки с хоста.

**L5. `reset.sh` может снести не тот стенд и гоняется с `up.sh`.**

```bash
"$DIR/down.sh" --volumes
"$DIR/up.sh" "$@"
```

`--context` уходит только в `up.sh`, а `down.sh` в этот момент смотрит на локальный docker: с `./local/reset.sh --context homelab` будут снесены тома **локального** демона, а поднимется удалённый. Плюс `down.sh`/`reset.sh` не берут `flock` (он есть только в `up.sh:27-39`), поэтому `reset.sh` во время чужого `up.sh` даёт гонку, а `down.sh --volumes` во время прогона — потерю данных на середине замера.

Как исправить: вынести `--context`-парсинг в общий lib и передавать в оба скрипта; взять тот же лок в `down.sh`; `reset.sh` сделать атомарным (down+up под одним локом); перед `--volumes` проверять, что в контейнере клиента не запущен sysbench.

**L6. `up.sh` не идемпотентен по факту.** `up.sh:311` безусловно делает `compose restart proxysql`, затем `up.sh:333` заливает `proxysql-apply.sql`, который начинается с `DELETE FROM stats_mysql_query_digest; DELETE FROM mysql_servers; DELETE FROM mysql_users` (`local/config/proxysql-apply.sql.tmpl:1-10`). Повторный `up.sh --no-build` посреди прогона обнулит статистику и маршрутизацию. Обещание `local/README.md:73` («повторный прогон даёт changed=0») относится к Ansible, но не к `up.sh`.

**L7. `.env` неатомарен.** Блок `up.sh:173-182` пишет через `> .env`; падение `openssl` или заполненного диска оставит усечённый файл, а условие `[ ! -f .env ]` больше никогда его не перегенерирует — стенд будет стартовать с пустыми паролями и падать на аутентификации. Исправить: писать в `mktemp` и `mv`, проверять наличие всех четырёх ключей при каждом старте, при неполном файле — падать с внятным сообщением.

**L8-L14, коротко.** `mkdir -p` в `up.sh:235` не создаёт `artifacts/`, а он bind-mount'ится read-only (`compose.yaml:56`) — на Linux docker создаст каталог от root, и положить туда `.so` без `sudo` не получится. `runtime/tls` монтируется в оба контейнера целиком (`compose.yaml:30,55`), включая `ca-key.pem`, а `entrypoint.sh:20-22` копирует всё в `/etc/mysql/tls` — приватный ключ CA в контейнере БД не нужен. `down.sh:27` в `--purge` чистит `cdc-bench/mariadb-analytics:13.2.1`, такого тега нет (есть `cdc-bench/mariadb:13.2.1-duckdb`). `local/images/mariadb/duckdb-pair/` не в `.gitignore`, а `check-secrets.sh` пропускает файлы > 2 МБ (`--max-bytes 2097152`), так что `.so` не поймает ни git, ни скан. `entrypoint.sh:26` делает `chown -R` по всему datadir на каждом старте — на 20 ГБ это десятки секунд. `render()` (`up.sh:260-261`) подставляет пароль в `sed` без экранирования — сгенерированный hex безопасен, скопированный из чужого `.env` — нет. `proxysql.cnf.tmpl:6` ставит `mysql_ifaces` на `0.0.0.0:6032` — лишнее расширение admin-интерфейса внутри bridge-сети.

---

## 4. Как устроены замеры и какие числа будут неверными

### Сводная таблица

| ID | Severity | Где | Какое число испортится |
|---|---|---|---|
| M1 | major | `bench/tasks/run.yml:41-58`, `bench/files/summarize.py:12-31` | tps/latency: среднее по всему прогону вместе с прогревом и хвостом |
| M2 | major | `group_vars/all.yml:147`, `bench/defaults/main.yml:22` | `--rand-seed` фиксирован → одинаковый доступ к строкам во всех прогонах |
| M3 | major | `group_vars/client.yml:4`, `bench/defaults/main.yml:33-36` | `run`/`live` идут через ProxySQL на клиенте, `prepare`/`drain`/`paced` — напрямую; числа несравнимы |
| M4 | major | `bench/defaults/main.yml:17,44` | 16/128 потоков sysbench на 4-vCPU клиенте (arm-article) → упор в генератор |
| M5 | major | `bench/files/summarize.py:59-83`, `collect/files/collect_node.sh:42-53` | серии `Duckdb_cdc_*` для `live`/`run`/`drain` не собираются и не парсятся |
| M6 | major | `collect_node.sh:20-23,57-67` | один `collect.out` на все утилиты, `kill` без ожидания, ничего не суммируется |
| M7 | major | `bench/tasks/live.yml:67-81` | «не догнали за 15 минут» = падение прогона, а не результат; `catchup_s` меряется под нагрузкой запросов |
| M8 | major | `bench/defaults/main.yml:18`, `run.yml:7-13` | `--rate=0` без повторов и без перемешивания; повторный прогон дописывает `q.*` |
| M9 | major | `bench/tasks/drain.yml:82-93`, `bench/files/drain_node.py:66-83` | `received >= transactions` может выполниться в разы раньше; `rmtree(/var/lib/mysql)` без проверки места |
| M10 | minor | `summarize.py:54` | p95 берётся как `lat[int(n*0.95)-1]` (смещение nearest-rank) |
| M11 | minor | `run.yml:26-39`, `live.yml:99-113` | в `meta.txt` нет версий, sha256 `.so`, коммита, настроек CDC, числа CPU |
| M12 | minor | `collect_node.sh:36` | `vmstat -t "$SECS"` — это интервал 300 с, а не 300 отсчётов |

### Разбор

**M1. Прогрева нет, агрегат берётся целиком.** `run.yml:52-54` запускает `--time=300 --report-interval=10` без `--warmup-time`; `summarize.py:14-17` вытаскивает финальный блок `transactions: N (X per sec)` регуляркой из всего файла и **ни разу не читает 10-секундные интервалы**, хотя они собираются. Итог: в tps входят первые секунды с холодным page-cache (сразу после снапшота или рестарта) и хвост, а «устойчивого участка» в отчёте нет вообще. Для сравнения вариантов плагина это прямой источник ложных различий. Исправить: `--warmup-time` ~20 % от `--time`, парсить интервальные строки, считать tps/p95 по окну после прогрева и записывать в `summary.json` отдельно (`tps_total`, `tps_steady`, окно).

**M2. Фиксированный seed.** План в шаге 0.2 (`CDC_APPLY_SPEED_AWS_PLAN.md:64`) требует `--rand-seed=$(date +%s)` и называет фиксированный seed дефектом прошлого харнесса. В инфраструктуре он снова фиксирован: `bench_rand_seed: "{{ 42299 }}"` (`group_vars/all.yml:147`), используется в `run.yml:54`, `live.yml:54`, `prepare.yml:80` и через `workload.lua`. Одинаковый seed = одинаковая последовательность (таблица, id), то есть одинаковые страницы и одинаковое распределение «горячих» строк в каждом прогоне; разброс между вариантами занижается. Исправить: seed в `meta.txt` и в имени прогона, по умолчанию случайный.

**M3. Разные пути нагрузки.** `group_vars/client.yml:4` включает `bench_use_proxysql: true`, из-за чего `bench_target_host` = `127.0.0.1:6033` (`bench/defaults/main.yml:34-35`) — то есть `run` и `live` генерируют нагрузку **через ProxySQL на том же клиенте**. При этом `prepare.yml:45-75`, `paced.yml:69-75` и `drain.yml:56-63` ходят в `bench_source_host` напрямую. Во-первых, числа разных действий несравнимы; во-вторых, в «потолок источника» входит CPU и латентность локального прокси на клиенте; в-третьих, на 4-vCPU клиенте ProxySQL (`threads=4`) конкурирует с sysbench. Исправить: `bench_use_proxysql: false` для измерительных прогонов (ProxySQL отдельно для отчётных запросов и для эксперимента с маршрутизацией), либо всегда гонять всё через прокси и так и документировать.

**M4. Генератор упирается раньше стенда.** `bench_threads: 16` при клиенте `m7g.xlarge` (4 vCPU) для `arm-article` (`terraform/envs/arm-article/terraform.tfvars:37-43`) и `bench_drain_threads: 128` для drain/paced — это гарантированный упор в клиента. Плюс на том же клиенте крутятся `query_stream.sh` (R1/R2/R3) и `collect_node.sh`. Привязки к CPU нет нигде (`taskset`/cgroups в ролях отсутствуют), хотя план просит `--cpus 0-15` (`CDC_APPLY_SPEED_AWS_PLAN.md:75`). Исправить: размер клиента под число потоков, `taskset -c` для sysbench и потоков запросов, явная проверка «генератор не насыщен» по CPU клиента из `collect`.

**M5. Счётчики CDC не собираются там, где нужны.** `summarize.py:59-83` ждёт `cdc.raw` формата `second|name|value`; такой файл пишет только `sample_cdc.sh`, и вызывает его только `paced.yml:94-101`. Роль `collect` вместо этого пишет `cdc_status.txt` в формате `T <ts>` + строки `SHOW GLOBAL STATUS` + `RSS` + `WAL` (`collect_node.sh:42-53`), и **ни один анализатор его не читает**. Следствие: для `live`/`run`/`drain` нет ни «применено записей/с», ни p95 пауз — только `catchup_s` из `live.yml:111-113`. Исправить: один формат и один сборщик (лучше в `collect_node.sh`, с записью сразу в формате `second|name|value`) и парсить его в `summarize.py` для всех действий.

**M6. Метрики хоста непригодны для анализа.** `collect_node.sh:20-23` пишет `mpstat`, `iostat`, `vmstat`, `sar` и `pidstat` в один `collect.out` — потоки перемешиваются построчно, разделить их по смыслу нельзя. `stop` (`:57-67`) убивает процессы и сразу удаляет pidfile, после чего `fetch` (`collect/tasks/main.yml:54-89`) архивирует каталог, не дожидаясь завершения — хвост может быть обрезан. `vmstat -t "$SECS"` (`:36`) вообще даёт один отсчёт (в этом аргументе — интервал, а не количество). Для отчёта плана («среднее, p95, max по метрикам раз в 1 с») это не годится.

**M7. Догон объявлен ошибкой.** `live.yml:67-81`: `until: ... == 0` c `retries = 900/5` и `no_log: true`. Если движок не догнал за 15 минут — задача падает и прогон теряется, хотя «не догнал» это результат. Кроме того `catchup_s` считается как `bench_live_caught - bench_live_end` при всё ещё запущенных `query_stream` (они стартуют до и живут дольше), поэтому «время применения» смешано с соревнованием за CPU с отчётными запросами.

**M8. Нет повторов и контроля порядка.** `bench_rate: 0` по умолчанию, один прогон на метку; маркер `summary.json` (`run.yml:2-13`) защищает от повтора, а `bench_force` переиспользует тот же каталог, куда `query_stream.sh:16` **дописывает** `q.$ID`. Получается либо один прогон, либо смесь двух в одном файле. План (§3a) требует «3 прогона вперемешку» — харнесса для перемешивания нет.

**M9. Drain-харнесс измеряет не то, что декларирует.** `drain.yml:82-93` ждёт `Duckdb_cdc_received >= bench_drain_transactions`, где слева счётчик записей, а справа число транзакций sysbench (регулярка по `transactions:` из `fill.txt`, `:74-80`). Одно событие `rowupd.lua` обновляет 10 строк (`rowupd.lua:13`), то есть счётчики разной размерности и условие выполняется в разы раньше реального чтения; после этого CDC выключается (`:95-103`) и снапшот datadir снимается с недосчитанным бэклогом. `drain_node.py:69-71` сначала `rmtree('/var/lib/mysql')`, потом `copytree` из снапшота — без проверки свободного места и без пути отката (данные реплики между этими строками не существуют). И всё это не работает на локальном стенде: `systemctl` в контейнере, `drop_caches`, а остановка MariaDB перед снапшотом (`drain.yml:118-123`) отключена, потому что `mariadb_manage_service: false` (`group_vars/local.yml:23`) — то есть `cp -a` снимается с работающего сервера.

**Отдельно: новый харнесс `bench/`.** В рабочем дереве (не в коммите) появился каталог `bench/` с `run_cdc_apply.sh`, `run_queries.sh`, `summarize.py` (35 КБ), `queries/`, `remote/`, `tools/` и рядом `docs/bench-methodology.md`. Он выглядит как замена/надстройка над `ansible/roles/bench`, но в этом ревью не разбирался: он незакоммичен, меняется прямо сейчас и, главное, никак не связан с ролями (плейбуки его не вызывают). Если основным станет он, пункты M1-M9 нужно перепроверить именно по нему — в частности прогрев, seed, путь нагрузки и парсинг интервалов.

**M10-M12.** p95 в `summarize.py:54` берётся как `lat[int(n*0.95)-1]` — классическое смещение nearest-rank (для n=20 это 19-й элемент вместо 19-го/20-го интервала). `query_stream.sh` открывает новое соединение на каждый запрос, поэтому в латентность входит установка соединения. `meta.txt` (`run.yml:26-39`, `live.yml:99-113`) не содержит версий MariaDB/плагина, sha256 `.so`, git-коммита, настроек CDC (`apply_hold`, `inject_workers`) и числа CPU — прогоны нельзя ни сравнить, ни воспроизвести.

---
## 5. Сверка с `docs/CDC_APPLY_SPEED_AWS_PLAN.md`

| Пункт плана | Покрыто инфраструктурой | Комментарий |
|---|---|---|
| S1 `htap-cdc-as1` (m7i.8xlarge, gp3 3000/125), шаги 2 и 4 | частично | env `one-node` есть, но `site.yml` на нём упадёт: нет группы `client` (`client_host` пустой), а `cdc_plugin_snapshot_client` пуст — сработает assert в `snapshot.yml:23-31` |
| S1: сборка 5 вариантов (c1669d2, 10edacc, 5322e30, HEAD), флаг `--variants`, 5 прогонов | нет | в ролях один `bench_lua` и один путь `.so`; `drain_node.py` не принимает список вариантов, не умеет `--cpus`, `--decimal-table`, `--workload insert` (это `drain.py` из репозитория движка, `CDC_APPLY_SPEED_AWS_PLAN.md:39-41`); `cdc_plugin_so_sha256` пуст |
| S2 `htap-cdc4` (arm-article), шаг 2 | да | форма совпадает с `envs/arm-article/terraform.tfvars` |
| S3 `htap-cdc2` (fast-x86), шаг 3 | да | форма совпадает с `envs/fast-x86/terraform.tfvars` |
| Гейт: sha256 всех 8 таблиц, `COUNT = DISTINCT = 10M` | нет | `verify_counts.sh` сравнивает только `COUNT(*)` |
| Live-лесенка 2000/4000/5500 и 10k/20k/30k/40k | нет | один `bench_rate` на вызов, цикла, меток и перемешивания нет |
| Долгий прогон 30+ мин, паузы > 2 с с причиной | частично | `bench_seconds` может быть 1800, но атрибуции пауз нет; счётчики компакции и checkpoint собирает только `drain_node.py` |
| Большая таблица 20M строк под нагрузкой + удержание снимка читателя | нет | `bench_table_size` один на все таблицы; `duckdb_cdc_vacuum_max_table_rows` не параметризован; задачи «открыть длинную транзакцию» нет |
| Saturation: `duckdb_max_threads` 0/7/6, 2-4 потока агрегации, по 2 прогона | частично | `paced.yml` умеет выставить `duckdb_max_threads` и N потоков `query_stream`, но не восстанавливает `duckdb_max_threads` (A9) и не умеет `--cpus` и порядок |
| `vacuum_online` ON/OFF, та же лесенка, по 2 прогона | частично | `cdc_plugin_vacuum_online` рендерится в cnf, но смена требует рестарта MariaDB; автоматизации «переключить и повторить» нет |
| Лок на стенд, ничего не гоняем вдвоём (§3a) | нет | A12 |
| `--rand-seed=$(date +%s)` (шаг 0.2) | нет, наоборот | M2: seed снова фиксирован |
| Отчёт `REPORT.md`, сырые данные в `~/bench-artifacts/...` | нет | `summarize.py` пишет только `summary.json`/`summary.md` в `<repo>/results` (не в `.gitignore`) |
| Агрегации `q1`/R1/R2/R3 | частично | есть один `bench_query_sql` (`bench/defaults/main.yml:24-26`), три запроса статьи — нет |
| Сборка x86 на S1, arm на реплике S2 | нет автоматизации | ни один плейбук не настраивает билд-хост; env `build` существует, но не обслуживается (A10) |
| Замена харнесса (`bench/`, `docs/bench-methodology.md`) | вне ревью | появилось в рабочем дереве во время ревью, на роли не завязано; см. врезку в §4 |

Вывод по §5: инфраструктура закрывает **развёртывание** трёх форм и базовые прогоны `prepare`/`run`/`live`, но не закрывает ни один из шести измерительных сценариев плана в том виде, в котором они записаны: нет матрицы вариантов, нет гейта по sha256, нет лесенок, нет удержания снимка читателя, нет лока и нет сбора метрик в пригодном для отчёта виде. Пока это не исправлено, прогон на AWS даст цифры, которые нельзя ни сравнить с прошлыми, ни защитить. Оговорка: параллельно в рабочем дереве строится отдельный харнесс `bench/` — возможно, он и станет ответом на часть этих пунктов, но связать его с плейбуками и с форматом `collect` ещё предстоит.

---

## 6. Путь «собрать пару `ha_duckdb.so` + `duckdb_cdc.so` в контейнере `ubuntu:24.04`»

### Сводная таблица

| ID | Severity | Что |
|---|---|---|
| B1 | blocker | API пары: release-движок (v2.0.1/2.0.2, API 8) и CDC из ветки (API 10) нельзя смешивать, а `local/README.md` и стадия `analytics` предлагают именно это |
| B2 | blocker | `local.yml` в pair-режиме падает: роль ждёт `mariadb.conf.d/duckdb.cnf`, образ кладёт `50-duckdb.cnf` |
| B3 | major | нет `.dockerignore` — артефакты сборки идут в контекст (см. L2) |
| B4 | major | нет шага установки: `build.sh` кладёт `.so` в `build*/`; рецепт копирования теперь напечатан в `up.sh:111-121`, но скрипта нет, а в ansible-пути его нет вообще |
| B5 | major | состав контейнера сборки: SDK MariaDB 13.2.1 из того же архива (не 10.11 из noble), `libssl-dev`, `libatomic1`, `zlib1g-dev`, cmake/ninja/gcc, `git`+`rsync` (приватный репозиторий и сабмодули) |
| B6 | minor | размер и гигиена артефактов: RelWithDebInfo `.so` — сотни МБ, `local/images/mariadb/duckdb-pair/` не игнорируется, sha256 не проверяется |
| B7 | minor | `plugin-maturity=gamma` обязан быть на пути загрузки обоих модулей |

### Детали

**B1. Нельзя смешивать движок и CDC из разных сборок.** Новый `up.sh --pair` уже проверяет режим по sha256 (`up.sh:341-395`) и предупреждает, если `local/artifacts/*.so` перекрывает модули образа (`up.sh:377-380`) — это правильный барьер. Но документация и стадии образа по-прежнему предлагают смешивание. План фиксирует «плагин теперь два модуля, версия 2.0.2, API 8» (`CDC_APPLY_SPEED_AWS_PLAN.md:34`), а текущая пара собирается под API 10 (ветки `cdc-apply-speed` в `duckdb-engine` и `dt-plugin`). При этом:

- дефолтная стадия `analytics` ставит из архива `mariadb-plugin-duckdb=1:13.2.1-2.0.1+maria~ubu2404` (`local/images/mariadb/Dockerfile:56-64`) — это release-движок v2.0.1;
- `local/README.md:79-91` советует положить `duckdb_cdc.so` в `local/artifacts/` и ждать, что entrypoint подхватит его (`entrypoint.sh:10-16`) — то есть release-движок плюс CDC из ветки;
- стадия `analytics-pair` (в правке рабочего дерева) собирает оба `.so` из одного дерева, и только она даёт согласованный API.

Если модули проверяют друг друга по версии API (а по плану проверяют), такая пара не загрузится с сообщением о несовместимости; если проверка слабее — упадёт на несовпадении структур. Исправить: сделать `REPLICA_TARGET=analytics-pair` значением по умолчанию для стенда с CDC, а `analytics` + `artifacts` описать как «никогда не смешивать»; раздел про артефакт в `local/README.md` переписать.

**B2. Pair-образ не проходит `local.yml`.** В `group_vars/local.yml:53,38` заданы `duckdb_engine_install_mode: repo` и `duckdb_engine_install_packages: false`, а в `duckdb_engine/tasks/install.yml:84-97` проверка «пакет поставил `duckdb.cnf`» идёт **без** условия на `install_packages`:

```yaml
- name: Check that the packaged duckdb.cnf exists
  ansible.builtin.stat:
    path: "{{ duckdb_engine_config_dir }}/duckdb.cnf"
  when: duckdb_engine_install_mode in ['repo', 'deb']
```

Pair-стадия кладёт `50-duckdb.cnf`, а не `duckdb.cnf`, и `duckdb_engine_manage_config` в repo-режиме файл не пишет (`duckdb_engine/defaults/main.yml:22`). Значит `local.yml` в pair-режиме падает на assert «the plugin package is installed but duckdb.cnf is missing» — то есть ровно тот сценарий, ради которого пара и собирается. Исправить: в pair-режиме задавать `duckdb_engine_install_mode: so` (тогда роль сама рендерит `duckdb.cnf`), либо добавить в `local.yml` отдельный режим с проверкой на `50-duckdb.cnf`, либо переназвать файл в образе в `duckdb.cnf`.

**B3-B5. Сборка: практические подводные камни, которых сейчас нет в репозитории.**

1. **SDK строго 13.2.1 из archive.mariadb.org.** `libmariadbd-dev`/`libmariadb-dev` из Ubuntu 24.04 — это MariaDB 10.11; заголовки не совпадут с ABI сервера 13.2.1, и плагин либо не соберётся, либо соберётся и не загрузится. В `common_build_packages` (`common/defaults/main.yml:36-47`) пакеты перечислены, но **версия SDK нигде не пинуется** — ставятся обычные noble-пакеты.
2. **`libssl-dev` при линковке и `libssl3` в рантайме.** Плагин тянет OpenSSL; сборка в образе, отличном от рантайма, даёт `dlopen`-ошибку вида `version 'OPENSSL_3.x' not found`. Держать образ сборки равным образу рантайма (`ubuntu:24.04`, как в `local/images/mariadb/Dockerfile:7`).
3. **`libatomic1`** уже учтён и в образе (`Dockerfile:30`), и в роли (`duckdb_engine/tasks/install.yml:3-6`); на arm64 без него `ha_duckdb.so` не грузится, и это первое, что надо смотреть в логе.
4. **`zlib1g-dev`** — шаг 2 ветки (`10edacc`, zlib CRC32, `CDC_APPLY_SPEED_AWS_PLAN.md:72`) иначе не соберётся.
5. **Сабмодули.** `third_parties/duckdb` (8d78114e) и `duckdb-quack` сами не инициализируются (`CDC_APPLY_SPEED_AWS_PLAN.md:36`); без `git submodule update --init` сборка падает на отсутствующем заголовке.
6. **Установки нет.** `./build.sh -D`, затем `./build.sh -t RelWithDebInfo -c` кладут `build/ha_duckdb.so` и `build-cdc/duckdb_cdc.so`; `make install` в дереве нет. В репозитории инфраструктуры тоже нет шага, который копирует их в `images/mariadb/duckdb-pair/`, — это ручная операция. Нужно либо описать её в `local/README.md` с точными путями, либо добавить `scripts/build-pair.sh`.
7. **`duckdb.cnf` едет отдельно.** Dockerfile пары копирует `duckdb.cnf` и `z90-duckdb-cdc.cnf` из того же каталога; `.so` без `duckdb.cnf` (с `plugin-load-add`) даст `SHOW ENGINES` без DuckDB. Файл берётся из дерева плагина, а не из `build/` — это стоит явно написать.

**B6-B7.** Размер: RelWithDebInfo с отладочной информацией легко даёт сотни мегабайт на `ha_duckdb.so`; это (а) в build-контексте без `.dockerignore`, (б) в `git add -A` из-за отсутствия исключения. Контрольная сумма: `cdc_plugin_so_sha256` пуст, `duckdb_engine_so_sha256` тоже (`duckdb_engine/defaults/main.yml:17`) — при ручном копировании артефакта на AWS легко увезти старую сборку. `plugin-maturity=gamma` уже стоит в трёх местах (`local/config/99-local-replica.cnf:5`, `duckdb.cnf.j2:3`, `99-duckdb-tuning.cnf.j2:3`) — при сборке пары это надо сохранить в обоих cnf.

---

## Что проверено и подтвердилось

Ниже — то, что действительно в порядке, чтобы не переделывать лишнего.

1. **Terraform статически валиден и отформатирован**: `terraform fmt -check -recursive` → rc=0; `terraform validate` для `arm-article` → `Success!` (типы и ссылки корректны; все дефекты из §1 — рантайм и процесс, а не синтаксис).
2. **Все 7 плейбуков проходят `--syntax-check`** (с `inventories/test/hosts.yml`): `_secrets`, `bench`, `cdc`, `engine`, `local`, `site`, `teardown`. То есть A1/A2/A4 — ошибки времени выполнения, и их не поймает ни CI, ни `make lint`.
3. **Секретов в git нет**: `git ls-files` не содержит `.env`, `secrets.yml`, `*.pem`, `*.cnf`, `runtime/`, `ansible/artifacts/`; `local/.env` и `local/secrets.yml` существуют только в рабочем дереве и закрыты `.gitignore`/`local/.gitignore`.
4. **Правило ProxySQL записано правильно и одинаково в трёх местах**: `local/config/proxysql.cnf.tmpl:32`, `local/config/proxysql-apply.sql.tmpl:23` и `proxysql/defaults/main.yml:37` используют одну нормализованную форму digest'а (`id,k` без пробела), а `up.sh:141-153`, `check-routing.sh` и `proxysql/tasks/verify.yml:83-116` проверяют попадание именно в hostgroup 30, а не просто наличие правила. Это самая зрелая часть стенда.
5. **Привилегии и учётки согласованы между AWS и локальным стендом**: `bench` получает `BINLOG ADMIN`/`BINLOG MONITOR`, `duckdb_cdc` — `REPLICATION SLAVE` и `REQUIRE SSL`, `monitor` — `USAGE, REPLICATION CLIENT`; то же повторено в `local/config/*-init.sql.tmpl`. Расхождений не нашёл.
6. **`priv`-строка с `/` — валидный синтаксис** (`module_utils/user.py:843-853` в `ansible.mysql 5.2.1`), а `update_password: always` не ломает идемпотентность: `user_mod` сравнивает хэш и возвращает `changed=false`, если пароль не изменился (в отличие от MySQL 9.7+, где это сломано). Оба подозрения сняты чтением исходников коллекции, а не проверкой на живой БД.
7. **`SHOW MASTER STATUS` в MariaDB 13 не удалён**: [документация MariaDB](https://mariadb.com/docs/server/reference/sql-statements/administrative-sql-statements/show/show-binlog-status) описывает `SHOW [MASTER | BINLOG] STATUS` с колонками `File`/`Position`, а `position.yml:37,61` использует именно их — проблемы нет (в отличие от MySQL 8.4, где оператор убран). Нужна привилегия `BINLOG MONITOR`; роль ходит root'ом через сокет, этого достаточно.
8. **Локальный TLS-путь в контейнерах сделан правильно** (`entrypoint.sh:18-24`: `chown root:mysql`, `0640` на ключ, `0644` на сертификат) — это и есть образец для исправления A2.
9. **Маркеры идемпотентности у `bench` и `collect` осмысленные**: `summary.json`, `DONE`, `cdc-snapshot.done`, `collect.pids`, флаг `force` — механизм есть; вопросы только к тому, что маркеры не инвалидируются (A5, A9).
10. **`tests/tf.sh` правильно изолирован**: копия дерева в tmp, удаление `.terraform`/state/lock, приватный `TF_PLUGIN_CACHE_DIR`, `unset TF_WORKSPACE` — тесты не портят состояние и не требуют AWS.

## Что не проверено (ограничения ревью)

- **Нет живого запуска**: docker, MariaDB, ProxySQL и AWS не поднимались (по условиям задачи homelab занят сборкой). Всё про SSL, загрузку плагинов, `information_schema` и поведение `mariadb-dump` — вывод из кода и документации.
- **Семантика счётчиков `Duckdb_cdc_*`**: принимал `received` за записи (M9); если он считает транзакции, а не строки, оценка «в разы раньше» неверна, но несовпадение размерностей всё равно требует проверки.
- **`package_facts` и epoch** (A15): нужен один прогон на хосте, чтобы увидеть фактическую строку версии.
- **Имена файлов сертификатов в `mariadb-test/std_data`** (`cacert.pem`, `server-cert.pem`, `server-key.pem`) — сверить с содержимым пакета 13.2.1; если имена другие, `common/tasks/tls.yml:19-23` упадёт на `stat`.
- **Наличие пакета `mariadb-plugin-duckdb=1:13.2.1-2.0.1+maria~ubu2404`** в архиве — не проверял (нет обращения к archive.mariadb.org из этой сессии); если версия называется иначе, упадут и Dockerfile (стадия `analytics`), и роль `duckdb_engine`.
- **Поведение `mariadbd` при нечитаемом ключе** (A2): «не стартует» или «стартует с `have_ssl=NO`» — в обоих случаях проверка в `verify.yml` падает, но точную формулировку в логе стоит увидеть на живом хосте один раз.

## Порядок исправлений до первого прогона

1. A1 (`position.yml`) и A2 (права на ключ) — без них не поднимется AWS-стенд.
2. L1 (два `.cnf` в git) и B2 (pair-режим `local.yml`) — без них не поднимется локальный стенд с парой.
3. B1 — сделать `analytics-pair` основным, убрать из `local/README.md` рекомендацию про `local/artifacts` со старым движком.
4. M2, M3, M4 — иначе числа заведомо несравнимы: seed, путь нагрузки, насыщение клиента.
5. M5, M6 и A6 — один формат счётчиков и гейт по sha256/`COUNT(DISTINCT)`: без этого нет ни apply-rate, ни права называть снапшот верным.
6. A12 (лок на стенд), A9 (восстановление `duckdb_max_threads`), A5 (инвалидация маркера снапшота).
7. T1-T5 и L3-L7 — гигиена и выход из аварийных состояний; важны, но первый прогон не блокируют.

## Ревью Ansible-слоя (`ansible/`)

> Источник: `docs/reviews/ansible-review.md`

- Дата: 2026-12-14
- Репозиторий: `cdc-bench-infra`, ветка `main`, HEAD `28503be`
- Область: `ansible/` целиком — `ansible.cfg`, `requirements.yml`, `group_vars/`, `host_vars` (отсутствуют), `inventories/`, `inventory/from_terraform.py`, `playbooks/*.yml`, `roles/*` (defaults, tasks, templates, handlers, meta, files, README).
- Режим: статические проверки плюс локальные прогоны `ansible-core 2.20.5` на `localhost`, `terraform console`, репродукция генератора инвентаря с подставным `terraform`. Хосты (homelab, AWS) **не запускались**, на них ничего не менялось, код ролей не правился.
- Отношение к прошлому ревью: `docs/reviews/2026-12-13-pre-bench-review.md` (раздел 2, A1–A18) смотрел снимок до `89da005`. Здесь — независимое ревью текущего дерева (`28503be`): что уже известно, помечено ссылкой на A-номер, что снято — отдельным разделом, остальное — новые находки.

## Как проверялось

| Проверка | Команда | Результат |
|---|---|---|
| Синтаксис всех плейбуков | `ansible-playbook -i inventories/test/hosts.yml playbooks/{site,engine,cdc,bench,teardown,local}.yml --syntax-check` (ANSIBLE_CONFIG=ansible/ansible.cfg) | 6/6 OK — **и при этом R1/R2/R3 не видны** |
| ansible-lint, профиль production | `cd ansible && uvx --from ansible-lint ansible-lint` | `Passed: 0 failure(s), 0 warning(s) in 98 files` |
| Семантика handlers | плей1 с ролью, у которой handler `mariadb restart`; плей2 (`cdc_plugin`-подобный) нотифицирует его | плей2 падает: `The requested handler 'mariadb restart' was not found` (R1) |
| Jinja-цепочки в ролях | прогон `set_fact` с `regex_search(..., '\1')` → `default([], true)` → `list` → `first` на пустой строке и на совпадении | оба варианта работают; A1 из прошлого ревью **исправлен** в `89da005` |
| Тот же `argv: >-` с выражением-списком | прогон `command: argv: >- {{ ['bash','-c','echo ...'] }}` | работает (Ansible восстанавливает тип списка) — **ложная тревога, в отчёт не попала** |
| `update_cache: true` без `cache_valid_time` | чтение `modules/apt.py` (ansible-core 2.20.5) | `changed` не выставляется, только лишний `apt-get update` — в major не попало |
| Форма `terraform output ansible_hosts_yml` | `terraform console` + `yamlencode(...)` | ключи в кавычках (`"source":`), см. R3 |
| Генератор инвентаря на реальной форме вывода | `from_terraform.py --tf-dir terraform/envs/arm-article --terraform /tmp/faketf` с `ansible_hosts_yml` из `yamlencode` | `exit=1`, `inventory from terraform has no 'source' group` (R3) |
| Секреты в argv | чтение `proxysql/tasks/verify.yml`, `bench/tasks/*.yml` | подтверждено (R16, A8) |

## Сводка

**3 блокера, 14 major, 5 minor.** ID сгруппированы по темам, а не по порядку в тексте: R1, R2, R4, R17 — плейбуки и handlers, R3 — инвентарь, R14 — CDC-роль, R7–R9 — локальный стенд, R10/R16/R18 — ProxySQL, R11–R13/R16 — bench, R5–R6 — teardown, R15 — валидация, R19–R22 — гигиена и доки.

| ID | Severity | Где | Суть |
|---|---|---|---|
| R1 | blocker | `playbooks/site.yml:48-56`, `playbooks/local.yml:91-104` | плей CDC без роли `mariadb` нотифицирует её handler → плей падает на первом же изменении конфига |
| R2 | blocker | `playbooks/site.yml:52-55` | `site.yml` не передаёт позицию binlog и не включает `cdc_plugin_capture_position` → assert снапшота падает на чистом стенде |
| R3 | blocker | `ansible/inventory/from_terraform.py:211-217` | инвентарь AWS из `terraform output` не генерируется: regex ждёт незакавыченные ключи, `yamlencode` их кавычит |
| R4 | major | `playbooks/site.yml:36-38,56` + `roles/cdc_plugin/tasks/enable.yml:54-65` | `site.yml` на каждом прогоне сначала **выключает** CDC; при `site_prepare_data=false` не включает обратно |
| R5 | major | `playbooks/teardown.yml:15-28` | `teardown_remove_data=true` недостижим: два assert требуют взаимоисключающих значений |
| R6 | major | `playbooks/teardown.yml:42-50` | teardown не удаляет `duckdb.cnf` (его пишет роль в режиме `so`) и `97-replica-base.cnf`; удаляет `98-duckdb.cnf`, которого роли не создают |
| R7 | major | `group_vars/client.yml:4` + `roles/bench/defaults/main.yml:33-36` | на локальном стенде клиент ходит в `127.0.0.1:6033`, где ProxySQL нет (он в отдельном контейнере) |
| R8 | major | `roles/collect/defaults/main.yml:5` | единственная роль, у которой локальный `group_vars` не выключил установку пакетов; `apt` с `update_cache` в контейнерах |
| R9 | major | `roles/cdc_plugin/tasks/snapshot.yml:42`, `playbooks/teardown.yml:37` | `become: true` на задаче при `ansible_become: false` в контейнере без `sudo` |
| R10 | major | `roles/proxysql/templates/proxysql.cnf.j2:10-18` vs `apply.sql.j2` | `threads`/`max_connections`/`monitor_history` живут только в cnf, который ProxySQL читает лишь при отсутствии `proxysql.db`; restart-handler создаёт видимость применения |
| R11 | major | `roles/bench/files/drain_node.py:68-71` | скрипт `rmtree`-ит `/var/lib/mysql` и только потом копирует снапшот — прерывание уничтожает datadir реплики |
| R12 | major | `roles/bench/tasks/drain.yml:31-39,82-93`, `drain_node.py:93-94` | ожидание сравнивает накопленный `Duckdb_cdc_received` с числом транзакций текущей заливки; `bench_drain_applied_before` читается и не используется |
| R13 | major | `roles/bench/tasks/paced.yml:10-36,120-135,169-184` | `apply_hold=ON` и `duckdb_max_threads` ставятся без `always:` — падение оставляет реплику с замороженным apply |
| R14 | major | `roles/cdc_plugin/tasks/position.yml:31-38` + `snapshot.yml:2-10` | повторный снапшот (force/без маркера) переиспользует **старую** позицию из z90 → изменения между позицией и заливкой теряются |
| R15 | major | `roles/mariadb/tasks/source.yml:31-42`, `replica.yml:11-22`, `duckdb_engine/tasks/configure.yml:22-33`, `cdc_plugin/tasks/configure.yml:12-23` | валидация конфига идёт от root через `mariadbd --help`: права `mysql` не проверяются, плагинные переменные и `.so` не проверяются вовсе |
| R16 | major | `roles/proxysql/tasks/verify.yml:33-34,61-62`, `bench/tasks/{prepare,run,live,paced,drain}.yml` | пароли в argv (`-p…`, `--mysql-password=…`) — видны в `ps`/proc; `no_log` этого не закрывает (A8 подтверждается) |
| R17 | major | `roles/mariadb/handlers/main.yml:2-19` | при `mariadb_manage_service: false` и пустом `mariadb_container_name` ни один handler не срабатывает молча |
| R18 | minor | `roles/proxysql/tasks/verify.yml:91-94` | текст digest захардкожен отдельно от `proxysql_verify_query` — при переопределении запроса проверка не может пройти |
| R19 | minor | `ansible/inventory/__pycache__/*.pyc`, `roles/bench/files/__pycache__/*.pyc` | байткод закоммичен; `ansible/.gitignore` не покрывает `__pycache__` |
| R20 | minor | `roles/cdc_plugin/templates/z90-duckdb-cdc.cnf.j2:9`, `roles/proxysql/templates/proxysql.cnf.j2:6` | экранирование пароля в my.cnf (`\"`) и `admin_credentials` через `:` — пароль с кавычкой/двоеточием ломает конфиг |
| R21 | minor | `roles/bench/defaults/main.yml:30,32`, `roles/bench/tasks/drain.yml:163-168` | `bench_source_port`/`bench_replica_port` ссылаются на несуществующие `source_port`/`replica_port`; `register: bench_drain_runs` затирает одноимённую переменную роли |
| R22 | minor | `roles/{bench,collect,cdc_plugin,duckdb_engine}/README.md`, `ansible/README.md` | доки разошлись с кодом (типоразмер фикстуры, дефолт `collect_controller_results`, `cdc_plugin_source_password`, «16G», «changed=0») |

---

## 1. Плейбуки: порядок, handlers, теги

### R1 (blocker). Плей CDC без роли `mariadb` → «handler not found»

`roles/cdc_plugin` и `roles/duckdb_engine` объявляют свой `handlers/main.yml` пустым (там только комментарий: «The restart handlers live in the mariadb role»), а `notify: mariadb restart` ставят:

- `roles/cdc_plugin/tasks/install.yml:43-50` (копия `duckdb_cdc.so`),
- `roles/cdc_plugin/tasks/configure.yml:2-10` (шаблон `z90-duckdb-cdc.cnf`).

Handler с таким именем определён только в `roles/mariadb/handlers/main.yml:2-7`. Ansible собирает handlers **на плей**, а не на плейбук. В двух плеях роль `cdc_plugin` подключена **без** `mariadb`:

```yaml
# playbooks/site.yml:48-56
- name: Initial snapshot and CDC catch-up
  hosts: replica
  tags: [cdc, bench]
  roles:
    - role: cdc_plugin
      vars:
        cdc_plugin_bootstrap_snapshot: true
        cdc_plugin_enable: true
      when: site_prepare_data | bool
```

```yaml
# playbooks/local.yml:91-104 — то же самое, roles: только cdc_plugin
```

Доказательство (ansible-core 2.20.5, плей1 с ролью-владельцем handler'а, плей2 с `notify`):

```
TASK [change the cdc config] ***************************************************
[ERROR]: The requested handler 'mariadb restart' was not found in either the main
handlers list nor in the listening handlers list
```

Ошибка возникает в момент `notify`, а не в конце прогона, то есть плей обрывается сразу после отрендеренного `z90`. Срабатывает это на **первом** прогоне: на чистом стенде `configure.yml` меняет файл (появляется позиция) и `install.yml` копирует `.so`. На повторном прогоне с неизменным конфигом notify не срабатывает — поэтому «повторный прогон даёт changed=0» ничего об этом не говорит.

Почему это не поймали: `--syntax-check` handlers не резолвит, `ansible-lint` — тоже (это межплеевая семантика). Локальный стенд проверялся в engine-only режиме (`local/artifacts` пуст → плей CDC пропускается по `when`), а `site.yml` на AWS не запускался — обе ветки кода просто не исполнялись.

Как исправить (любой из вариантов, лучше первый):
1. Объявить зависимость в мете: `roles/cdc_plugin/meta/main.yml` → `dependencies: [{role: mariadb}]` (и то же для `duckdb_engine`) — тогда handler всегда в плеe. Либо перенести три handler'а в общий маленький файл и `import_tasks: ../mariadb/handlers/main.yml` из обеих ролей.
2. Не разрывать плей: в `site.yml` вынести снапшот в тот же плей, где уже есть `mariadb`/`duckdb_engine` (роль `cdc_plugin` там уже применена), а в `local.yml` вернуть `mariadb` в плей CDC.
3. Минимум — дать `cdc_plugin` собственный handler `Restart MariaDB (CDC)` с телом `ansible.builtin.service`/`docker_container`, чтобы роль не зависела от чужого плея.

### R2 (blocker). `site.yml` не может снять начальный снапшот

`site.yml` включает bootstrapping (`cdc_plugin_bootstrap_snapshot: true`), но не даёт ни позиции binlog, ни разрешения её снять. В `site.yml:52-55` нет ни `cdc_plugin_source_file`/`_position`, ни `cdc_plugin_capture_position`; дефолты — пустые строки и `false` (`roles/cdc_plugin/defaults/main.yml:32-34`). Дальше `snapshot.yml:12-21`:

```yaml
- name: Require a binlog position for the snapshot
  assert:
    that:
      - cdc_plugin_effective_file | length > 0
      - cdc_plugin_effective_position | length > 0
```

На чистом хосте `z90` ещё нет, переиспользовать нечего (`position.yml:31-38`), `capture` выключен → обе переменные пустые → плей падает с `cdc_plugin_bootstrap_snapshot needs a binlog position`. То же ждёт `enable.yml:27-39`. То есть документированный «полный» прогон `site.yml` (README `ansible/README.md:37-54`) в принципе не доводит стенд до рабочего CDC: либо падает на позиции, либо (если позицию передать руками) — на R1.

Признак, что автор знал про требование: в `playbooks/local.yml:99-101` ровно этих двух строк хватает, а именно `cdc_plugin_capture_position: true` — и её нет в `site.yml`.

Как исправить: в `site.yml` для плейя снапшота добавить `cdc_plugin_capture_position: true` (источник на этом этапе простаивает: фикстура уже залита) **или** вынести позицию в переменные и требовать их при `site_prepare_data=true`. Плюс `assert` на входе плейбука, чтобы ошибка была одна и понятная, а не в середине роли.

### R4 (major). `site.yml` штатно гасит CDC; `site_prepare_data=false` оставляет его погашенным

В первом плеe реплики роль запускается с `cdc_plugin_enable: false` (`site.yml:36-38`). `enable.yml:54-65` в этом случае делает `SET GLOBAL duckdb_cdc_enabled=OFF`. Дальше:

- `site_prepare_data=true` (по умолчанию): плей R1/R2 снова включает CDC → **каждый повторный** прогон `site.yml` даёт минимум два `changed` (OFF в первом плеe, ON в третьем), то есть обещание «повторный прогон changed=0» (`ansible/README.md:104-114`) для `site.yml` неверно;
- `site_prepare_data=false` (документированный режим «только провижининг», `ansible/README.md:100-102`): снапшот-плей пропущен по `when`, **никто CDC не включает** — на уже работающем стенде поток молча останавливается, и в отчёте прогона это видно только как `changed: duckdb_cdc_enabled`.

Проверка: `grep -n cdc_plugin_enable playbooks/site.yml` → только `false` в первом плеe и `true` во втором, который под `when: site_prepare_data`.

Вдобавок теги плея `tags: [mariadb, engine, cdc]` (`site.yml:30`) применяются ко всем задачам плея, поэтому `--tags engine` или `--tags mariadb` на `site.yml` тоже проходят через `cdc_plugin` и гасят поток — это не то, что обещает таблица тегов в README.

Как исправить: не выключать CDC в плеe, который «просто ставит конфиг». Варианты: (1) в первом плеe не вызывать `enable.yml` вовсе — например, отдельным тегом/переменной `cdc_plugin_manage_switch: false`; (2) заменить пару OFF/ON на «выключить только если просили явно» (`cdc_plugin_enable: false` передавать осознанно, а не как дефолт плея); (3) вынести управление потоком из роли в отдельный плей с тегом `cdc-switch`, который не попадает в `--tags engine`.

### R17 (major). Handler, который не сработает молча

`roles/mariadb/handlers/main.yml:2-19`:

```yaml
- name: Restart MariaDB
  ...
  when: mariadb_manage_service | bool
- name: Restart MariaDB container
  ...
  when:
    - not mariadb_manage_service | bool
    - mariadb_container_name | length > 0
```

В локальном стенде `mariadb_manage_service: false` (`group_vars/local.yml:23`), и всё держится на `mariadb_container_name`, который задан **только в инвентаре** (`inventories/local/hosts.yml:23,30`), а не в `group_vars/local.yml`. Если инвентарь заменят на `inventories/test` или добавят новый контейнер без этого host-var, оба handler'а будут skipped: конфиг отрендерится, notify пройдёт, перезапуска не будет и **никакого предупреждения** тоже (второй handler просто skipped). Плюс третий handler «Wait for the MariaDB container to become healthy» тогда тоже не выполнится.

Как исправить: `assert` в начале `mariadb/tasks/main.yml`: «`mariadb_manage_service` false ⇒ `mariadb_container_name` непустой», и/или перенести `mariadb_container_name` в `group_vars/local.yml` (по умолчанию `cdc-bench-{{ inventory_hostname }}`).

### R15 (major). «Валидация конфига» валидирует не то и не от того пользователя

Все четыре роли «проверяют» конфиг одинаково (`mariadb/tasks/source.yml:31-42`, `mariadb/tasks/replica.yml:11-22`, `duckdb_engine/tasks/configure.yml:22-33`, `cdc_plugin/tasks/configure.yml:12-23`):

```yaml
- name: Validate the source configuration
  ansible.builtin.command:
    argv: ["{{ mariadb_server_binary }}", --defaults-file=/etc/mysql/my.cnf, --help]
  register: mariadb_source_config_check
  changed_when: false
  failed_when: (mariadb_source_config_check.rc | default(1) | int) != 0
```

Что это не проверяет:

1. **Права.** Команда запускается от root (глобальный `ansible_become: true`), поэтому файлы, читаемые только root, для неё валидны. Именно так проходит A2: `ssl-key=/etc/mysql/tls/server-key.pem` с `owner: root, group: root, mode: "0600"` (`common/tasks/tls.yml:162-171`) — `--help` от root доволен, а `mariadbd` под `mysql` не поднимется. То же для datadir/socket/tmpdir: любая ошибка прав вылезает не здесь, а как падение handler'а `Restart MariaDB` или 180-секундный таймаут `wait_for` в `source.yml:47-52`.
2. **Плагинные опции.** `--help` не поднимает сервер и не регистрирует переменные плагинов, поэтому `duckdb-*`/`duckdb-cdc-*` в `99-duckdb-tuning.cnf`/`z90-duckdb-cdc.cnf` отвалидировать нельзя (а именно там живут почти все настройки замера). Непонятно и то, как `--help` отреагирует на `duckdb-memory-limit` до загрузки `ha_duckdb.so` — если «unknown variable», валидация даст ложный отказ; если молча, то и настоящий опечаточный параметр пройдёт.
3. **Сам модуль.** Битый `ha_duckdb.so`/`duckdb_cdc.so` (нет `libatomic1`, собран под другую `DUCKDB_PLUGIN_API_VERSION`) валидацией не ловится вообще: `plugin-load-add` исполняется только при старте. Настоящая защита — assert'ы `duckdb_engine/tasks/verify.yml:13-22` и `cdc_plugin/tasks/enable.yml:107-116`, но первый прогон до них доходит уже после рестарта.
4. **Порядок правильный, польза нулевая.** Валидация стоит **после** `template` (который уже нотифицировал restart) и **до** `meta: flush_handlers` — это правильно. Но `failed_when: (rc | default(1) | int) != 0` эквивалентно «rc != 0», то есть `command` делает это и так; строка создаёт впечатление дополнительной проверки. Если хочется реальной проверки — `mariadbd --defaults-file=... --validate-config` (если сборка его поддерживает) либо короткий запуск на отдельном порту с `--skip-networking` под `become_user: mysql`.

Как исправить: (1) запускать проверку с `become_user: mysql` (или хотя бы `stat` ключевых файлов с `runas`-проверкой чтения), чтобы права совпадали с рабочим пользователем; (2) добавить отдельную задачу, которая от имени `mysql` делает `test -r` для `ssl-key`, datadir и socket; (3) для плагинов после рестарта уже есть `SHOW ENGINES`/DUCKDB_CDC — оставить их обязательными и убрать из `verify.yml` `failed_when: false` (`duckdb_engine/tasks/verify.yml:10`), чтобы «запрос не выполнился» нельзя было принять за «ok».

---

## 2. `cdc_plugin`: позиция, снапшот, включение

### R14 (major). Повторный снапшот переиспользует старую позицию

`position.yml:31-38`:

```yaml
- name: Reuse the position already written in the configuration
  set_fact:
    cdc_plugin_effective_file: "{{ cdc_plugin_existing_file }}"
    cdc_plugin_effective_position: "{{ cdc_plugin_existing_position }}"
  when:
    - cdc_plugin_effective_file | length == 0
    - cdc_plugin_existing_file | length > 0
    - cdc_plugin_existing_position | length > 0
```

Это же срабатывает, когда снапшот снимают заново: `cdc_plugin_force_snapshot=true` или удалённый `cdc-snapshot.done` (`snapshot.yml:2-10` → `snapshot.yml:7-8`). Таблицы на реплике при этом `DROP`-аются и заливаются свежими данными источника на момент T1, а CDC потом запускается с позиции T0 < T1. Всё, что изменилось между T0 и T1, уже есть в залитых строках и **будет применено ещё раз** (или потеряно, если ключа в DuckDB-таблице нет и апдейт молча не находит строку). Документация обещает «позиция переиспользуется из существующего z90» как удобство (`roles/cdc_plugin/README.md:23-24`), но условие «переиспользовать» должно зависеть от того, снимаем ли мы снапшот.

Как исправить: в `when` для переиспользования добавить `not (cdc_plugin_bootstrap_snapshot and (cdc_plugin_force_snapshot or not cdc_plugin_snapshot_done_file_exists))`, то есть при свежем снапшоте позицию всегда брать новую (`capture`) либо падать с требованием передать её явно.

### Подтверждается A5/A6 (не переоткрываю)

- A5 (маркер `cdc-snapshot.done` переживает пересоздание фикстуры) — по-прежнему так: маркер один на стенд (`cdc_plugin_snapshot_done_file`), привязки к размеру/метке фикстуры нет (`snapshot.yml:169-176`).
- A6 (несогласованный снапшот) — добавляю к нему факт, который в A6 не назван: `snapshot_load.sh:10-13` делает `mariadb-dump --single-transaction` **на каждую таблицу отдельно**, без `--source-data=2`, поэтому у дампа нет своей позиции binlog: позиция (`SHOW MASTER STATUS` в `position.yml:40-104`) и момент чтения таблиц разъезжаются на всё время заливки (для 8×10M строк это минуты-часы). Лечится либо остановкой писателей на всё время снапшота, либо `--source-data` на один общий дамп и позицией из него.

### A4 подтверждается (состояние принимается любым из RUNNING|ERROR|STOPPED)

`enable.yml:67-81`: `until: ... is search('RUNNING|ERROR|STOPPED')` — успехом считается и `STOPPED`, и `ERROR` (последний ловится следующим assert'ом, но `STOPPED` — нет). Плюс `z90` жёстко содержит `duckdb-cdc-enabled=OFF` (`templates/z90-duckdb-cdc.cnf.j2:5`), поэтому включение живёт только в runtime: после рестарта MariaDB CDC выключен, и это надо делать руками (`docs/local-stand.md:407,502` это фиксирует как норму).

---

## 3. Локальный стенд vs AWS

Сравнивал `group_vars/local.yml` + `inventories/local/hosts.yml` + `local/compose.yaml` + `local/images/mariadb/Dockerfile` против `group_vars/all.yml`/`group_vars/{client,source,replica}.yml`.

### R7 (major). `bench_use_proxysql: true` в контейнере, где ProxySQL нет

- `group_vars/client.yml:4` — `bench_use_proxysql: true` для группы `client` (это AWS-решение: ProxySQL стоит на клиенте).
- `roles/bench/defaults/main.yml:33-36` — при этом флаге `bench_target_host: 127.0.0.1`, `bench_target_port: 6033`.
- `inventories/local/hosts.yml:31-37` кладёт host `client` в группу `client` → флаг действует и локально.
- `local/compose.yaml:60-70` — клиентский контейнер без сервисов; ProxySQL — отдельный контейнер (`compose.yaml:72-90`), в сети `cdc-bench-net` под именем `proxysql`, порт 6033 опубликован на **хост** как 16033.

Итог: `ansible-playbook -i ansible/inventories/local/hosts.yml ansible/playbooks/bench.yml -e bench_action=run|live|paced` шлёт sysbench на `127.0.0.1:6033` внутри контейнера клиента — там никто не слушает. `prepare` работает, потому что идёт в `bench_source_host: source` (`inventories/local/hosts.yml:36`, `group_vars/local.yml:49`) — поэтому «локально prepare прошёл» ничего не говорит о прогонах.

Как исправить: `group_vars/local.yml` → `bench_use_proxysql: false` (и тогда локальные прогоны идут в `source`), либо `proxysql_mysql_port: 6033` + `bench_target_host: proxysql`; лучше — вынести `bench_target_host` в переменную, которую группа задаёт явно.

### R8 (major). Единственная роль, которую не выключили для контейнеров

`group_vars/local.yml:16-42` выключает установку пакетов у `common`, `mariadb`, `duckdb_engine`, `bench` — но не у `collect`:

```yaml
# roles/collect/defaults/main.yml:5
collect_install_packages: true
# roles/collect/tasks/main.yml:2-7
- ansible.builtin.apt:
    name: [sysstat, procps]
    state: present
    update_cache: true
```

В контейнерах `sysstat`/`procps` уже стоят (`local/images/client/Dockerfile:6-10`), то есть пакеты не изменятся, но `update_cache: true` на каждом прогоне делает `apt-get update` — на homelab без выхода в интернет это падение задачи (модуль валит прогон при неудачном обновлении кеша), с выходом — лишние секунды и `changed` в отчёте. У остальных ролей для этого есть флаг, здесь его забыли в `group_vars/local.yml`.

Как исправить: `collect_install_packages: false` в `group_vars/local.yml` (и, для симметрии, `collect_install_packages` уже учитывается в задаче — менять роль не нужно).

### R9 (major). `become: true` на задаче в контейнере без sudo

`group_vars/local.yml:7` — `ansible_become: false`, `ansible_user: root`. При этом:

- `roles/cdc_plugin/tasks/snapshot.yml:34-47` — задача «Read the source DDL for every table» с `delegate_to: source_host` **и** `become: true`;
- `playbooks/teardown.yml:34-40` — «Disable CDC before shutdown» с `become: true`.

Task-level `become` перебивает групповую переменную: в ansible-core 2.20.5 `TaskExecutor._set_become_plugin` (`executor/task_executor.py:994-1008`) включает become-плагин по `cvars['ansible_become']`/task.become без сравнения `remote_user` и `become_user`, то есть Ansible выполнит `sudo` даже когда уже root. В образе `local/images/mariadb/Dockerfile:16-31` ставится `ca-certificates curl gnupg lsb-release openssl procps sysstat python3 python3-apt python3-pymysql tini` — **sudo нет**. Результат для локального CDC-плея: `sudo: command not found` на шаге чтения DDL (то есть R1/R2 можно даже не дойти).

Заодно: на AWS это тоже лишнее — `ansible_become: true` уже глобальный (`group_vars/all.yml:21-22`).

Как исправить: убрать `become: true` из обеих задач (достаточно глобального `ansible_become` на AWS и `root` в контейнерах) либо ставить `become: "{{ ansible_become | default(false) }}"`.

### Остальные расхождения (проверено, ломается меньше)

| Что | AWS | Локально | Последствие |
|---|---|---|---|
| `common_tls_mode` | `mariadb_test` (`group_vars/all.yml:76`) | `provided` (`group_vars/local.yml:21`) | ок: `entrypoint.sh:18-24` копирует `/opt/local-tls/*` в `/etc/mysql/tls` при каждом старте контейнера, assert `common/tasks/tls.yml:200-222` проходит. Риск: правка сертификатов на хосте без рестарта контейнера не подхватится, а `ansible` про это не предупредит |
| `mariadb_cdc_user_host` | private IP реплики (`group_vars/source.yml:7-9`) | `%` | ок |
| `cdc_source_hostname`/`address` | `cdc-src` + `/etc/hosts` (`cdc_plugin/tasks/install.yml:142-150`) | `source`/DNS, `cdc_plugin_manage_etc_hosts: false` | ок |
| `proxysql_*` | роль ставится на клиент | роль не входит в `local.yml`; `proxysql_manage_service: false`, `proxysql_container_name: ""` (`group_vars/local.yml:42`), у роли нет `proxysql_container_name` в defaults | ок, пока `proxysql` не запускают из Ansible; при `site.yml` на локальном инвентаре — R17-класс и `verify.yml` в пустоту |
| `mariadb_source_profile` | `article_arm` (20G pool / 4G log) | `mariadb_source_tuning` задан явно (512M) | на `fast-x86` (`m7i.8xlarge`, 16k IOPS) профиль остаётся `article_arm`: `ansible/inventory/from_terraform.py` не выставляет профиль, `group_vars/all.yml` дефолт один. Замеры «по fast-x86» будут с 20G pool и `io_capacity=2000` вместо 64G/8000 — числа несравнимы с заявленной конфигурацией. Лечится `-e mariadb_source_profile=fast_x86` в команде (или host_var в инвентаре) |
| `local_prepare_data` | — | `local.yml:89,104` | ок |

---

## 4. ProxySQL

### R10 (major). Часть настроек из `proxysql.cnf` не применяется никогда

`roles/proxysql/templates/proxysql.cnf.j2:10-18` задаёт `threads`, `max_connections`, `monitor_history`, `have_ssl`; `configure.yml:2-10` рендерит файл и нотифицирует `proxysql restart` (`handlers/main.yml:2-7`). Но ProxySQL читает `/etc/proxysql.cnf` только когда в `datadir` ещё нет `proxysql.db`; на уже работающем инстансе рестарт поднимает конфигурацию **из БД**, а не из файла. Реально применяется только то, что продублировано в `apply.sql.j2`: `mysql-monitor_username/password` (строки 3-4), `mysql-have_ssl` (5), серверы (9-14), пользователи (16-20), правила (22-27). `mysql-threads`, `monitor_history`, `max_connections` в `apply.sql` отсутствуют (`grep -n threads roles/proxysql/templates/apply.sql.j2` — пусто), поэтому `proxysql_threads: 4` и `proxysql_max_connections: 4000` — мёртвые переменные: первый запуск их применит от пакетного cnf, второй и последующие — нет. Handler при этом «успешно» рестартует сервис, создавая ложное впечатление применения.

Отдельно: файл рендерится `0640 root:root` (`configure.yml:2-8`). Если ProxySQL в пакетном юните работает под пользователем `proxysql` (гипотеза, требует проверки на хосте: `systemctl show proxysql -p User`), то на **первом** старте с пустым datadir демон не прочитает конфиг. Проверять на живом стенде, здесь не проверял.

Как исправить: всё, что должно применяться, добавлять в `apply.sql.j2` (`UPDATE global_variables SET variable_value='{{ proxysql_threads }}' WHERE variable_name='mysql-threads'` и т.п.), а restart-handler оставить только для случая «datadir пуст»; либо запускать ProxySQL с `--initial` при изменении cnf (осознанно, с предупреждением в README). Плюс `group: proxysql` и `0640` на cnf, если демон не root.

### R16 (major, часть 1). Пароли в argv у ProxySQL (A8)

`roles/proxysql/tasks/verify.yml:28-38` и `56-67`:

```yaml
argv:
  - mariadb
  - -h127.0.0.1
  - "-P{{ proxysql_mysql_port }}"
  - "-u{{ proxysql_app_user }}"
  - "-p{{ proxysql_app_password }}"     # ← в командной строке
```

`no_log: true` (строки 42, 71) закрывает вывод модуля, но не `/proc/<pid>/cmdline` и `ps aux`: на клиенте (общий узел с бенчмарком) пароль виден любому пользователю на время вызова, и он же попадает в auditd/history обёрток. Та же картина в `bench/tasks/prepare.yml:48,72`, `run.yml:49`, `live.yml:49`, `paced.yml:71`, `drain.yml:58` — там пароль живёт в argv **минуты** (sysbench крутится 300 с).

Как исправить: для проверок ProxySQL — уже отрендеренный `/root/.cdc-bench-proxysql.cnf` (он есть, `apply.yml:2-9`) или отдельный `/root/.cdc-bench-app.cnf`; для sysbench — `--mysql-credentials-file` не существует, поэтому временный `[client]`-файл + `MYSQL_PWD` не поможет из-за `ps`, остаётся только передавать пароль через файл окружения и `sysbench --mysql-host=… --mysql-ignore-errors=…` без пароля (sysbench умеет читать пароль только из строки) — практичный вариант: обёртка, которая подставляет `--mysql-password` из файла непосредственно перед exec, либо запуск sysbench под отдельным пользователем с закрытым `ps` (`hidepid=2`).

### R18 (minor). Проверка правила завязана на захардкоженный текст digest

`verify.yml:91-94`: `WHERE digest_text LIKE 'SELECT id,k FROM sbtest3 ORDER BY k%'`, хотя запрос задаётся переменной `proxysql_verify_query` (`defaults/main.yml:40`). Если переопределить `proxysql_verify_query` (это документировано), проверка не найдёт digest и упадёт с «did not reach hostgroup 30» — при полностью рабочем правиле. Аналогично `sbtest3` захардкожен в `proxysql_verify_query` при `bench_tables` из переменной.

Как исправить: строить LIKE из `proxysql_verify_query` (или искать по `digest` от `SELECT hostgroup, digest_text FROM stats_mysql_query_digest WHERE count_star > 0 ORDER BY count_star DESC LIMIT 1`, сверяя `digest_text` с `proxysql_verify_query` программно).

---

## 5. bench / collect / drain

### R11 (major). `drain_node.py` уничтожает datadir реплики до копирования снапшота

`roles/bench/files/drain_node.py:68-71`:

```python
run(["systemctl", "stop", args.service])
if os.path.exists(args.datadir):          # /var/lib/mysql
    shutil.rmtree(args.datadir)
shutil.copytree(os.path.join(args.snapshot, "mysql"), args.datadir, symlinks=True)
```

Между `rmtree` и концом `copytree` (десятки ГБ) исходных данных реплики нет. Любой сбой — нет места, ошибка чтения, SIGTERM (у задачи `async` в `drain.yml:164` есть таймаут `bench_drain_timeout + 600`), Ctrl-C — оставляет реплику без datadir и без резервной копии: восстановление только из `--snapshot`, который сам скрипт и должен был подложить. `drain.yml:118-146` добавляет риска: MariaDB останавливается `service`-модулем только при `mariadb_manage_service` (строка 123), а `cp -a /var/lib/mysql` (строки 138-146) не проверяет свободное место и не использует `--reflink=auto`, то есть на btrfs/xfs копия делается полным объёмом.

Как исправить: (1) копировать во временный каталог и делать `os.replace` только после успешного `copytree` (или `rsync --link-dest`/`cp --reflink`); (2) сохранять «предыдущий» datadir как `/var/lib/mysql.drain-backup` и удалять его в `always:` только при успехе; (3) `assert` на свободное место (`shutil.disk_usage`) до `rmtree`; (4) в `drain.yml` добавить `become: true` не нужен, но нужен `mariadb_manage_service` assert для локального стенда (иначе копируется живой datadir).

### R12 (major). Ожидание «догнал» сравнивает накопленный счётчик с числом транзакций одной заливки

`drain.yml:82-93` ждёт `Duckdb_cdc_received >= bench_drain_transactions`, где `bench_drain_transactions` — число транзакций **этой** заливки (из лога sysbench, строки 74-80), а `Duckdb_cdc_received` — накопленный счётчик с момента старта CDC. На первом прогоне стенда числа случайно близки, на втором и третьем накопленное уже десятки миллионов → условие истинно сразу, «reader consumed the backlog» ничего не проверяет. Признак, что автор это понимал: `drain.yml:31-39` читает `DUCKDB_CDC_APPLIED` в `bench_drain_applied_before`, но переменная **нигде не используется** (`grep -n bench_drain_applied_before roles/bench/tasks/drain.yml` → только регистрация). Внутри `drain_node.py:93-94` та же ошибка: `received >= args.target_records` при `--target-records = bench_drain_transactions`.

Как исправить: считать дельту: `received_before` и `received_after`, ждать `received_after - received_before >= floor(transactions * 0.99)`; в `drain_node.py` передавать `--target-delta` и опираться на `applied` (то, что реально применилось), а не на `received`.

### R13 (major). `paced.yml` оставляет CDC замороженным при падении

`paced.yml:10-36` ставит `duckdb_cdc_apply_hold=ON`, `duckdb_cdc_reader_max_tps=0` и `duckdb_max_threads={{ bench_paced_max_threads }}`; снимает всё это только в конце (`paced.yml:169-184`) и только если плей дошёл до конца. Сигнатура: у `drain.yml` есть `always:` (строки 179-213) ровно для этого, у `paced.yml` — нет. Падение в середине (таймаут ожидания сэмплера, ошибка sysbench, Ctrl-C) оставляет реплику с `apply_hold=ON`: apply не идёт, лаг растёт, и следующий эксперимент измеряет уже замороженную систему.

Там же: `when: bench_paced_max_threads | int >= 0` (строка 36) истинно всегда, а дефолт `bench_paced_max_threads: 0` (`group_vars/all.yml:154`) означает, что роль ставит `duckdb_max_threads=0` — «авто»/невалидное значение вместо «не трогать». A9 из прошлого ревью фиксирует, что значение не восстанавливается; добавляю ещё и то, что выставляется 0 по умолчанию.

Как исправить: завернуть весь блок в `block/always` и в `always:` снять `apply_hold`, вернуть `reader_max_tps=0` и восстановить `duckdb_max_threads` из зафиксированного до прогона значения; `when` заменить на `bench_paced_max_threads | int > 0`.

### R16 (major, часть 2). Пароли в argv у sysbench

См. раздел 4. Дополнительно к A8: в `bench/tasks/{run,live,paced,drain}.yml` пароль внутри `shell`-скрипта вместе с `no_log: true` — при падении sysbench оператор получает «задача упала» без stderr (он ушёл в `sysbench.txt`, а сама задача цензурирована `no_log`). Для отладки нужен явный `debug: msg={{ result.stderr }}` на файле, или `no_log` только на `--mysql-password` (невозможно) — поэтому разумнее передавать пароль файлом.

### Мелкое, что стоит знать

- `bench/tasks/publish.yml:1-7` и `collect/tasks/main.yml:54-62`: `community.general.archive` всегда `changed` → прогоны `collect`/`publish` никогда не дают `changed=0` (A13 в целом про это).
- `collect/files/collect_node.sh:34-37`: `sar -n DEV 1 SECS`/`iostat … 1 SECS` получают `SECS` как число отчётов, а не секунд; при интервале 1 это совпадает, при `collect_interval != 1` — нет (`collect_interval` в роль передаётся, строка 34 `collect/tasks/main.yml`, но в скрипте не используется: `start_bg mpstat 1 "$SECS"`).
- `bench/files/insert.lua:11-13`: `INSERT IGNORE` со случайным `id` до 2e9 в таблицу с PK — большинство вставок отбрасывается как дубликаты; для insert-сценария числа TPS будут про «попытки», а не про строки.
- `bench/tasks/drain.yml:163-168`: `register: bench_drain_runs` затирает одноимённую переменную роли (`bench_drain_runs: 3`, `defaults/main.yml:42`) — сейчас безопасно (используется до регистрации), но это мина под будущую правку; R21.
- `bench/tasks/paced.yml:209-215`: `summarize.py` на control-хосте не видит `sysbench.txt` (он остался на клиенте) → в `summary.json` paced-прогона нет секции sysbench; `publish.yml` при этом публикует клиентский каталог без `cdc.raw`. Числа собираются из двух каталогов вручную.

---

## 6. `teardown.yml`

### R5 (major). `teardown_remove_data=true` невозможно подтвердить

`playbooks/teardown.yml:15-28`:

```yaml
- name: Refuse to continue without an explicit confirmation
  assert:
    that:
      - teardown_confirm | default('') == 'yes'
- name: Refuse data removal without the second confirmation
  assert:
    that:
      - teardown_confirm == 'REMOVE_DATA'
  when: teardown_remove_data | default(false) | bool
```

Первый assert выполняется всегда и требует `'yes'`; второй требует `'REMOVE_DATA'`. Одно значение не может быть равно обоим, значит ветка удаления данных недостижима: с `-e teardown_confirm=REMOVE_DATA` падает первый assert, с `'yes'` — второй. Документация (`teardown.yml:8-10`, `ansible/README.md:92`) обещает обратное.

Как исправить: или разрешить оба значения в первом assert (`teardown_confirm in ['yes', 'REMOVE_DATA']`), или проверять второй флаг отдельно (`teardown_confirm_remove_data`), или считать «REMOVE_DATA» надмножеством «yes»:

```yaml
- assert:
    that:
      - teardown_confirm in ['yes', 'REMOVE_DATA']
- assert:
    that:
      - teardown_confirm == 'REMOVE_DATA'
  when: teardown_remove_data | default(false) | bool
```

### R6 (major). Список удаляемых файлов не совпадает с тем, что пишут роли

`teardown.yml:42-50` удаляет `z90-duckdb-cdc.cnf`, `99-duckdb-tuning.cnf`, `98-duckdb.cnf`, `/etc/mysql/tls/source-ca.pem`. Сверка с ролями:

| Файл | Кто пишет | Удаляется? |
|---|---|---|
| `z90-duckdb-cdc.cnf` | `cdc_plugin/tasks/configure.yml:2-10` | да |
| `99-duckdb-tuning.cnf` | `duckdb_engine/tasks/configure.yml:12-20` | да |
| `duckdb.cnf` | `duckdb_engine/tasks/configure.yml:2-10` (режим `so`) | **нет** |
| `97-replica-base.cnf` | `mariadb/tasks/replica.yml:2-9` | **нет** |
| `99-cdc-source.cnf` | `mariadb/tasks/source.yml:22-29` | да |
| `98-duckdb.cnf` | никто (это старый путь `deploy/*.sh`, напр. `deploy/cdcart_deploy.sh:93`) | да — мёртвая строка |

Практический эффект: «остановили стенд», но `duckdb.cnf` с `plugin-load-add=ha_duckdb.so` и `duckdb-*` остался → после любого рестарта MariaDB движок снова загружен (и `99-duckdb-tuning.cnf` при этом удалён — состояние полуразобранное). `duckdb_cdc.so`/`ha_duckdb.so` из `/usr/lib/mysql/plugin` тоже не удаляются, хотя заголовок обещает «удалить конфиги, пакеты и данные оставить».

Как исправить: список строить из переменных ролей (`duckdb_engine_config_dir/duckdb_engine_config_file`, `duckdb_engine_tuning_file`, `cdc_plugin_config_dir/cdc_plugin_config_file`, `mariadb_config_dir` + `97-replica-base.cnf`/`99-cdc-source.cnf`) и в `teardown` явно выставить `mariadb_mode`, чтобы выбрать нужный файл; `98-duckdb.cnf` убрать или оставить с комментарием «legacy deploy».

Мелочь рядом: `teardown.yml:35-40` делает `SET GLOBAL duckdb_cdc_enabled=OFF` с `failed_when: false` — если плагина нет, никто не узнает; а если есть, поток останавливается, но `z90` к этому моменту ещё на месте, и следующий старт вернёт `OFF` (что и нужно) — логика в порядке, просто молчаливая.

---

## 7. Инвентарь AWS

### R3 (blocker). `from_terraform.py` не умеет читать собственный `terraform output ansible_hosts_yml`

Terraform-окружения отдают готовый инвентарь (`terraform/envs/arm-article/outputs.tf:82-85`, то же в `fast-x86`, `one-node`, `build`):

```hcl
output "ansible_hosts_yml" {
  value = yamlencode(local.ansible_inventory)
}
```

`yamlencode` в Terraform **кавычит строки-ключи**. Проверено локально:

```
$ printf 'yamlencode({all = {children = {source = {hosts = {src = {ansible_host = "1.2.3.4"}}}}}})
' | terraform console
"all":
  "children":
    "source":
      "hosts":
        "src":
          "ansible_host": "1.2.3.4"
```

Генератор же ищет группы регуляркой по незакавыченному виду (`ansible/inventory/from_terraform.py:211-217`):

```python
for group in REQUIRED_GROUPS:
    if not re.search(rf"^\s+{group}:\s*$", yaml_text, re.MULTILINE):
        if not args.allow_missing_groups:
            raise SystemExit(f"inventory from terraform has no {group!r} group; ...")
```

Репродукция (подставной `terraform`, отдающий ровно такую форму вывода, — данные не менялись, скрипт настоящий):

```
$ python3 ansible/inventory/from_terraform.py --tf-dir terraform/envs/arm-article --terraform /tmp/faketf --stdout
inventory from terraform has no 'source' group; check the roles in terraform/envs/<env>/terraform.tfvars
exit=1
```

То есть документированный путь «AWS: сгенерировать инвентарь из terraform output» (`ansible/README.md:48-49`, `from_terraform.py:13-16`) не работает, а сообщение отправляет искать проблему в `terraform.tfvars`, где роли в порядке. Обходной путь есть, но он не выглядит обходным: `--allow-missing-groups` документирован как «не падать, если групп не хватает» (`from_terraform.py:53-54`) — с ним файл действительно пишется (проверено), но никто не станет применять флаг с противоположным смыслом к исправному выводу.

Вторая проблема того же места: проверка ищет группу в любом месте YAML и не различает `children.source` и host с именем `source`; при инвентаре, где хост назван как группа, проверка ложно пройдёт.

Как исправить:

```python
import yaml
...
if isinstance(raw_yaml, str) and raw_yaml.strip():
    inventory = yaml.safe_load(raw_yaml) or {}
    missing = [g for g in REQUIRED_GROUPS if g not in (inventory.get("all") or {}).get("children", {})]
    if missing and not args.allow_missing_groups:
        raise SystemExit(...)
    yaml_text = raw_yaml if raw_yaml.endswith("\n") else raw_yaml + "\n"
    source = "ansible_hosts_yml"
```

(`PyYAML` уже используется в тестах и CI — `tests/yaml.sh`, `ci.yml:38-47`, так что зависимость не новая.) Плюс: переписать проверку под кавычки `(?:\"|')?`, если не хочется парсить; и убрать `raise SystemExit` из конструктора — лучше `fail_msg`-подобный вывод с перечнем найденных групп.

---

## 8. ansible-lint: чего он не видит

Линт прошёл (0 failures, 98 файлов), `--syntax-check` — тоже. Всё перечисленное ниже проходит мимо обоих, и это не случайность, а классы:

1. **Межплеевая область handlers.** R1 — семантика компиляции плея, линт видит только синтаксис `notify`.
2. **Взаимоисключающие условия в assert.** R5 — линт не вычисляет выражения (`== 'yes'` и `== 'REMOVE_DATA'` в соседних assert'ах).
3. **Согласованность имён файлов между ролями и teardown.** R6 — линт не сверяет `file: path` с путями, которые рендерят другие роли.
4. **Переменные, приходящие из другой группы/инвентаря.** R7, R8, R9, R17 — линт не знает, что `group_vars/client.yml` применится и к локальному инвентарю, что `collect_install_packages` никто не выключил, что в контейнере нет `sudo`.
5. **Смысл `when`.** `bench_paced_max_threads | int >= 0` (R13) всегда истинно; `no-changed-when` такие вещи не ловит.
6. **Секреты в argv.** R16: правилу `no-log-password` достаточно `no_log: true` на задаче — и оно молчит, хотя пароль ушёл в `ps`.
7. **Дублирование текста между переменной и SQL.** R18 — линт не сопоставляет `defaults/main.yml` и `tasks/verify.yml`.
8. **`register` поверх переменной роли.** R21 (`bench_drain_runs`).
9. **Python/bash в ролях.** `files/drain_node.py`, `files/*.sh`, `inventory/from_terraform.py` — ansible-lint их не читает вообще; R3 и R11 живут именно там.
10. **Коммиты байткода.** R19: `__pycache__/*.pyc` в индексе (`git ls-files ansible | grep pyc` → 3 файла), `ansible/.gitignore` `__pycache__` не покрывает; `scripts/check-repo.sh` про `__pycache__` упоминает (`scripts/check-repo.sh:243`), но не в контексте git-индекса.

Отдельно: **в CI линта нет**. `.github/workflows/ci.yml` (весь файл 79 строк) запускает shellcheck, `scripts/check-secrets.sh` и `scripts/check-repo.sh`; ни `ansible-lint`, ни `tests/ansible.sh` (только `--syntax-check`, `tests/ansible.sh:69-105`) в CI не вызываются, хотя `ansible/README.md:138-150` описывает их как проверку. То есть «линт зелёный» — это ручное действие на машине автора с уже установленными коллекциями.

---

## 9. Что уже было в прошлом ревью (не дублирую, но подтверждаю)

| A-номер | Статус на HEAD `28503be` | Комментарий |
|---|---|---|
| A1 (`regex_search` без совпадения) | **исправлен** в `89da005` | текущая конструкция (`default([], true)` → `list` → `first`) проверена на 2.20.5: возвращает `''` и не падает. Переоткрывать не надо |
| A2 (ключ TLS `0600 root:root` при `user=mysql`) | **подтверждаю, всё ещё так**: `roles/common/tasks/tls.yml:52-58,162-171`, `roles/mariadb/templates/99-cdc-source.cnf.j2:26-28` | на AWS это блокер старта/SSL; подробнее в R15 — валидация этого не видит, потому что идёт от root |
| A4 (`STOPPED` принимается за успех; после рестарта CDC выключен) | подтверждаю, см. раздел 2 | |
| A5, A6 (маркер снапшота; несогласованный снапшот) | подтверждаю, см. R14 и примечание про `--source-data` | |
| A8 (пароли в argv) | подтверждаю и расширяю (R16) | |
| A9 (`duckdb_max_threads` не восстанавливается) | подтверждаю и расширяю (R13) | |
| A11 (`--check` не пропускает `vars_prompt`) | уточняю механизм | см. ниже |
| A13 (`changed_when: true` на прогонах) | подтверждаю | к нему R4 (OFF/ON в `site.yml`) |
| A16 (`host_key_checking = False`), A17 (`cdc_plugin_so_sha256` пуст) | подтверждаю | `ansible/ansible.cfg:5`, `group_vars/all.yml:112` |

Про A11 точнее: в неинтерактивном режиме ansible-core пишет `[WARNING]: Not prompting as we are not in interactive mode` и подставляет `default: ''` — проверено; от `--check` это не зависит. Значит: в терминале `--check` **спросит** 4 пароля (утверждение `ansible/README.md:67-69` неверно), а в CI-окружении `--check` пройдёт с пустыми паролями и пропущенным assert'ом (`_secrets.yml:44`). Для `--check` на подготовленном стенде это терпимо (шаблоны в check-режиме не пишутся), но «неинтерактивная проверка» обеспечивается не режимом, а отсутствием tty.

---

## 10. Документы и мелочи

- **R19.** `git ls-files ansible | grep '\.pyc$'` → `ansible/inventory/__pycache__/from_terraform.cpython-315.pyc`, `ansible/roles/bench/files/__pycache__/{drain_node,summarize}.cpython-315.pyc`. Байткод Python 3.15 закоммичен; `ansible/.gitignore` нужно дополнить `__pycache__/` и `.ansible/` (последний создаёт `ansible-lint` в каталоге проекта — я его удалил после прогона).
- **R20.** `roles/cdc_plugin/templates/z90-duckdb-cdc.cnf.j2:9`: `duckdb-cdc-source-password="{{ cdc_password | replace('"', '\\"') }}"`. В option-файлах MySQL/MariaDB внутри кавычек распознаются только `\\ \n \t \b \r \s`; `\"` — не escape-последовательность, поэтому пароль с кавычкой сломает конфиг (а `#` в пароле без кавычек обрежет значение). Либо запретить такие символы `assert`'ом (проще: `ansible.builtin.assert: cdc_password is match('^[A-Za-z0-9]+$')`, у них и так `openssl rand -hex`), либо не экранировать, а валидировать набор символов при генерации секретов.
- **R20b.** `proxysql.cnf.j2:6`: `admin_credentials="{{ admin }}:{{ password }}"` — двоеточие в пароле не экранируется и развалит строку; `openssl rand -hex` безопасен, ручной `secrets.yml` — нет.
- **R21.** `roles/bench/defaults/main.yml:30,32`: `bench_source_port: "{{ source_port | default(3306) }}"`, `bench_replica_port: "{{ replica_port | default(3306) }}"` — переменных `source_port`/`replica_port` в проекте нет (есть `cdc_source_port`, `bench_source_port` в `group_vars/all.yml:66-69`). Сейчас спасает то, что `group_vars` перекрывает дефолт; если строку из `group_vars` убрать, дефолт молча станет 3306 — это и так 3306, но связь с реальной переменной потеряна. И `drain.yml:163-168` (`register: bench_drain_runs`) затирает одноимённую переменную роли.
- **R22.** Доки разошлись с кодом: `roles/bench/README.md:10` — «8000000» строк, в дефолтах `10000000` (`bench/defaults/main.yml:16`); `roles/collect/README.md:14` — дефолт `artifacts/collect`, в коде `{{ repo_root }}/results` (`collect/defaults/main.yml:11`); `roles/cdc_plugin/README.md:12` — переменная `cdc_plugin_source_password`, которой нет (в шаблоне `cdc_password`); `roles/duckdb_engine/README.md:13-14` — «16G», в дефолтах байты `17179869184`; `ansible/README.md:104-114` — «повторный прогон changed=0» верно для `local.yml` без артефакта и для `engine.yml`, но не для `site.yml` (R4) и не для `bench`/`collect` (A13).
- **Секреты «на диске после прогона»** (в дополнение к A8): `proxysql/tasks/apply.yml:2-19` оставляет `/root/.cdc-bench-proxysql.cnf` и `/var/lib/cdc-bench-proxysql-apply.sql` (0600, но с паролями monitor/app); `bench/tasks/setup.yml:43-59` — `source.cnf`/`replica.cnf` с `bench_password`; `cdc_plugin/tasks/snapshot.yml:81-113` — то же на клиенте. Всё 0600, но никто это не убирает; в отчёте о замерах стоит хотя бы перечислить, что пароли лежат на стенде.
- `roles/mariadb/tasks/install.yml:2-7`: `update_cache: true` без `cache_valid_time` — `apt-get update` на каждом прогоне (в `common/tasks/packages.yml:3-8` для этого есть `cache_valid_time: 3600`). На `changed` не влияет, только время.
- `inventories/test/hosts.yml:10-11` и `hosts.example.yml`: в примере AWS-инвентаря нет `ansible_user` в `all.vars`… на самом деле есть (`hosts.example.yml:9`), а вот `from_nodes()` при отсутствии `--ansible-user` подставляет `ubuntu` (`from_terraform.py:224,227`) — ок. Но `from_nodes` не переносит `role` в группы иначе как по `node['role']`, а в примере `hosts.example.yml` группы заданы руками — расхождения нет.

## 11. Гипотезы, которые требуют живого стенда (не проверял)

1. **ProxySQL: `match_pattern` против digest.** `roles/proxysql/defaults/main.yml:35-36` и `README.md:17-18` утверждают, что правило матчит `digest_text`; в `proxy.cnf`/`apply.sql` используется `match_pattern`, который в ProxySQL применяется к **исходному** тексту запроса (`match_digest` — к нормализованному). Для текущих пробных запросов формы совпадают, поэтому правило работает; но запрос, написанный как `SELECT id, k …` (с пробелом), под правило не попадёт. Проверка: `SELECT hostgroup FROM stats_mysql_query_digest WHERE digest_text LIKE '%sbtest3%'` после такого запроса.
2. **ProxySQL читает ли `/etc/proxysql.cnf` после первого старта** — от этого зависит, мёртвая ли R10 целиком или только по части переменных. Проверка: `systemctl show proxysql -p User`, затем изменить `threads` в cnf, рестарт, `SELECT * FROM global_variables WHERE variable_name='mysql-threads'`.
3. **`mariadbd --help` и плагинные переменные** (R15): проверить, падает ли валидация на `duckdb-*`-опциях, когда плагин ещё не загружен, и ловит ли она отсутствующий `ha_duckdb.so` (ожидание: не ловит — тогда assert «DUCKDB=YES» после рестарта единственная настоящая защита, а он появляется только в `verify.yml`).

---

## 12. Проверено и подтвердилось (сводка для приёмки)

- `ansible-playbook --syntax-check` проходит для всех 6 плейбуков с `inventories/test/hosts.yml` при `ANSIBLE_CONFIG=ansible/ansible.cfg` — воспроизведено; **и это не гарантирует ничего из R1/R2/R3**.
- `ansible-lint` (профиль production, `uvx --from ansible-lint`) — 0 failures / 0 warnings / 98 файлов — воспроизведено.
- `regex_search` с backreference на 2.20.5 работает и на пустой строке (A1 снят, код в дереве уже исправлен).
- `argv: >-` с Jinja-списком Ansible восстанавливает как список (проверено прогоном `command`).
- `default` на отсутствующем ключе в цепочке (`x.State.Health.Status | default(...)`) не падает — поэтому handler «Wait for the MariaDB container to become healthy» (`mariadb/handlers/main.yml:21-35`) безопасен для контейнера без healthcheck (в нашем compose healthcheck есть, `local/compose.yaml:3-8`).
- Handler'ы не наследуются между плеями — воспроизведено (основание R1).
- Форма `terraform output ansible_hosts_yml` — ключи в кавычках — воспроизведено через `terraform console`; генератор на этой форме падает (exit=1) и проходит с `--allow-missing-groups` (основание R3).
- Тексты путей и номеров строк в замечаниях сверены с файлами на HEAD `28503be`; `git status` до начала работы был чист по `ansible/` (мои временные файлы — `/tmp/*`, каталог `.ansible`, созданный lint'ом, удалён).

## 13. Ограничения этого ревью

- Homelab и AWS не запускались: ничего про поведение MariaDB/ProxySQL/плагина в рантайме здесь не утверждается без пометки «гипотеза».
- Не проверял `local/`, `bench/`, `terraform/` вне связи с `ansible/`; замечания по ним есть только там, где это меняет поведение ролей (R7-R9, R3).
- Воспроизведения на `ansible-core` младше 2.20.5 не делал: `min_ansible_version: "2.16"` в метах ролей заявляет поддержку старых версий, а поведение `regex_search`/`argv`/`default` там может отличаться (A1 из прошлого ревью — как раз пример).
- Даты/версии (MariaDB 13.2.1, плагин 2.0.1/2.0.2, ProxySQL 3.0.13) взяты из репозитория и не проверялись по внешним источникам.

## Ревью фиксов харнесса `bench/` после `de0d5c1`

> Источник: `docs/reviews/bench-fixes-review.md`

Предмет: изменения `bench/` в коммите `de0d5c1` («bench: lock per stand …, partial runs exit 3,
failed queries stay out of medians, backlog/pending and src_transactions/received fallbacks,
fixture size recorded, digest canonicalised for routing checks, metadata with versions and hashes»)
и текущий код `bench/` на `HEAD` (28517bd; `git diff HEAD -- bench/` пуст, то есть код под ревью —
ровно `de0d5c1`). Отчёт-источник задачи: `docs/reviews/bench-harness-review.md`.

Ревью независимое: код не правился, коммитов нет, стенд не запускался. Всё, что можно проверить
без нагрузки, проверено прогоном локально (см. «Что проверено статически» в конце).

## Вердикты по пунктам задания

| # | Вопрос | Вердикт |
|---|---|---|
| 1 | Лок | Механика верна (второй прогон выходит 75 до любого `docker`, мёртвый PID перехватывается, живой `--force` не сносит), но три дыры: перехват `--force` не защищён от снятия старым владельцем, лок не общий между контроллерами, после SIGKILL остаётся глобальное состояние стенда, которое никто не чинит. |
| 2 | Метки | Работает как заявлено: отказ на непустой каталог, `--force-label` пересоздаёт, `events.jsonl`/`samples.csv`/`meta.env` обнуляются, проверка метки идёт **после** лока. Замечания только к `run_queries.sh` (порядок лока) и к тому, что `--force-label` заодно удаляет единственную копию снимка правил ProxySQL. |
| 3 | Коды возврата | 0/1/2/3/75 у всех трёх раннеров совпадают с `bench_status_from_rc` и с `summarize.py`; единственные расхождения — политика (partial не попадает в rollup) и асимметрия D (direct=1, proxied=3). |
| 4 | Медианы | Упавшие запросы из латентностей действительно исключены (и в коде, и на фикстуре). Rollup по нескольким прогонам фильтрует только `status: ok`, медиана считается по прогонам (не по всем сэмплам) — методологически верно; но partial-прогоны выбрасываются целиком, а строки запросов не ограничены окном измерения. |
| 5 | Фолбэки метрик | В shell — корректно (ошибка вместо нуля, выбор по числовому значению). В `summarize.py` — **нет**: выбор по наличию колонки, а не по данным; пустая предпочтительная переменная молча теряет метрику, без предупреждения. |
| 6 | Фикстура | Полнота проверяется только по числу таблиц; `--force-fixture` закрывает H3; размер пишется в meta, но **не сверяется** с `--table-size` и никого не останавливает. |
| 7 | Digest | Канонизация корректна для текущих 8 запросов (литералы, комментарии, регистр, пробелы, `;`), но есть краевые случаи (знак числа, `--` без пробела), риск усечения digest и главное — совпадение с **реальным** `digest_text` ProxySQL нигде не зафиксировано, тест сравнивает с рукописной строкой. |
| 8 | Метаданные | Стало существенно лучше (git describe, sha256 харнесса/запросов, Id образов, sha256 `.so`, версии). Не хватает: хоста docker (ядро/хостнейм), выбранных имён CDC-переменных, настроек движка (`duckdb_max_threads`, `vacuum_online`) в meta — они только в `settings-replica.txt`, который никто не читает. |

---

## 1. Лок

### 1.1. Перехват `--force` снимается старым владельцем — лок исчезает у живого прогона

**Severity: major.** `bench/lib/common.sh:440-445` (`bench_lock_release`), `:337-345` (owner-файл).

`bench_lock_release` не проверяет, что каталог лока всё ещё принадлежит этому процессу:
достаточно `BENCH_LOCK_HELD=1` и непустого `BENCH_LOCK_PATH`, после чего делается
`rm -rf "${BENCH_LOCK_PATH}.d"`. При перехвате через `--force` (`common.sh:417-421`) старый
процесс продолжает жить со своим `BENCH_LOCK_PATH`; когда он завершится (пусть даже по ошибке
через час), его `cleanup` удалит **чужой** лок — и третий прогон стартует одновременно со вторым.

Доказательство (прогон, `BENCH_LOCK_DIR` во временном каталоге, контейнеры не трогались):

```
=== case 1: forced takeover of a foreign-host lock, then the old owner releases
[01:02:08] taking over the bench lock at .../locks/stand-local.lock.d (--force)
B_ACQUIRED
B_LOCK_PRESENT=yes
AFTER_A_RELEASE=GONE          <-- владелец B ещё работает, лока уже нет
```

Фикс: писать в `owner` случайный токен (`openssl rand -hex 8`), запоминать его в
`BENCH_LOCK_TOKEN` и в `bench_lock_release` удалять каталог только если токен в `owner` совпал
(плюс `kill -0` на записанный PID). Альтернатива — `flock` на неизменяемом файле-замке с
`--force` как «ждать до N секунд».

### 1.2. Лок не общий между контроллерами

**Severity: major.** `common.sh:24-27` (`BENCH_LOCK_DIR` в `${TMPDIR:-/tmp}` контроллера),
`:323-327` (`bench_lock_file` — имя только из docker context).

Стенд живёт на homelab, а харнесс управляет им через `docker --context`. Лок лежит в `$TMPDIR`
**того Mac, с которого запустили**, поэтому два контроллера (или один Mac, но второй запуск через
`DOCKER_HOST` вместо `--context`) друг друга не видят и спокойно едут по одному стенду. `hostname`
в owner-файле проверяется только для того, чтобы объявить владельца «unknown» — увидеть чужой
owner-файл всё равно можно только на общем `$TMPDIR`/NFS.

Доказательство (имена лока при разных способах адресации одного и того же демона):

```
BENCH_DOCKER_CONTEXT=homelab  -> stand-homelab.lock
BENCH_DOCKER_CONTEXT=         -> stand-local.lock
DOCKER_HOST=tcp://farhost:2375 -> stand-local.lock     <-- тот же самый демон, другой лок
```

Фикс: брать лок **на стенде**, а не на контроллере: `docker exec client sh -c 'mkdir /tmp/cdc-bench.lock || exit 75'`
(и снимать его в `cleanup`), локальный каталог оставить как быстрый путь. Дополнительно включить в
имя лока `BENCH_DOCKER_CONTEXT` + `DOCKER_HOST` + имена контейнеров, а не только context.

### 1.3. SIGKILL: лок перехватывается, а состояние стенда — нет

**Severity: major** (по последствиям — blocker-класс: тихо портит маршрутизацию и при этом рапортует `route_ok=1`).
`common.sh:1084-1091` (`bench_proxy_catchall_add/remove`), `bench/run_proxysql.sh:314-331`
(`proxy_snapshot_rules`/`proxy_restore_rules`), `:511-532` (сценарий D), `:279-306` (`--check`).

Что происходит при `kill -9` в середине прогона:

* лок остаётся, но следующий запуск его **законно** перехватывает (PID мёртв) — проверено smoke-тестом
  и вручную: `taking over a stale bench lock left by a dead process`;
* `duckdb_cdc_apply_hold` / `duckdb_cdc_reader_max_tps` чинятся самим следующим прогоном
  (`prepare_run` → `bench_cdc_reset_pacing`, `run_cdc_apply.sh:402`);
* sysbench в client-контейнере продолжает работать до конца `--time`, и следующий прогон честно
  отказывается (`common.sh:894-898`) — это нормально;
* **правила ProxySQL не восстанавливаются**. `proxy_snapshot_rules` пишет снимок в
  `<run>/proxy-rules-before.tsv`, `proxy_restore_rules` вызывается только из `cleanup`, то есть при
  SIGKILL не вызывается вообще. Если прогон убит в сценарии D, остаётся `rule_id=90`
  (`match_pattern='^SELECT '`, `destination_hostgroup=30`, `apply=1`), и **ни один** следующий запуск
  его не удаляет и не проверяет: `run_checks` смотрит только бэкенды и `rule 1`.
  Дальше C меряет уже не то, что заявлено: `b` все правила выключает (и «восстанавливает» унаследованный
  `rule 90`), а в `c` все `SELECT`, не попавшие в правило 1 (это весь OLTP-поток sysbench), уходят в
  hostgroup 30, то есть в DuckDB-реплику. При этом `proxy_route_check` и `proxy_verify_report_digests`
  проверяют только отчётные запросы (они матчатся правилом 1), пишут `route_ok=1` — маршрутная проверка
  молчит, а TPS в C получается для гибридного маршрута writes->InnoDB / reads->DuckDB.
  Хуже: если оператор перезапускает с `--force-label`, `bench_prepare_base_dir` (`common.sh:455-462`)
  сносит `<label>` вместе с `proxy-rules-before.tsv` — единственной записью исходного состояния правил.

Фикс (3 строки + проверка): `rule_id=90` зарезервирован харнессом — удалять его на старте
(`bench_proxy_catchall_remove`) и в `--check` показывать как FAIL, если он активен; снимок правил
класть вне каталога метки (например, `local/artifacts/bench/.proxy-rules/before-<ts>.tsv`) и в `cleanup`
писать «правила восстановлены: да/нет» в meta.

### 1.4. `kill -0` и переиспользование PID

**Severity: minor.** `common.sh:347-364` (`bench_lock_holder_state`).

`kill -0 "$pid"` возвращает 1 и при `EPERM` — то есть лок, который держит процесс **другого
пользователя** на том же хосте, классифицируется как `dead` и перехватывается молча
(`common.sh:408-411`). Обратная крайность: если PID убитого прогона успел достаться чужому
процессу, лок будет считаться `alive`, и харнесс будет советовать «дождитесь завершения того
прогона» до `--force`.

Фикс: различать `EPERM` (считать `alive`) и записывать в owner время старта процесса
(`ps -o lstart= -p PID`) или boot-id — сравнивать при проверке.

### 1.5. Что при `--force` и что при втором прогоне — подтверждено

* Второй прогон действительно **не трогает контейнеры** в `run_cdc_apply.sh` и `run_proxysql.sh`:
  `bench_lock_acquire` стоит до `bench_prepare_base_dir` и до `preflight` (`run_cdc_apply.sh:636-639`,
  `run_proxysql.sh:677-680`), а до лока выполняется только разбор аргументов и чтение `local/.env`.
  В `run_queries.sh` это **не так** — см. 1.6.
* `--force` живой прогон не сносит — проверено:

```
=== case 2: --force against an alive owner on this host
[01:02:08] Wait for that run to finish; it releases the lock when it exits.
inner_rc=75
```

### 1.6. `run_queries.sh` берёт лок после обращения к стенду

**Severity: minor.** `bench/run_queries.sh:156-237` (preflight), `:244` (`bench_lock_acquire`).

До лока успевают выполниться `bench_require_stand`, `check_tables_present` и для `--target proxysql`
три запроса через ProxySQL, один из которых (`SELECT id,k FROM sbtest1 ORDER BY k LIMIT 1`, строка 231)
уходит в hostgroup 30, то есть **в DuckDB реплики**, пока другой прогон меряет латентность DuckDB.
README (`bench/README.md:79-85`) обещает, что второй запуск контейнеры не трогает — для этого раннера
обещание неверно.

Фикс: поднять `bench_lock_acquire` выше preflight (он не требует ни `.env`, ни контейнеров).

### 1.7. Мусор в каталоге локов

**Severity: nit.** `common.sh:400-404`, `:433-437`.

`$lock.gate` создаётся и никогда не удаляется:

```
stand-local.lock.gate
```

Плюс: `flock(1)` есть не на всяком macOS (в стоковой системе его нет) — тогда сериализация
проверки/перехвата молча выключается; `mkdir` остаётся атомарным, но окно гонки при перехвате
мёртвого лока расширяется. Фикс: удалять `.gate` в `bench_lock_release`, а `flock` заменить на
`mkdir`+`ln -s`-атомарность или на `python3`-лок, который есть всегда (python3 всё равно требуется).

---

## 2. Метки

### 2.1. Заявленное — работает

* Отказ на существующую непустую метку — `common.sh:449-464`, вызывается **после** лока
  (`run_cdc_apply.sh:638`, `run_proxysql.sh:679`, `run_queries.sh:260`) и **до** любой нагрузки.
  Smoke-тест проверяет и отказ (rc=1), и `--force-label` (rc=0, каталог пуст).
* Проверка пути: `bench_validate_label` (`common.sh:144-152`) плюс `case $dir in "$BENCH_ARTIFACTS_ROOT"/*)`
  (`common.sh:451-454`) — `../escape`, `.`, `..` отбиваются (smoke, `tests/smoke.sh:118-121`).
* `--force-label` — `rm -rf` каталога метки и создание заново (проверено: остаётся пустой).

### 2.2. Очистка `events.jsonl` — сделана верно, в двух местах

`common.sh:295-301` (`bench_event_reset`) и вызовы в `run_cdc_apply.sh:567`, `run_proxysql.sh:576`,
`run_queries.sh:265`; плюс `summarize.py:154-163` берёт **последнее** событие каждого имени, а
`bench_start_sampler` обнуляет `samples.csv` (`common.sh:978`). То есть окна нового прогона не могут
определиться событиями старого — двойная защита, это ровно то, что просил H2. Замечаний нет.

### 2.3. `--force-label` удаляет снимок правил ProxySQL

**Severity: minor.** `common.sh:455-462` + `run_proxysql.sh:314-318`.

Снимок правил (`proxy-rules-before.tsv`) лежит внутри `<label>/run-N/`, поэтому «перезапустить с
`--force-label`» после аварии = потерять исходное состояние правил. Связано с 1.3. Фикс: см. 1.3 —
снимок вне каталога метки и/или `proxy-restore` по файлу из предыдущего прогона.

---

## 3. Коды возврата

### 3.1. Согласованы между раннерами и `summarize.py`

Проверено статически по всем точкам выхода:

| код | кто ставит | где |
|---|---|---|
| 0 | нормальный выход (`FINAL_RC`) | `run_cdc_apply.sh:668`, `run_proxysql.sh:709`, `run_queries.sh:351` |
| 3 | `bench_partial` → `FINAL_RC=3` (любой partial-прогон, упавший label-summary) | `run_cdc_apply.sh:615,653`, `run_proxysql.sh:620,694`, `run_queries.sh:331,349` |
| 1 | `bench_die` (`common.sh:101-104`) | везде |
| 2 | `bench_usage_error` (`common.sh:106-110`) | везде |
| 75 | `bench_lock_busy` (`common.sh:366-388`) | везде |

`bench_status_from_rc` (`common.sh:166-172`: 0→ok, 3→partial, иначе failed) используется всеми тремя
trap-ами (`run_cdc_apply.sh:626`, `run_proxysql.sh:637`, `run_queries.sh:252`) и совпадает с тем, что
пишет `run_one`/`meta_flush`. `remote/run_queries.py:244-251` (0/3/1) и `run_queries.sh:329-333`
согласованы, `run_proxysql.sh:486-490,505-524,542-560` тоже. `summarize.py` возвращает только 0/2,
и все вызовы трактуют не-ноль как partial — это осознанно и задокументировано.

### 3.2. Асимметрия в сценарии D

**Severity: minor.** `run_proxysql.sh:505-509` против `:518-522`.

Если падает *прямой* прогон набора запросов в DuckDB — `bench_die` (rc 1), если *через ProxySQL* —
только `bench_partial` (rc 3). Это сравнение «direct vs proxied»: без второй половины сценарий
бессмысленен, поэтому логично либо оба 1, либо оба 3 (с записью в meta, какая половина потеряна).

### 3.3. Partial-прогон выходит 3, но в rollup не попадает

**Severity: minor.** `summarize.py:998-1001`, `run_queries.py:249-250`, `README.md:101-102`.

Код 3 документирован как «артефакты пригодны» (`run_cdc_apply.sh:110-111`, `README.md:96`), а rollup
берёт только `status == ok`. На практике: 8 запросов × 3 повтора × 3 прогона, и **одна** транзиентная
ошибка (`run_queries.py:249` → rc 3) выбрасывает весь прогон из медиан; при `--runs 1` в сводке
останется «Успешных прогонов нет». Доказательство на фикстуре:

```
Прогонов всего: 2; включено в сводку: 1; исключено (status != ok): 1
```

Фикс: либо включать partial-прогоны с пометкой в таблице (и отдельной строкой «средние только по ok»),
либо флаг `--include-partial`, либо хотя бы выводить это предупреждение в начало `summary.md`, а не
только списком исключённых.

### 3.4. Что не задокументировано

**Severity: nit.** Прерванный прогон (SIGINT/SIGTERM) выходит 130/143 и получает `status: failed`
(`cleanup` → `bench_status_from_rc`), но в `--help`/`README` таблица кодов ограничена 0/1/2/3/75.
Стоит добавить строку «130/143 — прерван, status=failed».

---

## 4. Медианы и rollup

### 4.1. Упавшие запросы исключены — да

`summarize.py:572-596`: при `status != ok` увеличивается `errors` и делается `continue` **до**
накопления `latency_ms`, `rows` не суммируются. Дополнительно считаются `attempts`, `errors`,
`error_rate` и печатается список `target/query: ошибок N` (`:839-846`). Фикстура закрепляет это
(`tests/make_fixture.py:107-108` — «999999 ms» у ошибки): smoke проверяет `attempts=2, errors=1, n=1,
median=50`. Замечаний нет.

### 4.2. Rollup по нескольким прогонам — методологически верно

`summarize.py:905-974`: медиана считается по значениям метрики **в прогонах** (`statistics.median(run_values)`),
а не по всем сэмплам — это правильный уровень агрегации (без псевдорепликации); дополнительно
`min..max` и CV по прогонам. `ROLLUP_KEYS` (`:98-115`) смешивает `mean` по окну и `p95` по секундным
интервалам — это отражено в README (`:210`), но не в заголовке таблицы rollup; стоит подписать.

### 4.3. Строки запросов не ограничены окном измерения

**Severity: minor.** `summarize.py:572-596` не использует `build_windows`.

В сценарии C отчётный поток стартует **до** `measure_start` и живёт **после** `load_end`
(`run_proxysql.sh:471-480`, плюс `Scheduler` останавливается только на границе прохода —
`remote/run_queries.py:106-119`), а `collect_queries` берёт все `phase=measure` строки. В итоге
«латентность отчётов под OLTP» смешивает нагруженные и ненагруженные выполнения. Фикс: фильтровать
строки по окну `measure` (данные для этого уже есть в `events.jsonl` и `started_epoch`).

### 4.4. Порядок `run-*`

**Severity: nit.** `summarize.py:983` — `sorted(glob('run-*'))` лексикографический, при `--runs 10`
колонки идут `run-1, run-10, run-2`; значения при этом подписаны правильно (`:924` берёт `meta.run`),
то есть страдает только читаемость. Фикс: натуральная сортировка.

---

## 5. Фолбэки метрик плагина

### 5.1. В shell — корректно

`common.sh:616-641` (`bench_cdc_pick` по существованию, `bench_cdc_pick_value` — ещё и по числовому
значению), `:645-656` (backlog: `pick_value` → `pick` → `bench_die` с внятным сообщением),
`:669-677` (`bench_cdc_backlog` отказывается читать пустое как 0), `:710-726` (`bench_cdc_require_metrics`).
Smoke покрывает: `pending_records` выбирается, `backlog_records` предпочитается, пустое значение
предпочтительной переменной уступает `pending_records`, пустое и отсутствующее — ошибка, не ноль.
«Оба отсутствуют» → `bench_die` с текстом «is the CDC module loaded?» — то, что нужно.

### 5.2. В `summarize.py` фолбэк не работает — метрика молча пропадает

**Severity: major.** `summarize.py:346-350` (`pick_column`), `:374-377`, `:391-402`, `:353-363`.

`pick_column` выбирает первое **существующее** имя колонки и не смотрит на данные;
`non_numeric_count` (`:353-363`) пустые строки пропускает, поэтому предупреждения тоже нет.
А `samples.csv` всегда содержит **все** `Duckdb_cdc*` переменные (`README.md:202-206`,
`remote/sample_metrics.py:76-89`), то есть ситуация «колонка есть, значения пустые» достижима —
именно её и должен был закрыть фолбэк.

Доказательство (синтетический `samples.csv`: `backlog_records` пустой, `pending_records` заполнен;
`src_transactions` пустой, `received` заполнен):

```
== metrics present in the measure window:
keys: ['applied_per_s']
backlog present: False
source present: False
warnings:  (ни одного про backlog/source — только про отсутствующие колонки)
```

То есть раннер честно ждал бэклог по `pending_records` (и это видно в `run.log`), а сводка не
содержит ни `backlog_records`, ни предупреждения. Это же противоречит `README.md:236-238`
(«`summarize.py` выбирает доступное имя по заголовку `samples.csv`, пишет в warnings, какой фолбэк
использован»).

Фикс: выбирать колонку по данным — перебирать кандидатов и брать первого, у которого в окне ≥2
числовых значения (`source_per_s`: `src_transactions` → `received`; `backlog_records`:
`backlog_records` → `pending_records`); про пустого предпочтительного — писать warning.

### 5.3. Выбранная переменная не попадает в meta, а `bench_cdc_src_name` — мёртвый код

**Severity: minor.** `common.sh:658-667` (не вызывается нигде — проверено `grep`, 1 вхождение =
определение), `:719` (для источника используется `pick_value`, а не `pick`), `:725` (имя только в лог).

В `meta.json` нет ни `cdc_backlog_var`, ни `cdc_source_var` — а это ровно тот факт, ради которого
делались фолбэки: по артефакту нельзя сказать, что именно мерили. Плюс два разных правила выбора
(по существованию в мёртвой функции, по числовому значению в рабочей). Фикс:
`bench_meta_set cdc_backlog_var "$BENCH_CDC_BACKLOG_NAME"` рядом с `bench_log` в
`bench_cdc_require_metrics`, `bench_cdc_src_name` удалить.

### 5.4. `--check` и прогон выбирают по разному правилу

**Severity: minor.** `run_cdc_apply.sh:300-312` (`bench_cdc_pick`, только существование) против
`common.sh:710-726` (`pick_value`, числовое значение). `--check` может напечатать PASS на переменной,
которая пустая, и прогон после этого упадёт с «exists but returns no numeric value». Фикс: один
picker на оба места.

---

## 6. Фикстура

### 6.1. H3 закрыт, полнота проверяется только по числу таблиц

`run_cdc_apply.sh:341-366` (`ensure_source_fixture`): при `count > 0` и непустом списке отсутствующих
таблиц — отказ с подсказкой `--force-fixture`; `--force-fixture` вызывает `sysbench cleanup` и только
потом `prepare`; после `prepare` список недостающих перепроверяется (`:362-365`). Это корректно.
`--force-fixture` разрушителен и задокументирован (`README.md:50-56`).

Замечание: `bench_sysbench_cleanup` вызывается с `$TABLES`, поэтому «лишние» sbtest-таблицы
(например, `sbtest9..12` от прошлого запуска с `--tables 12`) не удаляются и остаются в source;
на проверку реплики это не влияет, но стенд засоряется. Фикс: перед cleanup перечислить
фактические `sbtest[0-9]+` и удалить их все.

### 6.2. Размер фиксируется, но не сверяется — тихая подмена нагрузки

**Severity: major.** `common.sh:868-872` (`bench_meta_fixture_facts`), `:851-866`
(`bench_measure_source_fixture`), `run_cdc_apply.sh:341-366`, `common.sh:874-882`
(`bench_require_source_fixture`). `grep -rn table_size_measured bench/` даёт только запись в meta и
печать в `summary.md:760`; ни одного сравнения с `--table-size` нет.

Что происходит: `--table-size 100000` при фикстуре на 10 000 строк (или наоборот) проходит все
проверки. sysbench генерирует `id` в диапазоне `--table-size`, поэтому `UPDATE ... WHERE id=N` для
N > 10 000 обновляет 0 строк, а point-SELECT возвращает пусто: TPS остаётся похожим, а работы
(и объёма binlog, который читает CDC) становится меньше — то есть **заявленная нагрузка не та**,
и два прогона с разными фикстурами становятся несравнимы. В meta при этом остаются оба числа
(`table_size_requested=100000`, `table_size_measured=10000`), но никто на них не смотрит;
`README.md:449-450` перекладывает сверку на читателя.

То же и для набора 2: `bench_require_source_fixture` (`common.sh:874-882`) проверяет только
`count >= tables`.

Это уже отмечалось соседним ревью: `docs/reviews/perf-optimizations.md:13` («сверяется и не блокирует»)
и `:149`. Фикс: после `bench_measure_source_fixture` сравнить `BENCH_FIXTURE_ROWS` с `$TABLE_SIZE`
(допуск, скажем, 5 %): при расхождении — `bench_partial` (или отказ) с явным текстом «фикстура 10 000
строк, запрошено 100 000: либо `--table-size 10000`, либо `--force-fixture`»; писать в meta
`fixture_consistent=1/0`.

### 6.3. Мелочи по артефактам фикстуры

**Severity: nit.** `run_cdc_apply.sh:356,361` пишут `sysbench-cleanup.txt`/`sysbench-prepare.txt` в
корень метки, а `collect_sysbench` (`summarize.py:545-548`) читает только `run-N/sysbench-*.txt` —
вывод prepare/cleanup не попадает ни в `summary.json`, ни в rollup. Плюс `status-release.txt` нет
вовсе (есть только `status-prepare.txt`/`status-end.txt`, `run_cdc_apply.sh:406,603`), хотя для
drain/paced состояние счётчиков в момент `release` — самый интересный срез (`samples.csv` его
покрывает приблизительно, 1 Гц).

---

## 7. Digest: `tools/sql_digest.py`

### 7.1. Для текущего набора запросов — корректно

Проверено прогонами инструмента:

* литералы: строки (с `''`-эскейпом) и числа -> `?`; `1.5e3` -> `?`;
* идентификаторы с цифрами не портятся: `sbtest1`, `sbtest_2` остаются как есть;
* комментарии (`--`, `#`, `/* */`) вырезаются, кавычки при этом не ломаются;
* `;` в конце игнорируется: строка `... LIMIT ?;` из digest-таблицы матчится (`rc=0`);
* пробелы не важны (главный смысл фикса): digest `SELECT id, k FROM ...` матчит `SELECT id,k ...`
  (`rc=0`), то есть старый баг с «`id, k` не матчит `id,k`» действительно закрыт;
* все 8 файлов дают осмысленную каноническую форму (напр. 03 ->
  `SELECTid,kFROMsbtest1ORDERBYkLIMIT?`), `01` совпадает с зафиксированным в smoke ожиданием.

### 7.2. Краевые случаи, которые сломаются на «сложных» запросах

**Severity: minor.** `tools/sql_digest.py:32-33` (регэкспы), `:63-81` (комментарии).

* **Знак числа**: `_NUMBER_LITERAL` включает `[-+]?`, поэтому `WHERE k = -1` -> `k=?`. Если
  ProxySQL трактует `-` как оператор, а не как часть литерала (наиболее вероятное поведение его
  токенайзера — но это надо подтвердить на живом стенде), digest будет `k = -?` и совпадения не будет:
  ```
  sql_digest: SELECTidFROMtWHEREk=?
  "proxy":    SELECTidFROMtWHEREk=-?     <-- кандидат на вечное расхождение
  ```
  Сейчас отрицательных литералов в `bench/queries` нет, но инструмент общий.
* Что при этом работает правильно: `#` внутри идентификатора в обратных кавычках не вырезается
  (проверено: канон сохраняет `a#b`), `#`-комментарий в конце строки и `/* */` вырезаются,
  строковые литералы с `''` не ломаются.
* **`--` без пробела**: MySQL считает `--` комментарием только перед пробелом/управляющим
  символом, а инструмент — всегда: `SELECT 5--3 AS x` -> `SELECT?` (вся правая часть съедена).
  Для файла и для digest-строки искажение одинаковое, поэтому обычно «самосогласовано», но
  ломается, как только ProxySQL расставит пробелы иначе.
* **Точное равенство строк**: любое отличие реального `digest_text` (усечение по
  `mysql-query_digests_max_digest_length`, иное форматирование) даёт «нет строки» — и сценарий C
  либо падает (`run_proxysql.sh:462-464`), либо уходит в partial на каждом прогоне.

Фикс: (а) не «съедать» знак — `(?<![\w.$)])-?\d...` только когда `-` отделён оператором;
(б) для `--` требовать `[ \t\r\n]` после; (в) при неудаче матчинга печатать 3 ближайших
`digest_text` из таблицы (или принимать совпадение по префиксу канонической формы), чтобы сбой
диагностировался за минуту, а не чтением кода.

### 7.3. Фикстура smoke — рукописная, «реального digest-text» в тесте нет

**Severity: minor.** `tests/smoke.sh:179-185`; заявление `README.md:413` («на реальном digest-text
ProxySQL»).

Обе «digest-строки» в тесте написаны в самом тесте (`printf '30\t7\tSELECT id,k ...'`), то есть
проверяется согласованность инструмента с самим собой, а не с ProxySQL. Единственный реальный
контракт (как ProxySQL нормализует `COUNT (*)`, `%`, `LIMIT`) нигде не зафиксирован. Пока это не
проверено на живом стенде, сценарий C — единственное место, где расхождение вылезет, и вылезет
жёстким отказом. Фикс: сохранить одну настоящую строку `stats_mysql_query_digest` (например,
`03_order_by_k`) в `tests/fixtures/proxysql-digest.tsv` и матчить по ней.

### 7.4. Два разных формата TSV в одном харнессе

**Severity: nit.** `common.sh:1022-1028` (`bench_proxy_digest_dump`: hostgroup, digest_text, count,
sum_time, sum_rows) против `:1037-1039` (`bench_proxy_digest_rows`: hostgroup, count_star, digest_text),
который ожидает `sql_digest.py:108-114`. Если подать dump в `--match`, получится `rc=1` и «нет строки»
без объяснения (проверено: 4-колоночная строка -> `rc=1`). Фикс: один формат (или `--match --dump`).

---

## 8. Метаданные

### 8.1. Что уже есть (и это заметный шаг вперёд)

`common.sh:1161-1187` (`bench_record_versions`), `:1105-1128` (sha256 харнесса), `:1130-1145`
(sha256 набора запросов), `:1147-1159` (git describe/commit/dirty): пишутся `source_version`,
`replica_version`, `client_sysbench`, `proxysql_version`, `bench_version` (version + git describe +
dirty), `git_commit`, `bench_files_sha256`, `queries_sha256`, `{source,replica,client,proxysql}_image`
как `ref@sha256`, `duckdb_so_sha256`/`cdc_so_sha256` (пути совпадают с Dockerfile:
`local/images/mariadb/Dockerfile:73-74`), `client_cpu`, `client_mem_kb`, `NanoCpus` source/replica,
`docker_server_version`, `controller_uname`, `clock_offset_s` (в наборе 1). Из этого уже можно понять,
что мерили. `summary.md` печатает почти всё (`summarize.py:733-769`).

### 8.2. Нет хоста docker и нет выбранных имён переменных

**Severity: minor.** `common.sh:1181-1186`, `:1161-1187`.

* `controller_uname` — это `uname` **контроллера** (Mac), а контейнеры живут на homelab; ядро/хостнейм
  docker-хоста не пишутся вовсе (`docker_server_version` — только версия демона). Читатель может
  принять `Darwin arm64` за характеристику стенда. Фикс: `docker info --format` (NCPU, MemTotal,
  KernelVersion, OperatingSystem, Name).
* Нет `cdc_backlog_var`/`cdc_source_var` (см. 5.3) — по meta нельзя понять, какая переменная
  измерялась.
* Настройки движка, которые README (`:451-453`) обещает в meta, там **отсутствуют**:
  `grep -rn duckdb_max_threads bench/` даёт только `run_cdc_apply.sh:334-339` (`record_settings`) и
  текст README. То есть `duckdb_max_threads`/`vacuum_online` пишутся только в
  `run-N/settings-replica.txt`, который `summarize.py` не читает и который есть только у набора 1.
  Для сравнения с AWS-прогонами это ключевые параметры. Фикс: вытащить `SHOW VARIABLES LIKE 'duckdb%'`
  в meta (или хотя бы хеш `settings-replica.txt`).

### 8.3. Идентичность харнесса включает документацию

**Severity: nit.** `common.sh:1105-1128`, набор суффиксов `{'.sh','.py','.sql','.md'}` (`:1111`).
Правка `bench/README.md` меняет `bench_files_sha256`, то есть два прогона на одном и том же коде
получают разную «идентичность харнесса». Фикс: хешировать только `.sh/.py/.sql`; README — отдельным полем.

### 8.4. `meta.env` пишется дважды — безопасно

`bench_meta_set` дописывает (`>>`), `write_meta.py:20-29` берёт последнее значение по ключу, а
`meta.env` обнуляется в начале прогона (`run_cdc_apply.sh:566`, `run_proxysql.sh:575`,
`run_queries.sh:263`). `status` перезаписывается после `summarize.py` (`:606-611`), `finished_at` — в
trap. Замечаний нет.

---

## Что проверено статически

* `git show de0d5c1 -- bench/` целиком. `git diff HEAD -- bench/` пуст: код под ревью — ровно коммит
  (в рабочем дереве одновременно правятся чужие каталоги `ansible/`, `local/`; их я не трогал).
* Прочитаны все изменённые файлы: `lib/common.sh`, `run_cdc_apply.sh`, `run_proxysql.sh`,
  `run_queries.sh`, `summarize.py`, `remote/run_queries.py`, `remote/sample_metrics.py`,
  `tests/make_fixture.py`, `tests/smoke.sh`, `tools/sql_digest.py`, `tools/write_meta.py`, `README.md`.
* `bash -n` по изменённым скриптам и `py_compile` по изменённым `*.py` — чисто; кроме того `smoke.sh`
  сам прогоняет `bash -n` по всем `*.sh` и `ast.parse` по всем `*.py` — тоже PASS.
* `bash bench/tests/smoke.sh` — **все проверки PASS**, rc=0 (включая лок, метки, фолбэки shell,
  две фикстуры summarizer, digest, гигиену).
* Лок: сценарии «живой владелец + `--force`» (75), «мёртвый PID» (перехват), «чужой host + `--force`»
  (перехват), «старый владелец отпускает после перехвата» (лок исчезает — баг 1.1), мусор `.gate`,
  имена лока при `--context`/`DOCKER_HOST`.
* Summarizer: синтетический `samples.csv` с пустой предпочтительной колонкой (баг 5.2) и rollup с
  `ok`+`partial` (поведение 3.3); штатные фикстуры — без изменений.
* Digest: 12 проб (литералы, строки, `--`/`#`/`/* */`, `sbtest1`, отрицательное число, `5--3`,
  `;` в digest-строке, лишний пробел после запятой, регистр, 4-колоночный TSV, канон всех 8 запросов).
* Сверка кодов возврата по всем точкам `exit`, `bench_die`, `bench_usage_error`, `bench_lock_busy`
  в трёх раннерах и в `bench_status_from_rc`; сверка с `remote/run_queries.py` и `summarize.py`.
* `grep` по `table_size_measured`, `duckdb_max_threads`, `catchall`/`rule 90`, `BENCH_CDC_*_NAME`,
  `status-*.txt`, мёртвым функциям (`bench_sha256_file`, `bench_cdc_src_name`).

**Ограничения:** shellcheck в системе нет (как и в прошлом ревью); живой стенд не запускался
(`duckdb_cdc.so` не загружен, снимка нет), поэтому всё про поведение плагина, ProxySQL и sysbench
выведено из кода и документации, а не из чисел.

## Что нужно проверить прогоном (по приоритету)

1. **Сценарий C на живом стенде** — главный риск digest-фикса: совпадение канонической формы с
   реальным `digest_text`. Ожидание: `route_ok=1` и `summary.md` с `proxied report` строками. Если
   нет — смотреть `proxysql-digest-c.tsv` и сравнить глазами с выводом `sql_digest.py --file`.
2. **Порядок лока в `run_queries.sh`** (1.6) и «второй прогон не трогает контейнеры» для него же —
   проверить `docker events`/`docker inspect` во время второго запуска.
3. **Перехват после SIGKILL** (1.3): убить `run_proxysql --scenario d` в середине, затем
   `SELECT * FROM runtime_mysql_query_rules WHERE rule_id=90` — правило должно остаться (баг),
   затем запустить C и убедиться, что `route_ok=1` при фактически неправильной маршрутизации OLTP.
4. **`--force` после зависшего прогона** (1.1): убить прогон в состоянии «висит на `docker exec`»,
   запустить второй с `--force`, дать первому завершиться, проверить, что лок второго исчез.
5. **Фикстура с несовпадающим размером** (6.2): `--table-size` вдвое меньше/больше фактического,
   снять `sysbench-measure.txt` и `Duckdb_cdc_applied` — увидеть, что числа «нормальные», хотя
   workload другой; после фикса ожидается отказ/warning.
6. **Фолбэк метрик** (5.2): если на стенде появится сборка с обоими именами (`backlog_records` и
   `pending_records`) — проверить, что `summary.json` содержит бэклог.
7. **Коды возврата end-to-end:** `--runs 3` с одной искусственной ошибкой запроса → rc=3,
   `status: partial`, прогон в списке исключённых; прогон, не дождавшийся догона, → rc=3, а не 0.

## Что осталось (вне этого ревью)

* Правки по 1.1-1.3, 5.2, 6.2 — код `bench/` не менялся по условию задачи.
* `bench/branching/` (коммит 28517bd) в объём не входил.
* Сверка имён переменных плагина с реальной сборкой 2.0.2 (роль ставит `cdc_plugin_version: 2.0.2`) —
  по-прежнему требует одной команды на стенде: `SHOW GLOBAL STATUS LIKE 'Duckdb_cdc%'` и diff с
  ожидаемым списком.


## Ревью харнесса `bench/` (CDC apply + ProxySQL)

> Источник: `docs/reviews/bench-harness-review.md`

> **Статус на 2026-12-14.** Это снимок 2026-12-13. Закрыто: H1 (лок
> появился в `bench/lib/common.sh`: имя лока — по docker-endpoint и именам
> контейнеров, второй прогон получает код 75), Q1/Q3 (проба и
> `03_order_by_k.sql` без пробела после запятой), имена счётчиков
> (харнесс понимает оба набора — `backlog_records`/`src_transactions` и
> `pending_records`/`received`). Открыто то, что относится к данным: числа в
> `docs/measurements-local.md` §2 сняты до правок харнесса и переснимаются.
> Список внесённых правок — `docs/reviews/docs-fixes-applied.md`.

- Дата: 2026-12-13
- Объект: каталог `bench/` — 20 файлов, 4047 строк (`README.md`, три раннера, `lib/common.sh`,
  `summarize.py`, два python-хелпера, 8 SQL-файлов, smoke-тесты, `tools/write_meta.py`).
- Стенд: `local/` (docker compose `cdc-bench`: source, replica, client, proxysql; MariaDB 13.2.1,
  ProxySQL 3.0.13, CDC-плагин **не загружен**, снимка `sbtest1..8` на реплике нет).
- Режим: статический разбор кода + чтение живого стенда + несколько **read-only** проб
  (SELECT через ProxySQL и 2-секундный `oltp_point_select`). Код не правился; в стенде не менялось ничего,
  кроме строк, которые сами пробы дописали в `stats_mysql_query_digest`.
- **Дерево `bench/` редактировалось параллельно** другим агентом (mtime 23:39–00:00). Ревью
  относится к снимку от 00:03: `README.md 57f21164`, `lib/common.sh 6d7e9811`,
  `run_cdc_apply.sh 2c7099f6`, `run_proxysql.sh 6ca532c8`, `run_queries.sh 5b4a6368`,
  `summarize.py 7a2f6ee7` (правка в 00:00:38 — только единица измерения у `n`, +1 строка),
  `remote/*.py 7fd70025/159442bf`, `tests/*` — без изменений с 23:43.
  Номера строк относятся к этому снимку.

## Как проверялось

| Проверка | Команда / способ | Результат |
|---|---|---|
| Синтаксис bash | `bash -n` по всем `bench/**/*.sh` | чисто |
| Синтаксис python | `ast.parse` по всем `*.py` | чисто |
| Smoke-тесты | `bash bench/tests/smoke.sh` | `OK: bench harness smoke checks passed`, rc=0 |
| Режим `--check` | `bash bench/run_cdc_apply.sh --check` | 6 FAIL: плагин не загружен, снимка нет — сообщения по делу |
| Режим `--check` | `bash bench/run_proxysql.sh --scenario a --check` / `c --check` | a: 0 fail; c: 1 fail (нет снимка) |
| Живой прогон раннера запросов | `run_queries.sh --target replica --queries 04_join_small --repeats 2` | артефакты, CSV, summary — ок |
| Частичный провал | `run_queries.sh --queries 01_group_by_bucket,04_join_small` | rc=0, `status: ok` при 1 ошибке из 2 |
| Идемпотентность | повторный запуск с тем же `--label` | `events.jsonl` дописался (4 строки на 2 запуска) |
| Маршрутизация ProxySQL | пробы `SELECT id, k …` и `SELECT id,k …` через :6033 + `stats_mysql_query_digest` | решающий эксперимент, см. Q1/Q3 |
| Digest-нормализация | `SELECT hostgroup, digest_text FROM stats_mysql_query_digest` | литералы → `?`, пробелы после запятых убраны |
| Планы запросов | `EXPLAIN` всех 8 запросов на source | 03 — `Using index`, 20 строк; 02 — полный скан PK |
| DuckDB-совместимость | запросы 01/03/04/07 на живой `ENGINE=DuckDB` таблице реплики | все четыре выполняются |
| Парсер sysbench | реальный вывод sysbench 1.0.20 → `summarize.parse_sysbench` | интервалы и финальные строки разбираются |
| Имена метрик | `plugin.cc:1170-1235` (массив `status[]`), `grep` по репозиторию | 65 переменных; 3 из 12 используемых харнессом отсутствуют |
| Схема/фикстура | `information_schema.TABLES`, `ansible/roles/{bench,cdc_plugin}` | `cdc_bench`, `sbtest1..8` — совпадает |

**Сводка: 2 blocker, 13 major, 20 minor (35 замечаний).** Блокеры: M1 (метрика бэклога называется иначе → `live`
измеряет фиктивный догон, `drain/paced` не стартуют) и Q1 (сценарий C падает на пробе перед
нагрузкой). За ними M2/M3 (две обещанные метрики не существуют), Q2 (проверка маршрутизации не
может пройти никогда), H1 (нет блокировки) и H2 (повторный прогон с той же меткой портит окна).

---

## 1. Bash: `set -euo pipefail`, обработка ошибок, идемпотентность, блокировки

| ID | Severity | Где | Суть |
|---|---|---|---|
| H1 | major | `lib/common.sh:453-461,555`; `run_proxysql.sh:299,440,529`; `run_cdc_apply.sh:403-404` | нет блокировки: два прогона на одном стенде ломают друг друга |
| H2 | major | `run_cdc_apply.sh:483-486`; `summarize.py:830-837` | повторный прогон с той же `--label` дописывает `events.jsonl`; старые `run-*` попадают в rollup |
| H3 | major | `run_cdc_apply.sh:289-304,29`; `ansible/roles/bench/defaults/main.yml:16` | `--create-fixture` не защищён от частичной фикстуры; `table_size` в meta — параметр, а не факт |
| H4 | minor | `run_cdc_apply.sh:542-544,311-319`; `lib/common.sh:313-320` | preflight до `trap`; `--enable-cdc` не откатывается; каждый прогон снимает чужой `apply_hold` |
| H5 | minor | `run_cdc_apply.sh:542`; `run_proxysql.sh:565` | `--label` не валидируется: `../` и абсолютный путь уводят артефакты |
| H6 | minor | `run_cdc_apply.sh:521`; `run_proxysql.sh:516` | падение `summarize.py` — только warning, `status` остаётся `ok` |
| H7 | minor | `lib/common.sh:170` vs `:181-190` | `started_at/finished_at` — часы контроллера, сэмплы и события — часы контейнера |
| H8 | minor | `lib/common.sh:147-155` | требуются все три пароля даже когда нужен один |
| H9 | minor | `run_cdc_apply.sh:202` | dry-run обещает `<label>/<scenario>/run-N`, при одном сценарии каталога сценария нет |
| H10 | minor | `run_proxysql.sh:216` vs `:545` | `--check` для сценария B не проверяет реплику, а `preflight` её требует |

**Что проверено и подтвердилось.** `set -euo pipefail` есть во всех трёх раннерах; кавычки
расставлены аккуратно (единственное «подозрительное» место — намеренный идиом
`${SCENARIOS[@]+"${SCENARIOS[@]}"}`); есть `trap cleanup EXIT INT TERM` во всех раннерах; удалённый
каталог хелперов уникален (`/tmp/cdc-bench-harness/<label>-<scenario>-<run>-$$`) и удаляется по
маске; `meta.env` перезаписывается; `rule_id=90` создаётся через `DELETE`+`INSERT` (идемпотентно);
правила ProxySQL восстанавливаются из снимка даже при ошибке; пароли не попадают в argv
(`MYSQL_PWD`/`BENCH_DB_PASSWORD` через `docker exec -e`); IPv4-литералов нет.

### Детали

**H1. Два одновременных прогона не изолированы.**
Блокировки нет ни в одном раннере (`flock`/lock-файла в `bench/` нет). `bench_require_no_sysbench`
(`lib/common.sh:453`) проверяет клиент только **перед** фазой, поэтому оба процесса успешно проходят
preflight и дальше мешают друг другу: `bench_cleanup_sysbench` делает `pkill -x sysbench`
(`:460`), `bench_stop_sampler` — `pkill -f '/remote/sample_metrics.py'` (`:555`),
`run_proxysql.sh:529` — `pkill -f '/remote/run_queries.py'`; `fill_backlog` ставит
`duckdb_cdc_apply_hold=ON` (замораживает чужой `live`); сценарий B выключает **все** правила
ProxySQL (`run_proxysql.sh:396`), D стирает `stats_mysql_query_digest` (`:440`), а `trap` первого
завершившегося процесса вернёт правила/снятие hold посреди второго прогона.
Доказательство: `grep -rn flock bench/` — пусто; `run_cdc_apply.sh:306-330` (preflight) не содержит
проверки «кто-то уже идёт».
Как исправить: `flock -n $BENCH_ARTIFACTS_ROOT/.bench.lock` (или lock-файл в `/tmp` с pid+started_at
и внятным сообщением), плюс `--force` для осознанного запуска поверх; `pkill` заменить на
PID-файл конкретного прогона.

**H2. Повторный прогон с той же меткой дописывает события и оставляет старые прогоны.**
`run_one` создаёт каталог и чистит только `meta.env` (`run_cdc_apply.sh:485-486`); `events.jsonl`
и `run.log` только дописываются (`lib/common.sh:53,181-190`). `summarize.find_event` берёт **первое**
событие с нужным именем (`summarize.py:135-142`), поэтому окна считаются по прошлому запуску.
Метки в примерах README фиксированные (`--label apply-speed-2026-01`, `README.md:81`) — это ровно
тот сценарий.
Доказательство (живой запуск): `run_queries.sh --label q-ok` дважды подряд →
`wc -l events.jsonl = 4` и два `prepare_done` с разными `epoch` (1797202607.26 и 1797202609.23).
Второй эффект: `summarize.py <label>` берёт **все** `run-*` с `meta.json` (`summarize.py:830-834`),
поэтому прогоны, оставшиеся от прошлого запуска с `--runs 3`, попадут в медиану нового `--runs 1`.
Как исправить: в `run_one` — `rm -rf "$RUN_DIR"` (или `mktemp -d` + финальный `mv`), `bench_event`
начинать с `: > events.jsonl` на `prepare_start`; в `summarize` — фильтр по `meta.started_at`
или отказ, если в `run-N` уже есть события. Проще: отказывать в повторном использовании метки без
`--force`.

**H3. `--create-fixture` и размер фикстуры.**
`ensure_source_fixture` запускает `sysbench prepare` всегда, когда таблиц меньше `--tables`
(`run_cdc_apply.sh:293-303`). `prepare` в sysbench 1.0.20 не делает `DROP`, а делает `CREATE TABLE`
(`/usr/share/sysbench/oltp_common.lua:150,87`): на частичной фикстуре он упадёт на первой существующей
таблице, а отсутствующие (если дыра в начале диапазона) успеет создать — фикстура останется
полу-расширенной, а сообщение будет «sysbench prepare failed». Роль `ansible/roles/bench` этот случай
специально запрещает (`ansible/roles/bench/tasks/prepare.yml:30-37` — `assert` «0 или N», а перед `--force` вызывает
`cleanup`), харнесс — нет.
Второй дефект: `README:47` и `--table-size` (`run_cdc_apply.sh:29`, дефолт 100000) не сверяются с
фактом. Роль готовит фикстуру размером `bench_table_size: 10000000` (`ansible/roles/bench/defaults/main.yml:16`),
а на стенде сейчас 98 712 строк на таблицу. В `meta.json` пишется **запрошенный** `table_size`
(`run_cdc_apply.sh:497`), а не измеренный `COUNT(*)`: при фикстуре из роли числа будут помечены как
100k, хотя мерили 10M.
Как исправить: перед prepare — `assert count == 0` (или `--force`, тогда `sysbench … cleanup`, как в
роли); в meta писать фактическое `SELECT COUNT(*) FROM sbtest1` (и всех таблиц), а `table_size`
переименовать в `table_size_requested`.

**H4. Побочные эффекты вне зоны восстановления.**
`preflight` вызывается **до** установки `trap` (`run_cdc_apply.sh:543-544`), а внутри него
`--enable-cdc` делает `SET GLOBAL duckdb_cdc_enabled=ON` (`:311-319`) без `BENCH_CDC_TOUCHED` и без
отката: после любого прогона с `--enable-cdc` (и даже после падения в preflight) CDC остаётся
включённым. Кроме того `prepare_run` → `bench_cdc_reset_pacing` (`lib/common.sh:313-320`) **перед
каждым** прогоном снимает `apply_hold`/`reader_max_tps`, даже если их выставил оператор; это
задокументировано (`README:116-117`), но в отчёте не фиксируется, что состояние было перезаписано.
Как исправить: поднять `trap` выше `preflight`, вести `BENCH_CDC_TOUCHED` для `enabled` и писать в meta
исходные значения перед сбросом.

**H5-H10 (кратко).** H5: `BASE_DIR="$BENCH_ARTIFACTS_ROOT/$LABEL"` + `mkdir -p` — метка `../../x` или
`/etc/x` уводит запись за пределы артефактов; валидировать `[A-Za-z0-9._-]+`. H6: `summarize.py`
падает → `bench_warn`, а `status=ok` и прогон считается годным, хотя `summary.*` нет. H7:
`started_at`/`finished_at` пишутся часами контроллера (`bench_iso_utc`), окна — часами клиента; при
удалённом docker context они разъедутся. H8: `bench_load_env` требует `MONITOR_PASSWORD` и
`PROXYSQL_ADMIN_PASSWORD` даже для `run_queries.sh --target replica`. H9: `print_plan`
(`run_cdc_apply.sh:202`) обещает `<base>/<scenario>/run-N`, но при одном сценарии `LABEL_DIR=BASE_DIR`
(`:535-539`). H10: `run_checks` для B не требует реплику (`run_proxysql.sh:216`), а `preflight` — требует
(`:545`), т.е. `--check` может быть зелёным перед падением.

---

## 2. Python: сэмплинг, гонки, пропуски, формулы

| ID | Severity | Где | Суть |
|---|---|---|---|
| P1 | major | `summarize.py:484-494` | латентность **упавших** запросов попадает в median/p95 |
| P2 | major | `remote/run_queries.py:234`; `run_queries.sh:196-198` | частичный провал = rc 0 и `status: ok` |
| P3 | minor | `remote/sample_metrics.py:125` | набор колонок фиксируется по первому сэмплу |
| P4 | minor | `remote/sample_metrics.py:114-129` | `SHOW GLOBAL STATUS` читается неатомарно, `epoch` — до запроса |
| P5 | minor | `remote/run_queries.py:181-183` | на warmup соединение на каждый запрос не закрывается |
| P6 | minor | `summarize.py:332-335` | предупреждение только про **первую** отсутствующую колонку |
| P7 | minor | `summarize.py:225-226` vs `:211-222` | gauge — строгое окно, счётчики — ±1.5 с |
| P8 | minor | `summarize.py:169,284-298` | `UNKNOWN` в лаге/возрасте молча отбрасывается |

**Формулы, которые реально считаются** (`summarize.py`):

* `applied_per_s`, `source_per_s`, `batches_per_s` — `counter_metrics` (`:229-251`):
  `mean = (last−first)/(t_last−t_first)` по сэмплам в окне ±1.5 с; `p50/p95/p99` — по **интервальным**
  скоростям `(Δcounter/Δt)` между соседними сэмплами; `n` — число интервалов. Ресемплинг не
  делается, пропущенный сэмпл просто удлиняет интервал (скорость остаётся верной, точек меньше).
* `apply_lag_s`, `backlog_records`, `buffered_records` — `gauge_metrics` (`:225-226`): значения как
  есть, **без** допуска на края окна; median/p50/p95/p99/max.
* `apply_us_per_tx`, `apply_cpu_us_per_tx`, `batch_size` — `ratio_metrics` (`:254-281`):
  `Δчислитель/Δзнаменатель` по соседним сэмплам + `mean` по всему окну; интервалы с `Δзнаменатель=0`
  пропускаются; защита от сброса счётчика (`delta<0` → метрика не считается) есть.
* `commit_age_s` (`:284-298`): `epoch_сэмпла − Duckdb_cdc_applied_commit_timestamp`; значения
  `>1e15` делятся на `1e6`, `>1e12` — на `1e3` (мкс/мс → с). Отрицательный возраст теперь даёт
  предупреждение (`:357-361`).
* Окна (`:301-321`) строятся только из `events.jsonl`; `drain` закрывается по `cleared`, иначе по
  последнему сэмплу, а `cleared=0` попадает в `timings` (`:372-376`).

**Гонок не найдено.** Сэмплер — отдельный процесс, пишет файл построчно с `flush`
(`sample_metrics.py:130`); `summarize` читает его после `bench_stop_sampler`, т.е. после остановки.
В `run_queries.py` общий список результатов и выдача задач защищены `threading.Lock`
(`:104-119,142`), у каждого воркера своё соединение. Единственный «конкурентный» побочный эффект —
сценарий C, где поток отчётов и sysbench идут одновременно, но это замысел.

### Детали

**P1. Ошибки попадают в статистику латентности.**
`collect_queries` добавляет `latency_ms` в список **до** проверки статуса (`summarize.py:484-488`).
Доказательство (живой прогон `01_group_by_bucket,04_join_small` на реплике, где `sbtest1` нет):
в `summary.md` запрос `01_group_by_bucket` показан как `median 3.06 ms`, при этом единственное
исполнение — ошибка `Table 'cdc_bench.sbtest1' doesn't exist`, а в CSV `errors=1`. Читатель видит
«быстрый запрос», которого не было.
Как исправить: складывать латентности только для `status == 'ok'`, ошибки считать отдельно
(`errors`, `error_rate`); при `errors > 0` печатать в `summary.md` предупреждение.

**P2. Частичный провал выглядит как успех.**
`run_queries.py:234`: `return 0 if measured_rows and len(errors) < len(measured_rows) else 1` — то есть
rc=0, пока хоть один запрос прошёл. `run_queries.sh:196-198` на rc=0 пишет `status ok`.
Доказательство: тот же прогон — 1 ошибка из 2, `rc=0`, `meta.json: "status": "ok"`.
В сценарии D это значит, что «набор из 8 запросов в DuckDB» может фактически выполниться на одной
таблице из восьми и остаться в отчёте без пометки. Как исправить: rc≠0 при `errors>0` (или отдельный
код 3 = partial), `status: partial` в meta, и требовать полный набор таблиц (см. S1).

**P3-P8 (кратко).** P3: заголовок CSV строится по первому сэмплу (`sample_metrics.py:125`), позже
появившиеся переменные молча теряются, `--require-prefix` проверяет только первый сэмпл
(`:121-124`). P4: `epoch` берётся **до** `SHOW GLOBAL STATUS` (`:114-119`), а переменные читаются не
одним снапшотом — `applied` и `pending` могут быть сняты с разницей в длительность запроса (мс).
P5: `run_one([None], "warmup", …)` создаёт соединение и выбрасывает список-держатель — на каждый
warmup-запрос утекает соединение (`run_queries.py:181-183,164-166`). P6: цикл проверки колонок
делает `break` на первой отсутствующей (`summarize.py:332-335`); на симуляции с реальными именами
плагина предупреждение назвало только `src_transactions`, а `backlog_records` и
`apply_thread_cpu_us` исчезли без единого слова — именно поэтому M1-M3 не были замечены smoke-тестом.
P7: gauge-метрики считаются по строгому окну, счётчики — с допуском; для окон короче 2 с lag/backlog
могут не посчитаться вовсе. P8: `Duckdb_cdc_apply_lag_seconds`/`pending_age_seconds` возвращают строку
`UNKNOWN` при отсутствии соединения (`metrics.h:35-47`), `as_float` даёт `None`, сэмпл пропускается —
без предупреждения, и лаг может «исчезнуть» из отчёта целиком.

---

## 3. Метрики против реального кода плагина

Источник истины: `/private/tmp/rev3/dt-plugin/cdc/plugin.cc:1170-1235` — массив `status[]`,
65 переменных `Duckdb_cdc_*` (release-pair 2.0.1-2). Дополнительно сверено с `deploy/*.sh`
(legacy-скрипты проекта ходят в тот же плагин) и `docs/bench-methodology.md`.

| ID | Severity | Где | Суть |
|---|---|---|---|
| M1 | **blocker** | `lib/common.sh:371,407`; `run_cdc_apply.sh:328,362,429,462`; `summarize.py:35`; `README:141,174` | `Duckdb_cdc_backlog_records` **не существует** → `live` «догоняет» мгновенно, `drain/paced` не стартуют |
| M2 | major | `summarize.py:32`; `README:171` | `Duckdb_cdc_src_transactions` не существует (реально `Duckdb_cdc_received`) → `source_per_s` не считается |
| M3 | major | `summarize.py:38,349`; `README:177` | `Duckdb_cdc_apply_thread_cpu_us` не существует и не выводится плагином → `apply_cpu_us_per_tx` не считается |
| M4 | major | `summarize.py:352`; `plugin.cc:767` | `batch_size` = отношение **дельт gauge-метрики**, а не записей на батч |
| M5 | minor | `summarize.py:31`; `README:170-171,187` | `applied`/`received` — номер записи спула, не «транзакции»; единицы надо фиксировать явно |

**Что из используемого существует** (проверено по `status[]`): `Duckdb_cdc_state`,
`Duckdb_cdc_error`, `Duckdb_cdc_applied`, `Duckdb_cdc_buffered_records`,
`Duckdb_cdc_apply_lag_seconds`, `Duckdb_cdc_applied_commit_timestamp`, `Duckdb_cdc_apply_us`,
`Duckdb_cdc_batches`, `Duckdb_cdc_batch_records`. Настройки `duckdb_cdc_apply_hold`,
`duckdb_cdc_reader_max_tps`, `duckdb_cdc_enabled` — тоже реальные (`plugin.cc:1082,1127,1160`);
значения состояния `RUNNING/STOPPED/ERROR` совпадают (`plugin.cc:325-638,846`).

### Детали

**M1 (blocker). Бэклога с таким именем нет.**
В `status[]` есть `Duckdb_cdc_pending_records` (`plugin.cc:1178`), `Duckdb_cdc_pending_bytes`
(`:1179`), `Duckdb_cdc_buffered_records` (`:1202`) — и нет ничего с `backlog`. `grep -rn backlog_records`
по репозиторию: только `bench/*` и одна старая заметка `docs/features-local-bench.md:643`. При этом
`deploy/cdc2_oc_drain.sh:61`, `deploy/cdcas_live3.sh:34` и `docs/bench-methodology.md:46,373` ждут
именно `Duckdb_cdc_pending_records` — то есть это опечатка, а не другая сборка.
Последствия:
1. `bench_cdc_wait_caught_up` сравнивает `[ "${backlog:-0}" = "0" ]` (`lib/common.sh:374`): пустая
   строка превращается в `0`, и функция **возвращает успех через 2-4 с** независимо от реального
   бэклога. Значит `prepare_run` (`run_cdc_apply.sh:508`) не ждёт пустого бэклога, а `live` пишет
   `caught_up` и `catchup_s ≈ 2-4 с` даже если реплика отстала на часы — измерение неверно.
2. В `bench_wait_backlog_zero` (`lib/common.sh:410`) дефолт наоборот `${backlog:-1}`, поэтому
   `drain/paced` не могут дождаться нуля; до этого, правда, не доходит — preflight падает
   (`run_cdc_apply.sh:328-329`) с сообщением «needs Duckdb_cdc_backlog_records in SHOW GLOBAL STATUS»,
   которое выглядит как проблема стенда, а не как опечатка в харнессе.
3. `backlog_records` в отчёте не появляется никогда; `backlog_at_release` пишется пустым.
4. В `run_drain/run_paced` (`run_cdc_apply.sh:420-428`) пустой `Duckdb_cdc_applied` превращается в 0, дельта = 0,
   и ставится `hold_effective=1` — «hold сработал» без единого измерения.
Как исправить: `Duckdb_cdc_backlog_records` → `Duckdb_cdc_pending_records` в `lib/common.sh`,
`run_cdc_apply.sh`, `summarize.py`, `README`, `tests/make_fixture.py`; в `wait_*` различать
«переменная пуста» и «ноль» (`[ -n "$backlog" ] && [ "$backlog" = 0 ]`, иначе `bench_die`).
Дополнительно: в `--check` сверять полный ожидаемый набор имён с фактическим `SHOW GLOBAL STATUS`.

**M2. `Duckdb_cdc_src_transactions` не существует.**
Ближайший реальный счётчик — `Duckdb_cdc_received` (`plugin.cc:1199`): «номер последней записи,
принятой от источника» (`plugin.cc:413,453`). Поэтому `source_per_s` (`summarize.py:338`) не считается
никогда: колонки в `samples.csv` нет, `ratio`/`counter_metrics` возвращают `{}`, а предупреждение
(`:332-335`) срабатывает только если этой колонки нет — что и происходит, но тонет в общем списке.
Исправление: `SRC_TX = 'duckdb_cdc_received'` (и подпись «прочитано записей/транзакций из binlog»).

**M3. `Duckdb_cdc_apply_thread_cpu_us` не существует.**
В `status[]` нет ни одного CPU-счётчика: есть только wall-clock стадии `apply_us`, `injection_us`,
`flush_us`, `commit_us` (`plugin.cc:1192-1195`). Метрика не просто не считается — её нечем считать;
`README:177` обещает число, которого плагин не отдаёт, а `ROLLUP_KEYS` (`summarize.py:88`) выводит его в сводку.
Исправление: либо убрать метрику и строку README, либо переопределить как
`(Δinjection_us+Δflush_us+Δcommit_us)/Δapplied` и назвать «время стадий на запись», а не «CPU».

**M4. `batch_size` считается из gauge.**
`Duckdb_cdc_batch_records` — это **размер последнего** батча: `statistics.batch_records= records.size();`
(`plugin.cc:767`), а не накопительный счётчик; `Duckdb_cdc_batches` — накопительный. Харнесс делает
`ratio_metrics(BATCH_RECORDS, BATCHES)` (`summarize.py:352`), т.е. `Δ(размер последнего батча)/Δ(число
батчей)` — величина без смысла (при стабильном размере батча ≈0, при флапающем — случайная).
Исправление: `gauge_metrics(BATCH_RECORDS)` (mean/median/p95 размера батча) либо убрать метрику;
если нужен именно «записей на батч по объёму», такого счётчика в плагине нет.

**M5. Единицы `applied`.**
`Duckdb_cdc_applied = checkpoint.sequence` (`plugin.cc:414,524`), а `sequence` — номер записи спула
(`spool.cc:316-365`): одна запись на payload, принятый от источника. `reader_max_tps` ограничивает вызовы
`append()` (`plugin.cc:479-500`), т.е. «транзакции» в `pace` — это записи, а не SQL-транзакции
напрямую. Формально `applied_per_s` — «записей/с», и трактовка «tx/s» требует оговорки, которую
`README:184-187` делает только намёком. Как исправить: в README и в подписях писать «записей спула
(= групп изменений от источника) в секунду» и указать, что `Duckdb_cdc_received` — парный счётчик
для скорости источника.

---

## 4. Схема `cdc_bench` и таблицы `sbtest1..8`

| ID | Severity | Где | Суть |
|---|---|---|---|
| S1 | minor | `run_queries.sh:146-150` | достаточно **одной** DuckDB-таблицы: сценарий D бежит на полупустой реплике |
| S2 | minor | `run_cdc_apply.sh:29,497`; `ansible/roles/bench/defaults/main.yml:16` | размер фикстуры не подтверждается фактом (дубль H3) |

**Что подтвердилось.** База везде `cdc_bench`: `ansible/group_vars/all.yml:33` (`bench_database: cdc_bench`) →
`cdc_database` → `cdc_plugin_database`; `local/config/{source,replica}-init.sql.tmpl:1`;
`BENCH_DATABASE` в `lib/common.sh:24`. Таблицы `sbtest1..8`: `bench_tables: 8` (`ansible/roles/bench/defaults/main.yml:15`),
`cdc_plugin_tables` — `sbtest1..8` (`ansible/roles/cdc_plugin/defaults/main.yml:62`); на source фактически 8 таблиц
InnoDB (`information_schema.TABLES`), снимок реплики делает `SHOW CREATE TABLE` → замена `ENGINE=InnoDB`
на `ENGINE=DuckDB` (`ansible/roles/cdc_plugin/files/snapshot_create.sh:6`), т.е. схема (id,k,c,pad) сохраняется —
запросы 05/06/08 рассчитывают именно на неё. Проверка движка в харнессе
(`ENGINE = 'DuckDB'`, `lib/common.sh:444`) работает: `ENGINE` в `information_schema` регистронезависим.
Пользователи `bench/app/monitor` и их гранты совпадают с `local/config/source-init.sql.tmpl:2-9`.

**S1.** `run_queries.sh` требует `count >= 1` (`:146-150`), а не полный набор. Сейчас на реплике только
`sbtest3` (1 строка, создана `replica-init.sql.tmpl`), и сценарий D формально «работает»: 7 из 8 запросов
падают, но P2 превращает это в rc=0. Как исправить: требовать столько же DuckDB-таблиц, сколько
`sbtest` на source (или `--tables`), и падать, если снимок CDC неполный.

---

## 5. Порты и хосты

| ID | Severity | Где | Суть |
|---|---|---|---|
| N1 | minor | `lib/common.sh:243-273`; `run_cdc_apply.sh:301`; `run_proxysql.sh:389` | порты 3306/6033/6032 зашиты, переопределяются только имена контейнеров |

**Что подтвердилось.** `local/compose.yaml`: `source` 13306→3306, `replica` 13307→3306, `proxysql`
16033→6033 и 16032→6032, сеть `cdc-bench-net`, hostname'ы `source/replica/client/proxysql`.
Харнесс использует **только** DNS-имена внутри сети и порты контейнеров (`source:3306`, `replica:3306`,
`proxysql:6033`, админка `localhost:6032` **внутри** контейнера proxysql) — хост-порты 13306/13307/16032/16033
не нужны, что соответствует `README:9-12`. `cdc-bench-*` имена контейнеров совпадают с compose
(`container_name`). `docker exec … mariadb -h source -P 3306` и `-h proxysql -P 6033` работают (проверено).

**N1.** Хосты/порты в раннерах — литералы (`bench_sysbench_target source 3306 bench`,
`bench_client_sql proxysql 6033 app`, `bench_proxy_sql … -P 6032`), хотя имена контейнеров
переопределяемы через `BENCH_*_CONTAINER`. Если стенд переедет на другие порты внутри сети, придётся
править код. Как исправить: вынести в `BENCH_SOURCE_PORT/BENCH_PROXY_PORT/BENCH_PROXY_ADMIN_PORT`
с дефолтами и валидировать в `--check`.

---

## 6. Аналитические запросы и маршрутизация

| ID | Severity | Где | Суть |
|---|---|---|---|
| Q1 | **blocker** | `run_proxysql.sh:300` | проба маршрутизации написана с пробелом → правило 1 не матчит → сценарий C падает |
| Q2 | major | `run_proxysql.sh:324-327` | `digest_text LIKE '… % 100 …'` не совпадёт никогда: литералы в digest → `?` |
| Q3 | major | `queries/03_order_by_k.sql:4-7`; `run_queries.sh:142`; `README:229` | 03 не матчит правило 1 (пробел + переносы), README утверждает «да», проба `run_queries` даёт ложный плюс |
| Q4 | minor | `queries/*`; `README:222-238` | 01/06/07 — один и тот же план; 02 вырождается в полный скан; 03 индексирован, а не «неиндексирован» |
| Q5 | minor | `queries/*` vs `TABLES=8` | 8 запросов на 7 таблиц, `sbtest8` не используется |

### Детали

**Q1 (blocker). Сценарий C не стартует.**
Правило стенда (одинаково в `local/config/proxysql.cnf.tmpl:32` и `proxysql-apply.sql.tmpl:23`):
`^SELECT (k % 100 AS bucket|k % 1000 AS b,|id,k FROM sbtest[0-9]+ ORDER BY k)`. В пробе —
`SELECT id, k FROM sbtest1 ORDER BY k LIMIT 20` (пробел после запятой), и это **другой текст**.
Живой эксперимент (стенд поднят, правило активно):
```
probe A  SELECT id, k FROM sbtest1 ORDER BY k LIMIT 20  -> строки 57278/16283/… (это source, hostgroup 10)
probe B  SELECT id,k  FROM sbtest1 ORDER BY k LIMIT 20  -> ERROR 1146 'cdc_bench.sbtest1' doesn't exist (реплика, hostgroup 30)
digest   hostgroup 10: SELECT id,k FROM sbtest1 ORDER BY k LIMIT ?
         hostgroup 30: SELECT id,k FROM sbtest1 ORDER BY k LIMIT ?   <- одинаковый digest_text, разная маршрутизация
```
То есть ProxySQL матчит **исходный текст**, а не нормализованный digest (вопреки `local/README.md:281`),
и одна запятая решает исход. `proxy_route_check` получает `hostgroup=10`, пишет `route_ok=0` и
`bench_die` (`run_proxysql.sh:410`) — сценарий C не доходит до нагрузки.
Как исправить: писать пробу в нормализованной форме правила — `SELECT id,k FROM sbtest1 ORDER BY k LIMIT 1`
(как `local/check-routing.sh:77`), либо сделать правило терпимым к пробелам
(`id,\s*k FROM`), либо матчить по digest (`match_digest`) с заведомо нормализованным текстом.
После правки — прогонять `local/check-routing.sh` в `--check`.

**Q2. Проверка маршрутизации отчётов не может пройти.**
`proxy_verify_report_digests` ищет `digest_text LIKE 'SELECT k % 100 AS bucket%COUNT(*)%'` и т.п.
Реальный `digest_text` (получен с живого ProxySQL):
`SELECT k %? AS bucket,COUNT(*) AS n_rows,SUM(id) AS sum_id FROM sbtest1 GROUP BY bucket ORDER BY bucket`.
Литералы заменены на `?`, пробелы после запятых убраны — `% 100` в тексте не встречается никогда,
поэтому для 01/06/07 будет «no digest for …», `route_ok=0` и предупреждение, **даже если маршрутизация
идеальна**. Как исправить: паттерны в нормализованной форме (`SELECT k %? AS bucket,COUNT(*)%`), либо
сравнивать по `digest` (MD5 нормализованного текста), либо перед прогоном очищать digest'ы и сверять
`hostgroup` по конкретному `digest`, вычисленному из тех же SQL-файлов.

**Q3. `03_order_by_k.sql` не маршрутизируется правилом 1.**
В файле тело `SELECT id, k\nFROM sbtest1\nORDER BY k\nLIMIT 20` — пробел после запятой **и** переносы
строк; ветка правила требует `id,k FROM sbtest[0-9]+ ORDER BY k` (без пробела, с пробелом-разделителем).
Итог: в сценарии C этот отчёт уйдёт в hostgroup 10 (InnoDB) и вернёт строки из source, а не из DuckDB;
проверка `proxy_verify_report_digests` для него как раз сработает (паттерн без литералов) и покажет
`03 went to hostgroup 10`. `README:208-212,229` при этом утверждает, что правило матчит набор
`01,03,06,07`.
Та же ошибка в `run_queries.sh:142`: проба `SELECT id, k FROM sbtest1 …` идёт в hostgroup 10,
читает **source** и создаёт ложное впечатление, что «routed report query» работает на реплике;
дальше `--target proxysql` меряет смесь движков (01/06/07 — DuckDB, 03 — InnoDB).
Как исправить: в `03_order_by_k.sql` писать `SELECT id,k` в одной строке (или расширить правило до
`id,\s*k\s+FROM\s+sbtest[0-9]+\s+ORDER BY k` с `(?s)`), в `run_queries.sh:142` — нормализованную
пробу, в README — привести таблицу соответствия к факту.

**Q4/Q5. Набор запросов.**
`EXPLAIN` на source (98 712 строк, индексы `PRIMARY(id)` и `k_1(k)`):
```
01  index k_1, 98712, Using index; Using temporary; Using filesort
02  index PRIMARY/k_2, 98712, Using where; Using index      <- диапазон 1000..250000 покрывает ~98% строк
03  index k_1, 20, Using index                              <- лёгкий, 20 строк
04  index k_3, 98712 + derived 16 строк, Using temporary; Using filesort
05  ALL, 98712, Using where                                <- тяжёлый (c/pad)
06  ALL, 98712, Using temporary; Using filesort            <- тяжёлый
07  index k_6, 98712, Using temporary; Using filesort
08  ALL, 98712                                             <- тяжёлый
```
Вывод: «тяжёлые/лёгкие» есть (05/06/08 против 03), но 01/04/07 — фактически один план
(сканирование covering-индекса + temporary + filesort), а 06 — тот же план без индекса. 02 не проверяет
узкий диапазон: при `--table-size 100000` предикат `id BETWEEN 1000 AND 250000` выбирает почти всю таблицу,
и оптимизатор уходит в полный скан PK. `README:222` («покрывают разные планы») это преувеличивает.
Кроме того `README:229` называет `k` «неиндексированным», хотя sysbench создаёт `KEY k_1 (k)`, и 03
реально идёт по индексу. `sbtest8` не используется ни одним запросом (7 таблиц на 8 запросов) — при
`--tables 8` одна таблица всегда простаивает.
Как исправить: сузить диапазон в 02 (например `BETWEEN 1000 AND 5000`), заменить 01 или 07 на запрос с
другим планом (например сортировка с `LIMIT` по `c` без агрегата, или join с реальной второй таблицей),
поправить README.

**DuckDB-совместимость (проверено частично).** На живой `ENGINE=DuckDB` таблице реплики (`sbtest3`,
колонки id,k) успешно выполнились 01, 03, 04, 07 — включая `GROUP BY` по алиасу, `ORDER BY` по агрегату,
`%` по целым и `JOIN` с `UNION ALL`-derived-таблицей. 05/06/08 используют только `LENGTH/AVG/SUM/COUNT`
по `char`-колонкам и не проверялись живьём (на реплике нет `c`/`pad` до снимка CDC) — по коду
конструкций, которых DuckDB не знает (CTE, оконные функции, hints, DDL), в наборе нет.

---

## 7. Воспроизводимость: можно ли понять, что мерили

| ID | Severity | Где | Суть |
|---|---|---|---|
| R1 | major | `run_cdc_apply.sh:491`; `lib/common.sh:12` | `git_commit` не идентифицирует харнесс (`bench/` не в git), `BENCH_VERSION` не пишется |
| R2 | major | `lib/common.sh:620-630`; `run_cdc_apply.sh:281-287` | нет железа, лимитов, дайджестов образов, sha256 `.so`; `settings-replica.txt` — только `duckdb%` |
| R3 | minor | `summarize.py:824-837` | в rollup попадают прогоны со `status: failed` (см. D1) |

**Что пишется сейчас** (проверено на живом прогоне `run_queries.sh`): `meta.json` с `label/scenario/run/
started_at/finished_at/status/git_commit/source_version/replica_version/client_sysbench/proxysql_version/
threads/rate/duration/tables/table_size/seed/repeats/warmup/concurrency/...`, `events.jsonl`,
`samples.csv`, `status-prepare.txt`/`status-end.txt`, `settings-replica.txt` (`SHOW VARIABLES LIKE 'duckdb%'` —
там `duckdb_max_threads`, `vacuum_online` и прочие параметры движка). Этого достаточно, чтобы понять
**параметры**, но не «на чём» и не «чем».

**R1.** `git -C "$BENCH_REPO_ROOT" rev-parse --short HEAD` даёт `4ce6fec`, но `bench/` — untracked
(`git status: ?? bench/`): коммит не содержит ни одной строки харнесса, и по нему нельзя восстановить
код. `BENCH_VERSION="0.1.0"` (`lib/common.sh:12`) не используется нигде (`grep BENCH_VERSION` — одно
вхождение). Как исправить: писать `bench_version`, `sha256` каждого файла харнесса (или
`git describe --dirty` после коммита `bench/`), `sha256` `bench/queries/*.sql` и `sysbench lua`.

**R2.** Нет ни одного признака железа и окружения: CPU/память/диск контроллера и хоста, лимиты
контейнеров (`compose.yaml` их не задаёт), дайджесты образов `cdc-bench/mariadb:13.2.1-duckdb`/`proxysql:3.0.13`,
sha256 `ha_duckdb.so`/`duckdb_cdc.so` (пара версионируется отдельно от MariaDB —
`local/README.md`, раздел «Какие версии должны совпадать»), версия ядра. `README:308-309` честно говорит, что харнесс не снимает CPU/IO хоста,
но тогда в meta должна быть хотя бы команда/файл, которым это сняли. Как исправить: добавить в
meta `nproc`, `MemTotal`, `docker image inspect` (Id), `sha256sum` модулей, `uname -a`; `ansible/roles/collect`
уже умеет это снимать — вызывать его до/после прогона и класть артефакт рядом.

---

## 8. Явные баги и опасности

| ID | Severity | Где | Суть |
|---|---|---|---|
| D1 | major | `summarize.py:824-837` | упавшие/неполные прогоны попадают в медианы rollup |

Остальные опасности разобраны выше и дублируются здесь только ссылкой: глобальные побочные эффекты
(`pkill`, `SET GLOBAL`, выключение всех правил ProxySQL, `DELETE FROM stats_mysql_query_digest`) — H1;
перезапись/дописывание артефактов — H2; `sysbench prepare` на частичной фикстуре — H3; отсутствие отката
`duckdb_cdc_enabled` — H4; ложный `hold_effective=1` при пустом счётчике — M1.

**D1.** `main()` собирает все `run-*` с `meta.json` без фильтра по `status` (`summarize.py:830-834`), а
`rollup` считает медианы по всем (`:767-821`). Прогон, упавший на середине (например `bench_die` по
таймауту догона), останется в каталоге с `status: failed` и попадёт в сводку как полноценный.
Как исправить: исключать `status != ok` (или помечать такие строки в rollup), печатать их число в
`summary.md`.

---

## Что проверено и подтвердилось

1. **Bash-каркас.** `set -euo pipefail` во всех трёх раннерах; `bash -n` — чисто; `trap cleanup EXIT INT
   TERM` есть; удалённые хелперы кладутся в уникальный `/tmp/cdc-bench-harness/<slug>-$$` и удаляются по
   маске; `meta.env` перезаписывается; правила ProxySQL снимаются и восстанавливаются из
   `proxy-rules-before.tsv`; правило 90 создаётся идемпотентно (`DELETE`+`INSERT`+`LOAD … TO RUNTIME`);
   секретов в argv нет (`MYSQL_PWD`, `BENCH_DB_PASSWORD` через `docker exec -e`); IPv4-литералов нет.
2. **Smoke-тесты.** `bash bench/tests/smoke.sh` — 22 PASS, rc=0 (синтаксис, `--help`, коды 2 на мусор,
   `--dry-run`, фикстура `summarize.py`, `write_meta.py`, гигиена). Тесты **не ловят** M1-M3: фикстура
   `tests/make_fixture.py:31-39` использует те же несуществующие имена, что и код.
3. **Режимы без нагрузки.** `--dry-run` не трогает стенд (проверено); `--check` для set 1 честно
   показывает «DUCKDB_CDC is not loaded», «replica: 1 DuckDB tables, need 8» и т.д.; `--check` для
   `run_proxysql --scenario a` — 0 fail; для `c` — 1 fail (нет снимка).
4. **Порты и имена.** source:3306, replica:3306, proxysql:6033 (админка 6032) внутри сети; хостовые
   13306/13307/16032/16033 харнесс не использует; имена контейнеров `cdc-bench-*` и hostname'ы
   `source/replica/client/proxysql` совпадают с `local/compose.yaml`.
5. **Схема и фикстура.** `cdc_bench` и `sbtest1..8` совпадают у prepare (роль), снимка CDC и харнесса;
   пользователи `bench/app/monitor` и гранты — как в `local/config/*-init.sql.tmpl`; клиентский образ
   содержит sysbench 1.0.20, pymysql 1.0.2, mariadb-client (проверено в контейнере).
6. **Имена статус-переменных.** 65 переменных в `status[]` плагина; 9 из 12 используемых харнессом
   существуют и семантически подходят; настройки `duckdb_cdc_apply_hold`, `duckdb_cdc_reader_max_tps`,
   `duckdb_cdc_enabled` реальны; значения `state` (`RUNNING/STOPPED/ERROR`) обрабатываются.
7. **Сэмплер.** 1 Гц с коррекцией дрейфа, останов по файлу/таймауту/SIGTERM, переподключение при
   ошибке, строка на сэмпл с `flush`; часы — контейнера клиента, как и у событий (окна согласованы).
8. **Формулы.** `applied_per_s` = `Δapplied/Δt` по окну, p50/p95/p99 — по интервалам; `apply_us_per_tx` =
   `Δapply_us/Δapplied`; защита от сброса счётчика и от `Δ=0` есть; отрицательный `commit_age` даёт
   предупреждение. На smoke-фикстуре проверены 1000 tx/s и 200 мкс/tx; на реальном стенде `run_queries`
   дал корректные артефакты и CSV.
9. **Парсер sysbench.** Проверен на реальном выводе sysbench 1.0.20 в клиентском контейнере: интервальные
   строки `[ Ns ] thds/tps/qps/lat/err` и финальный блок (transactions/tps/queries/latency) разбираются
   полностью.
10. **Запросы.** Конструкции переносимы (нет CTE, оконных функций, hints, DDL); 01/03/04/07 реально
    выполняются на DuckDB-движке; 02/03 используют индексы, 05/06/08 — полный скан; тяжёлые и лёгкие
    запросы в наборе есть.
11. **Маршрутизация.** Правило 1 действительно отправляет 01/06/07 в hostgroup 30 (проверено запросом
    через ProxySQL и записью в `stats_mysql_query_digest`); сценарий B корректно выключает и
    восстанавливает правила; сценарий D добавляет и снимает временное правило 90.
12. **Идемпотентность там, где она реализована.** `meta.env` и `sysbench-*.txt` перезаписываются;
    правило 90 пересоздаётся; снимок правил пишется заново; `--artifacts` можно направить в отдельный
    каталог (проверено, артефакты легли в `/tmp`).

## Что не проверено (ограничения ревью)

* **Живой CDC-путь** (`live/drain/paced`): `duckdb_cdc.so` не загружен, снимка `sbtest1..8` на реплике нет.
  Все выводы по M1-M5 — из исходников плагина и из `deploy/*.sh`, а не из прогона.
* **Сценарии C/D/E end-to-end**: нужен полный снимок и активное правило 1 (Q1 можно проверить одной
  командой, она проверена).
* **DuckDB для 05/06/08**: на реплике нет колонок `c`/`pad` до снимка CDC.
* **shellcheck**: не установлен (`command -v shellcheck` пусто), поэтому стилевые замечания shellcheck
  не учтены; `bash -n` и ручное чтение — всё, что было.
* **Версия плагина**: сверка шла по исходникам `/private/tmp/rev3/dt-plugin` (release-pair 2.0.1-2), а
  роль ставит `cdc_plugin_version: "2.0.2"`. Имена в `deploy/` и в документации совпадают, но на стенде
  это стоит подтвердить одной командой после загрузки плагина:
  `SHOW GLOBAL STATUS LIKE 'Duckdb_cdc%'` → diff с ожидаемым списком.

## Порядок исправлений до первого прогона

1. **M1** — заменить `Duckdb_cdc_backlog_records` → `Duckdb_cdc_pending_records` во всех пяти местах и
   убрать «пусто = 0» в `wait_*`; **M2** — `src_transactions` → `received`; **M3** — убрать/переопределить
   `apply_thread_cpu_us`; **M4** — `batch_size` через gauge.
2. **Q1** — нормализовать пробу маршрутизации (`SELECT id,k …`), **Q3** — поправить
   `03_order_by_k.sql` и пробу в `run_queries.sh:142`, **Q2** — паттерны digest с `?`.
3. **H1** — flock; **H2** — очистка `run-N`/событий; **H3** — `assert count==0` перед prepare и
   фактический размер фикстуры в meta.
4. **R1/R2** — версия и хеши харнесса, железо/образы/.`so` в `meta.json`.
5. **P1/P2/D1** — не считать латентность ошибок, `status: partial` и rc≠0 при ошибках, не мешать
   `failed`-прогоны в rollup.
6. Мелкое: N1, S1, Q4, H4-H10, P3-P8.

## Ревью харнесса `bench/branching` (ветвление MariaDB на CoW-снапшотах)

> Источник: `docs/reviews/branching-harness-review.md`

Дата: 2026-12-14. Ревьюер: агент `rev-branching` (по поручению lead). Репозиторий
`cdc-bench-infra`, ветка `main`, на момент начала ревью рабочее дерево было чистым.

Scope ревью — только каталог `bench/branching/`: `README.md`, `lib/common.sh`,
`prepare_fs.sh`, `run_branch_bench.sh`, `measure.py`, `summarize.py`, `check_env.sh`,
`dry_run.sh`, `tests/smoke.sh`. Точка отсчёта — mtime файлов 00:32–00:36. Код не правился.
Референс для сверки — `docs/branching-bench-plan.md` (§3.3, §5.5–5.11, §6, §7.2–7.3,
Приложения B и C) и исходники `branchctl` (`github.com/drrtuy/mdb-branching`, приватный,
`master` @ `c0eb83a8`: `src/main.rs`, `src/server.rs`, `src/storage.rs`, `README.md`).

> **Каталог менялся во время ревью.** В 00:48 в `bench/branching/` появился новый
> untracked-файл `run_raw_branch.sh`, который к 00:55 вырос с 363 до 1268+ строк и всё ещё
> дописывался блоками (начинался с `# ---- instances`, заканчивался маркером `# __APPEND3__`,
> без shebang и разбора аргументов). В scope он не входит и здесь не ревьюится; ревью
> относится к девяти перечисленным файлам в их состоянии 00:32–00:36. По собственному
> описанию (`run_raw_branch.sh:10`) это «one writable snapshot + start» без `branchctl`,
> то есть третья реализация сценария, а не reflink-плечо плана. Если это вторая реализация —
> она противоречит Приложению B плана («План не предлагает второй харнесс»); если это замена —
> надо удалять старый, а не держать оба.

## Короткий итог

| Что | Вердикт |
|---|---|
| Bash-каркас (`set -euo pipefail`, кавычки, `mb_run`, dry-run) | аккуратный; `bash -n` и `smoke.sh` (44 проверки) проходят |
| `mb_safe_rm_rf` как функция | **держится**: проверены 6 векторов escapes (симлинк, `..`, относительный путь, пусто, чужой корень, маркер) |
| Вызовы очистки | **нет**: неудачный `branchctl unmount` не останавливает удаление лаборатории (H1) |
| Вызовы `branchctl` | **соответствуют** реальному CLI: команды, флаги, имена, JSON-поля совпадают с `src/main.rs` |
| Простой / M5 | опрос сокета ±100 мс, а точное число `branchctl` печатает в stderr и оно теряется (H7) |
| Место / M3 | `after-write` снимается без `sync` и без остановки ветки → занижено и невоспроизводимо (H2) |
| Прогоны | нет прогревочного прогона, ветки копятся живыми, правила дисквалификации плана не реализованы (H3, H5, H6) |
| XFS | `--fs xfs` — внешняя ФС образа, а не reflink-плечо плана; метка `fs=xfs` уходит в паспорт и сводку (B1) |

Severity: **blocker** — нельзя публиковать числа в текущем виде или прогон сломается;
**major** — искажает числа / оставляет систему в грязном состоянии / нарушает обязательное
требование плана; **minor** — удобство, документация, краевые случаи.

## Сводная таблица находок

| ID | Sev | Файл:строка | Суть |
|---|---|---|---|
| B1 | blocker | `prepare_fs.sh:48`, `run_branch_bench.sh:66,191,770`, `summarize.py:166`, `README.md:266,330` | `--fs xfs` = внешняя ФС, а не XFS-плечо плана; метка утекает в паспорт/CSV/сводку |
| H1 | major | `run_branch_bench.sh:870-873`, `493-495`, `511-523` | провал `branchctl unmount` только предупреждается, лаборатория всё равно удаляется |
| H2 | major | `run_branch_bench.sh:742-743` | замер места после записи без `sync`/остановки → M3 занижен |
| H3 | major | `run_branch_bench.sh:735-743`, `466-474` | ветки и снапшоты предыдущих прогонов живут до конца серии |
| H4 | major | `run_branch_bench.sh:792-806` | нет проверки, что подготовленная ФС смонтирована (особенно `--no-prepare`) |
| H5 | major | `run_branch_bench.sh:29,852-856`, `summarize.py:465` | нет прогревочного прогона; `--runs 3` = медиана по 3, план §6.3 требует 1+5/1+3 |
| H6 | major | `run_branch_bench.sh` (нет), `measure.py` (нет) | правила дисквалификации §6.4 и калибровка §6.2 не реализованы |
| H7 | major | `measure.py:402-465`, `411-414`; `README.md:301,365` | `snapshot.json`/`branch.json` — не JSON; точные тайминги `branchctl` из stderr выбрасываются |
| H8 | major | `run_branch_bench.sh:818-844`; `measure.py:840-881` | паспорт не соответствует §7.2: нет коммита `mdb-branching`, режима, mkfs/mount-опций, фикстуры, шума |
| m1 | minor | `lib/common.sh:290-319`; `prepare_fs.sh:236-264` | `state/fs.env` без кавычек: `--root` с пробелом ломает загрузку |
| m2 | minor | `lib/common.sh:227-256`; `prepare_fs.sh:414-434` | маркер не аутентифицирован, владелец корня не проверяется, запись идёт до канонизации |
| m3 | minor | `lib/common.sh:258-259,285` | `--one-file-system` не защищает сам аргумент, если он смонтирован (проверено) |
| m4 | minor | `run_branch_bench.sh:792-812`; `lib/common.sh:188-195` | `flock` берётся после `prepare_fs`; fd 9 наследуется детьми и держит блокировку |
| m5 | minor | `run_branch_bench.sh:266-268` | `rm -rf` в обход `mb_safe_rm_rf`; комментарий `common.sh:258-259` неправдив |
| m6 | minor | `measure.py:268-272,328-331` | `ts_cpu_busy_pct` включает iowait и guest → двойной счёт с `ts_cpu_iowait_pct` |
| m7 | minor | `lib/common.sh:337-338`; `measure.py:84-86,229-234` | молчаливое отбрасывание метрик: «нет строки» неотличимо от «не измеряли» |
| m8 | minor | `measure.py:244-253`; `README.md:41` | `space_inner_*` — это usage **внешней** btrfs, а не лаборатории |
| m9 | minor | `README.md:89-96`; `measure.py:216-222` | при предвыделенном образе `space_df_*`/`space_image_allocated_bytes` не могут показать CoW-разницу внешних ФС |
| m10 | minor | `summarize.py:294-352,465,169-170` | производные метрики пропадают молча; единица берётся из первой строки; `--min-runs 2` противоречит README §8 |
| m11 | minor | `run_branch_bench.sh:233-247,538-611` | `--check` не проверяет длину пути, каталог артефактов, замок; неверный `--branchctl` молча игнорируется |
| m12 | minor | `measure.py:414`; `run_branch_bench.sh:278-309` | у `branchctl` в `watch`/`timed` нет таймаута → зависание держит flock |
| m13 | minor | `run_branch_bench.sh:313-329,724,733,743,755` | `$(mb_lab_field ...)` в аргументе: сбой подстановки не виден, ошибка выходит невнятной |
| m14 | minor | `prepare_fs.sh:150-152,165-168` | лишнее ограничение `size+extra <= 1024`; длина пути считается в символах, а `branchctl` — в байтах |
| m15 | minor | `prepare_fs.sh:206-208,228,332-345` | `--force-remove` сносит `datadir/` без `--drop-lab`; `--clean` оставляет корень; `--init-datadir` нигде не используется |
| m16 | minor | `lib/common.sh:369`; `measure.py:982,984,1000,1008,1016`; `summarize.py:463` | мёртвые опции и функции |
| m17 | minor | `README.md` | не описаны `--no-prepare`, `--artifacts-dir`, `--write-workload`, `--rand-seed`, `--database`, `--no-summary` |
| m18 | minor | `tests/smoke.sh`; `check_env.sh:270,322` | нет тестов на state-файл, `watch`, flock, split-labels; хрупкий разбор версии по `$6` и regex из `$MDB_ROOT` |
| m19 | minor | `dry_run.sh:108-136` | label может превысить 64 символа; `--extra-gib`/`--min-free-gib` не входят в матрицу |
| m20 | minor | `run_branch_bench.sh:511-516,816,858-865` | `rc=$?` в trap на INT/TERM; trap ставится поздно; `meta.json` не пишется при аварийном выходе |

## 1. Безопасность удаления (вопрос 1)

### Что проверено на `mb_safe_rm_rf` (`lib/common.sh:260-286`)

Функция канонизирует путь (`os.path.realpath`), сверяет его с канонизированным корнем
(`mb_path_under`), отказывает системным путям, требует маркер и удаляет уже канонический путь.
Проверено исполнением (macOS, dry-run и реальный режим на временных каталогах):

| Вектор | Вход | Результат |
|---|---|---|
| симлинк внутри корня на `/etc` | `$ROOT/images/etclink -> /etc` | `error: refusing to remove /private/etc: outside /tmp/...` |
| `..` из корня | `$ROOT/../outside` | `outside /tmp/...` |
| относительный путь | `images/x` | `refusing to remove a relative path` |
| пустой аргумент | `mb_safe_rm_rf` | `refusing to remove an empty path` |
| корень без маркера | `/tmp/nomark/x` | `no .mdb-branch-bench-root marker` |
| корень-симлинк | `MDB_ROOT=/tmp/linkroot -> /tmp/target` | работает консистентно (база — канонический путь, маркер — через симлинк) |
| слэш на конце `$MDB_ROOT` | `$ROOT/` | работает |

То есть как функция она задачу решает: снести что-то вне корня через симлинк или `..` нельзя.
Проблемы — в том, *когда* её зовут (H1), в аутентичности самого корня (m2) и в неверном
комментарии про «единственный путь удаления» (m5).

### H1 (major). Провал `branchctl unmount` не останавливает удаление лаборатории

`run_branch_bench.sh:870` вызывает `branchctl unmount` с `|| mb_warn`, затем `:871-873`
сразу удаляет лабораторию (`remove_lab` → `mb_safe_rm_rf "$LAB_ROOT"`). То же в `cleanup`
(`:521-522`). Между тем `branchctl unmount` отказывает не только при живом процессе:
`src/main.rs:309-314` требует, чтобы у **каждого** инстанса `phase == stopped` и **не
существовал** `run/<name>/server.sock`. Достаточно одного инстанса, умершего нештатно
(OOM, `kill -9`, ошибка в `clone`, фаза `cloned`), либо оставшегося `server.sock` — и
`unmount` падает, а харнесс всё равно удаляет `state.json`, `lock`, `disk.img`, `run/`.

Доказательство (семантика `rm -rf --one-file-system`, проверена в docker, `ubuntu:24.04`):

```
rm -rf --one-file-system /lab            # /lab/fs — смонтированная btrfs
rm: skipping '/lab/fs', since it's on a different device    (rc=1)
lab dir exists: yes;  данные внутри смонтированной ФС целы;  mount: /lab/fs
```

Плюс отдельно проверено, что если аргумент сам является точкой монтирования, содержимое
**удаляется** (`contents left:` пусто, `rm: cannot remove .../mnt/point: Device or resource busy`).

Итог отказа `unmount`: манифест и образ удалены, внутренняя btrfs осталась смонтированной
поверх **удалённого** `disk.img` (loop держит inode), место не освобождается, `losetup`
освободить нечем, `unmount_fs` (`:497-507`) уже не может размонтировать внешний образ и лишь
предупреждает. Код возврата прогона при этом 0 — то есть «всё хорошо».

Как исправить:

1. Если `branchctl unmount` вернул не 0 — не удалять лабораторию: `MDB_KEEP=1`, напечатать
   путь и команды восстановления (`branchctl --root ... status`, `stop <name>`, `unmount`),
   завершить прогон с кодом 1.
2. Удалять только при пустом `findmnt -M "$LAB_ROOT/fs" -n -o TARGET`.
3. В `cleanup` тот же порядок: `set +e` не должен превращать провал очистки в успех.

### m2 (minor). Корень не аутентифицирован, а запись идёт до канонизации

`mb_require_marker` (`lib/common.sh:227-235`) проверяет только текст маркера — константу из
исходников (`MDB_MARKER_TEXT`), а `mb_init_root` (`:244-256`) принимает уже существующий
каталог с маркером, не проверяя владельца и права. `/var/tmp` — world-writable + sticky:
другой пользователь может заранее создать `/var/tmp/mdb-branch-bench` с маркером и своим
содержимым; root это примет, `mb_safe_rm_rf` будет удалять чужое дерево, а `prepare_fs.sh`
сделает `fallocate`/`mkfs` по путям `$IMAGE` **до** любой канонизации (`:414-434`): если
`images/` в подложенном корне — симлинк, 24 ГиБ образ и его форматирование окажутся вне корня.
Для сравнения: сам `branchctl` такой корень отвергает (`src/main.rs:376`: `uid == 0` и
`mode & 0o022 == 0`, то же для `state.json` — `:381`).

Как исправить: в `mb_init_root`/`mb_require_marker` добавить `[ -O "$MDB_ROOT" ]` и проверку
`stat -c %a` (группа/остальные не пишут); перед `fallocate`/`mkfs` проверять, что
`mb_canonical_path "$IMAGE_DIR"` лежит под каноническим корнем.

### m3 (minor). `--one-file-system` не защищает сам аргумент

Комментарий `lib/common.sh:258-259` («Every recursive removal goes through here: a literal
`rm -rf` is not used anywhere») создаёт ложное чувство защиты. Флаг защищает только от
спуска во **вложенные** монтирования (проверено: `rm: skipping /lab/fs`), но если аргумент
сам является точкой монтирования — её содержимое удаляется (проверено, см. H1).
Сегодня единственный прямой вызов на точку монтирования — `clean_fs`
(`prepare_fs.sh:216-228`), и там перед удалением стоит `umount` + `mb_die` при провале — это
правильно. Но это надо записать в комментарий/README, иначе следующий автор вызовет
`mb_safe_rm_rf "$MOUNTPOINT"` без `umount`.

## 2. Файловая система: loop-образ, mkfs, mount, размонтирование (вопрос 2)

Общий вердикт: путь подготовки образа логически аккуратный (idempotent no-op, adopt после
крэша, проверка свободного места, проверка длины пути, `--check`). Найденные проблемы:

### H4 (major). Нет проверки, что подготовленная ФС смонтирована

`run_branch_bench.sh:792-806`: при `--no-prepare` (или после перезагрузки хоста) скрипт
делает только `mb_state_load` и `[ -d "$LAB_ROOT" ]`. `prepare_fs.sh --check` существует, но
из раннера не вызывается ни разу. При этом `measure.py probe` (`:202-215`) на несмонтированном
каталоге-точке спокойно делает `os.statvfs` и пишет `space_df_*` **хост-ФС**, а `branchctl init`
создаст лабораторию прямо в `/var/tmp` (родитель существует, `canonical_new_root` проверяет
только «не существует» и длину). Числа будут выглядеть правдоподобно и быть неверными —
худший класс ошибки в бенчмарке.

Как исправить: после `mb_state_load` — `findmnt -M "$MOUNTPOINT" -n -o FSTYPE` должен быть
равен `$FS`, `[ -b "$LOOP" ]` должен быть истинным; иначе `mb_die`. То же добавить в `preflight`.

### Краевые случаи, проверенные по коду

* **Образ уже смонтирован.** В ветке со `state/fs.env` это учтено (`prepare_fs.sh:380-387`).
  В ветке adopt (`:397-411`) `mount` вызывается безусловно: если образ уже смонтирован в
  `$MOUNTPOINT`, второй `mount` того же устройства стекнётся сверху и `verify_prepared` пройдёт
  (минорно; лечится тем же `mount_source` перед `mount`).
* **Место кончается посередине.** Внешний образ предвыделен (`fallocate`), поэтому на
  хост-ФС места больше не тратится — `ENOSPC` возможен только *внутри* лабораторной btrfs.
  Харнесс этого не проверяет: нет ни оценки «фикстура + снапшоты влезают в `--size`», ни
  контроля `btrfs filesystem usage` (`Device unallocated < 10 %`, правило §6.4.7 плана).
  Прогон упадёт на записи после многочасовой заливки. Рекомендация: после `fill` сравнить
  `space_main_total_bytes` с `space_df_total_bytes` и падать, если запас меньше 2x данных.
* **Размонтирование при ошибке.** `clean_fs` (`prepare_fs.sh:216-222`) при неудачном `umount`
  делает `mb_die` и оставляет `state/fs.env` — восстановление возможно, это правильно.
  А в раннере — H1.
* **Свободное место до создания** (`prepare_fs.sh:414-420`) считается по `df -P -B1` каталога
  `images/`, который к этому моменту уже создан `mb_init_root` — порядок верный. Если `df`
  вернёт пусто, сравнение на нечисле тихо даст ошибку арифметики и проверка будет пропущена
  (минорно: нужен `case` на нечисло).
* **Нужно два loop-устройства** (внешний образ + `disk.img` внутри), а `check_env.sh:220-225`
  проверяет одно свободное и в подсказке говорит про «одно на лабораторию».

## 3. `branchctl`: соответствие реальному CLI (вопрос 3)

Сверено с `src/main.rs` (clap, `master` @ `c0eb83a8`). **Все вызовы харнесса валидны:**

| Харнесс | `src/main.rs` | Вердикт |
|---|---|---|
| `--root DIR <subcommand>` (флаг до сабкоманды) | `Cli { #[arg(long)] root, #[command(subcommand)] action }`, `:16-21` | ок |
| `init --size-mib --user --server --install-db --client` | `Action::Init`, `:25-36`; `size_mib` 1024..=1048576 | ок (ГиБ x 1024 попадает в диапазон) |
| `snapshot <name> --from main` (offline) | `Action::Snapshot`, `:39-44`; `capture(..., online=false)` | ок; offline = `stop` → `subvolume snapshot` → `start`, `:195-206` |
| `branch create <name> --from main` (offline) | `BranchAction::Create`, `:52-60`; `branch()`, `:255-270` | ок; внутри тоже `capture()` → `main` останавливается и поднимается |
| `stop <name>`, `start <name>` | `Action::Start/Stop`, `:37-38`; `start()` ждёт `wait_ready`, `:143-167` | ок |
| `status` | `:47`, `status()` `:271-287` печатает JSON в stdout | ок |
| `unmount` | `:49`, `unmount()` `:309-332` | ок, но см. H1 (условия отказа) |
| `--version` | `#[command(version)]`, `:15` → `branchctl 0.1.0` | ок (но это версия крейта, не коммит — H8) |
| имена `s1`, `b1` | `validate_name`: 1..32, первый символ — строчная латинская буква, далее `[a-z0-9_-]`, `storage.rs:33-40` | ок |
| `--root .../lab` не длиннее 48 байт | `canonical_new_root`, `:355-363` | ок по смыслу, но см. m14 |
| `run/<name>/server.pid`, `run/<name>/server.sock` | `server.cnf`, `server.rs:144` | ок |
| `fs/instances/<name>` — датадир, `fs/snapshots/<snap>` | `Lab::datadir`, `snapshot_path`, `main.rs:112-115` | ок |
| `status` JSON: `instances.<name>.{socket,datadir,running,pid}` | `status()`, `:276-281` | ок (ровно это читает `mb_lab_field`) |
| `BACKUP STAGE START; BLOCK_COMMIT; END` | `server.rs:407,504` — без `BLOCK_DDL` | ок; харнесс по умолчанию тоже без `BLOCK_DDL` |

**Что будет, если `branchctl` вернёт ошибку.** `branchctl` печатает диагностику в stderr и
`exit 1` (`main()`, `src/main.rs:475-479`); JSON статуса при ошибке не печатается.
В харнессе: `mb_watch` возвращает код ребёнка и записывает `*_rc`, `phase_run` делает
`|| return 1`, `main` ставит `rc=1`, пишет `status=failed`, копирует диагностику и удаляет
лабораторию. Это правильная цепочка, кроме двух мест: (а) `stop_lab_instances` и `unmount`
глушат ошибки (`|| true` / `|| mb_warn`) — см. H1; (б) `lab_init` при ошибке только
предупреждает и возвращает 1, но `lab-init.err` при этом уже сохранён — приемлемо.

Отдельно: **unmount надо звать раньше удаления и проверять**, иначе «ошибка `branchctl`»
превращается в потерю манифеста (H1).

## 4. Метрики: что и в каких единицах (вопрос 4)

### Что измеряется корректно

* Единицы: `mb_timed` — мс (монотонные `date +%s%3N`/python), `measure.py sysbench` переводит
  `total time: 10.0032s` → `*_ms` (`:617-641`), латентности sysbench и так в мс, `probe` —
  байты + ГиБ, `sample` — `iops`, `KiB/s`, `ms` (await), `statvfs` — байты. Перепутанных
  мс/с и байт/ГиБ не нашёл.
* `btrfs filesystem du -s --raw` → `Total / Exclusive / Set shared` (`measure.py:163-174`):
  колонки разобраны правильно, для «сколько добавила ветка» берётся `exclusive`.
* BACKUP STAGE: марки времени — серверные `UNIX_TIMESTAMP(NOW(6))`, дельты в мс;
  последовательность совпадает с `branchctl` (`server.rs:407,504`) и с README §1.
* `sample`: `dt` считается по `time.monotonic`, `await = ms_written/writes`, дельты
  `df`-байт — всё в порядке; `diskstats` парсится по правильным индексам.

### H7 (major). Точное время `branchctl` выбрасывается, а артефакт называется `.json`

`measure.py:411-414` запускает команду с `stdout=<файл>` и `stderr=subprocess.STDOUT`.
`branchctl` же печатает итог в **stderr**: `offline shutdown/snapshot/restart: N ms`
(`src/main.rs:206`) и `online backup lock wait: ... ms; held through snapshot/release: ... ms`
(`:247`), а JSON статуса — в stdout последним. В результате `run-N/snapshot.json` и
`branch.json` — это «текст + JSON», невалидный JSON (проверено фейковым `branchctl`:
`json.load` → `JSONDecodeError: Expecting value: line 1 column 1`), а точное число простоя
(измеренное `Instant` внутри `branchctl`, без опроса) не попадает ни в CSV, ни в паспорт.

Почему это major, а не косметика: план §7.3 (таблица E) требует рядом с клиентским простоем
колонку `branchctl (stderr), мс` и правило «расхождение больше 10 % означает, что мы неверно
поняли, что именно мерили». Харнесс физически имеет это число на диске, но не разбирает его.
Плюс README §7 (`:301`) обещает «JSON branchctl», а §9.5 (`:365-366`) предлагает проверять в
нём `"online": false` — как текст это сработает, как JSON — нет.

Как исправить: добавить `--stderr-file` (или писать stderr рядом как `.err`), регуляркой
`offline shutdown/snapshot/restart: ([0-9]+) ms` писать `snapshot_branchctl_ms`,
`branch_branchctl_ms`; тогда `branchctl_ms` и `downtime_ms` можно сверять по правилу плана.

### H7b (та же находка, точность). Опрос сокета даёт ±100 мс

`measure.py:382-434`: `--interval 0.1`, `socket_up` = `connect()` к unix-сокету (+ проверка
pid-файла). Проверено на живом слушателе (сокет закрывается на N мс):

| реальный простой | измерено | `down_events` |
|---:|---:|---:|
| 30 мс | 105 мс | 1 |
| 60 мс | 204 мс | 2 |
| 150 мс | 315 мс | 2 |
| 400 мс | 526 мс | 2 |

То есть ошибка до одного-двух интервалов, и короткий простой может выглядеть как ноль.
README §3 (`:74-78`) честно пишет «±100 мс» — это снимает часть вопроса, но для M5 («мс»)
и для `snapshot_downtime_pct_of_cmd` этого мало, тем более что `snapshot_cmd_ms` точен до
долей мс: две метрики в одном проценте имеют разное разрешение. Лечится тем же разбором
stderr (H7) либо `--interval` 0.01–0.02 плюс запись `interval_ms` в CSV (сейчас он есть
только в `.timing.json`).

### H8 (major). Паспорт прогона не соответствует §7.2

`run_branch_bench.sh:818-844` + `measure.py meta` пишут: label, fs, size, outer_gib, runs,
image, mountpoint, lab_root, branchctl(+версия), mariadb server/client/version, user,
sysbench, fill_mode, tables, table_size, fill_threads, write_workload/seconds/threads,
rand_seed, started_at/finished_at/status, kernel, cpu_count; `meta.json` добавляет hostname,
machine, cpu_model, mem_total_kb, os, git_commit(cdc-bench-infra), bench_version.

Чего требует план и нет в паспорте:

* **коммит `mdb-branching`** — только `branchctl --version` = `0.1.0` (версия крейта из
  `Cargo.toml`). Релизов и тегов у инструмента нет, поэтому `0.1.0` не идентифицирует код;
  план требует `mdb-branching @ c0eb83a8`. Лечится двумя строками: `git -C <checkout> rev-parse HEAD`
  и `sha256sum` бинарника в `meta.env`.
* **режим** (`offline`/`snapshot-only`/`under-load`) в каждой строке — колонки в CSV нет
  вообще; план: «без него строка не читается».
* **образ**: mkfs-опции, mount-опции, UUID — лежат в `state/fs.env`, но в паспорт не копируются.
* **cnf** (pool=64M, log=32M, skip-networking, skip-log-bin) — константа `branchctl`,
  в паспорте не зафиксирована.
* **фикстура**: нет `COUNT(*)`/`SUM(k)` (правило §6.4.3 и `fixture-check.txt` §5.4) — только
  `fill_bytes_estimate` из `information_schema`.
* **шум**: только `ts_load1`/ts_cpu/ts_disk во время записи; нет PSI, `st`, `vm.dirty_*`,
  `iostat`, `docker ps`, `nvidia-smi` (§5.12/§6.1), нет `load1` до/после прогона.

### m8 (minor). `space_inner_*` — это внешняя ФС

`measure.py:244-253`: `btrfs filesystem usage -b` вызывается на `--mount`, то есть на
`$MOUNTPOINT` — **внешней** ФС образа. Имя метрики и README §2 (`:41`) читаются как «внутри
лаборатории». Переименовать в `space_outer_btrfs_{used,free}_bytes`.

### m9 (minor). README §3 переоценивает пользу сравнения внешних ФС по месту

`README.md:89-96` утверждает, что двойное CoW проявится в `space_image_allocated_bytes` и
`space_df_used_bytes` внешней btrfs. Образ предвыделен `fallocate` и никем не снапшотится
(снапшоты — внутри лаборатории), поэтому `st_blocks*512` всегда равен `OUTER_BYTES`
(`measure.py:216-222`), а `df` на внешней ФС показывает размер образа + метаданные на обеих
ФС. По времени разница реальна (каждая запись 4 КиБ в `disk.img` для btrfs — COW-аллокация,
для XFS — перезапись на месте), по месту — нет. Либо убрать утверждение, либо добавить
`btrfs filesystem du -s $IMAGE` (exclusive/shared самого файла образа).

## 5. Идемпотентность и блокировки (вопрос 5)

### H5 (major). Нет прогревочного прогона, а число повторов не то, что требует план

`RUNS=3` (`run_branch_bench.sh:29`), цикл `:852-856` прогоняет все `run=1..RUNS` одинаково, все
идут в медиану (`summarize.py:178-195`). План §6.3: «Первый прогон блока — прогревочный, в
медиану не идёт… на блок из 5 учитываемых — 6 запусков, на блок из 3 — 4 запуска», и это
фиксируется в паспорте. Значит либо `--runs` по умолчанию должен быть 4/6, либо нужен
`--warmup 1` с пометкой прогревочного прогона в CSV.

### H3 (major). Ветки и снапшоты предыдущих прогонов живут до конца серии

`branch create` поднимает ветку (`src/main.rs:269` → `start()`), а останавливается она только
в `stop_lab_instances` (`:466-474`) после последнего прогона. Значит на `run 2` в памяти уже
два `mariadbd` (по 64M pool, но плюс потоки, page cache, фоновый flush и purge), на `run 3` —
три, плюс накапливаются снапшоты и место (`README:97-100` это признаёт для места, но не для
шума). Следствие: тренд по номеру прогона (правило §6.4.5) нельзя отличить от эффекта
накопления, а `space_df_avail_bytes` монотонно падает — на маленьком образе это путь к ENOSPC
(правило §6.4.7).

Как исправить: после `after-write` (и до него — см. H2) делать `branchctl stop b$run`,
оставляя живым только `main`; в CSV писать число живых инстансов на фазу.

### H2 (major). `after-write` без `sync` и без остановки → M3 занижен

`run_branch_bench.sh:742-743`: `phase_write` (sysbench, 30 с) → сразу `probe_space after-write`.
Грязные страницы InnoDB, redo и doublewrite на диск ещё не легли, поэтому `btrfs filesystem du`
(и `df`) показывают меньше, чем ветка реально заняла; величина зависит от `vm.dirty_*` и от
момента фонового флашера. План §5.8 прямо требует «обе ветки… сразу чисто останавливаем» перед
замером места, а `branchctl` перед `umount` делает `btrfs filesystem sync` (`src/main.rs:317`).
В харнессе слова `sync` нет ни в одном файле (проверено `grep`).

Как исправить: перед `after-write` — `branchctl stop b$run` (и это же закрывает H3) или хотя бы
`btrfs filesystem sync "$LAB_ROOT/fs"`; отдельной метрикой записать длительность sync.

### m4 (minor). `flock` берётся поздно и наследуется детьми

`run_branch_bench.sh:808-812`: замок берётся **после** `prepare_fs.sh` (`:792-795`) и после
проверок, поэтому два параллельных запуска успевают одновременно пройти `prepare_fs` на одном
образе. Дальше `exec 9>…` оставляет fd 9 открытым у всех детей; проверено на модели
(родитель закрыл свой fd, ребёнок `sleep` держит замок): второй запуск получает `flock: BUSY`.
В реальности fd 9 наследует и `mariadbd`, которого спавнит `branchctl`: после жёсткого
падения харнесса живой сервер держит замок, и следующий запуск умирает с сообщением
«another branching run holds …», хотя никакого запуска нет.

Как исправить: `mb_run() { "$@" 9>&-; }` (или `flock --close`), брать замок до `prepare_fs`
и писать в него `$$`/дату для диагностики.

### m1 (minor). `state/fs.env` без кавычек

`prepare_fs.sh:236-264` пишет `IMAGE=/path/...` без экранирования, `lib/common.sh:298-301`
делает `. "$path"` с `set -a`. `--root` с пробелом ломает загрузку (проверено):

```
/tmp/root with space/state/fs.env: line 4: with: command not found    rc=127
```

Плюс `STATE_VERSION` пишется, но не проверяется (`:302-312` проверяет только наличие ключей),
а произвольная строка в файле выполнится от root (файл root-owned 0644 — риск невелик, но
это единственное место, где данные становятся кодом). Как исправить: писать через
`printf %q` и читать `while IFS= read -r`, либо JSON + `python3`; проверять `STATE_VERSION=1`.

### m5 (minor). Литеральный `rm -rf` в обход `mb_safe_rm_rf`

`run_branch_bench.sh:266-268` удаляет старые артефакты напрямую. Защита там своя
(канонический путь под `$ARTIFACTS_DIR`, `:260-263`) и достаточная, но комментарий
`lib/common.sh:258-259` («a literal rm -rf is not used anywhere») неверен — и `tests/smoke.sh:25`
тоже содержит `rm -rf` (там он безопасен). Поправить комментарий или завести общий помощник.

## 6. Python: `measure.py`, `summarize.py` (вопрос 6)

### Что проверено и работает

* `summarize.py` не делит на ноль: отсутствие `baseline` → нет `write_slowdown_pct`;
  `space_main_total_bytes = 0` → нет `space_branch_exclusive_pct` и `*_per_data_gib`
  (проверено на синтетическом CSV: 8 строк, сводка построилась, `derived` — только те две
  метрики, которые вычислимы).
* Сортировка: колонки `(size, fs, label)`, строки — по `PHASE_ORDER` и имени метрики;
  `percentile` (линейная интерполяция, тип 7) и `median` корректны, при n=1 скобки IQR не
  печатаются (`:289`).
* CSV: заголовок проверяется побайтно (`:144`), строки неверной длины отбрасываются,
  `csv.writer` экранирует сам; в шелле `mb_metric` заменяет запятые в `note` (`common.sh:344`).
* `measure.py selfcheck`, `probe`, `sysbench`, `lab` проходят на реальных фикстурах из
  `smoke.sh` (44 проверки OK).

### m10 (minor). Тихие пропуски и несогласованный `--min-runs`

* `summarize.py:294-352` молча не пишет производную метрику, если не хватает входов — в отчёте
  это выглядит как «её не считали». Стоит добавить в `summary.md` строку
  «derived не посчитаны: … (причина)».
* `summarize.py:465`: `--min-runs` по умолчанию 2, а `README:339-341` обещает предупреждать про
  «меньше трёх репетиций». При `--runs 3` предупреждения не будет никогда; при `--runs 2` —
  тоже. Поставить default 3 (или привести README к 2).
* Единица группы берётся из первой строки (`:169-170`, `:420`): если одна и та же метрика
  пришла в разных единицах, таблица отформатирует все ячейки в первой — молча.

### m7 (minor). Молчаливое отбрасывание метрик

`lib/common.sh:337-338` (`[ -z "$value" ] && return 0`) и `measure.py:84-86`
(пустое значение не пишется вовсе); `probe` для несуществующего дерева пишет только `warn`
(`:229-230`). В результате «нет данных» и «данные потеряны» неразличимы, а `summarize` не
может показать пропуск. Для деревьев уже есть правильный образец —
`space_<name>_bytes_error` (`:234`); применить его и к остальным.

### m12 (minor). Нет таймаута у `branchctl`

`measure.py:414` — `subprocess.Popen` без таймаута; `run_branch_bench.sh:278-309` — обёртки
без ограничения. Зависший `branchctl` (например, ждёт `wait_ready` до 30 с, но при залипшем
`umount` — дольше) держит `flock` и блокирует серию. `run_capture` таймаут поддерживает —
использовать и здесь, с записью `*_timeout=1`.

### m13 (minor). Подстановка датадира скрывает ошибку

`run_branch_bench.sh:724,733,743,755` передают `"main=$(mb_lab_field main datadir)"` прямо в
аргументы. Провал подстановки в аргументе `set -e` не ловит, получается `--tree main=`,
и `measure.py` падает с `--tree expects NAME=PATH` — сообщение не про причину. Разрешать путь
в переменную и проверять на пустоту.

## 7. Расхождения с планом `docs/branching-bench-plan.md` (вопрос 7)

### B1 (blocker). `--fs xfs` — это не XFS-плечо плана

План (§3.3 п. 6, строки 230-231): «В существующем харнессе `--fs xfs` — это **внешняя** ФС
образа (внутри всё равно Btrfs), а не reflink-ветка. Это другая метрика; путать её с плечом
XFS из §3.2 нельзя». Приложение B: «**Главная дыра — XFS**… ячейка `xfs` сейчас отвечает на
вопрос „как влияет ext4-vs-XFS под образом“, а не „сколько стоит XFS-ветка через
`cp --reflink`“». В девяти ревьюируемых файлах слова `reflink` нет ни одного (проверено
`grep -rn reflink` по ним); единственные упоминания в каталоге — в комментариях вне-scope
файла `run_raw_branch.sh`, который, по его же словам, reflink-клон не делает.

Код при этом честно называет вещи в README (`:266`: «--fs btrfs|xfs | все | внешняя ФС образа»),
но **метка `fs=xfs` уходит в `meta.env`/`meta.json`, в колонку `fs` CSV и в заголовки
`summary.md`** (`summarize.py:166,204,369-372`), а §8 README показывает пример таблицы с
колонками «btrfs 20G | xfs 20G» и миллисекундами. Любой, кто возьмёт `summary.md`, прочитает
это как «XFS ветвится за 8240 мс» — ровно та подмена метрики, которую план запрещает.

Как исправить (минимум):

1. Переименовать измерение: `--outer-fs` (старый `--fs` — алиас), колонка CSV `outer_fs`,
   в заголовке сводки `outer btrfs 20G`; в `meta.json` — `branch_method` = `btrfs-subvolume`.
2. В `summarize.py` не выводить `xfs` как «ФС ветвления», пока `branch_method != reflink`.
3. Для полноты плана — Приложение B п. 1: `--branch-method btrfs|reflink` (датадир прямо в
   XFS-образе, клон `cp -a --reflink=always`, старт `mariadbd` с тем же `server.cnf`).
   Тогда же понадобится проверка `xfs_info | grep reflink=1` (план §5.3, Прил. C #6): сейчас
   `mkfs.xfs -f -L` (`prepare_fs.sh:433`) опции не задаёт и результат не проверяет.

### Остальные расхождения, по убыванию важности

| # | План | В харнессе | Вердикт |
|---|---|---|---|
| 1 | Прил. B п. 2: `measure.py ready` — AF_UNIX handshake + `SELECT 1` | только `connect()` к сокету раз в 100 мс | H7b |
| 2 | Прил. B п. 3: `snapshot-raw` — два таймера (snapshot и snapshot+sync) | нет; `snapshot_cmd_ms` — вся команда вместе со stop/start | major, не реализовано |
| 3 | Прил. B п. 4: `space-delta` — контрольная ветка без записей + ветка с фиксированными 1 ГиБ | нет; только sysbench `--write-seconds`, не нормированный на ГиБ | H2/H3 |
| 4 | Прил. B п. 5: `stall` — окно sysbench вокруг снапшота (p95/p99) | нет; M4 = «ветка медленнее источника» | major, не реализовано |
| 5 | §6.2 калибровка 10 прогонов, таблица F | нет | H6 |
| 6 | §6.3 прогревочный прогон, n=5/3 | нет, n=3 по умолчанию, все в медиану | H5 |
| 7 | §6.4 правила дисквалификации (7 шт.) | нет ни одного | H6 |
| 8 | §7.2 поля паспорта | частично | H8 |
| 9 | §7.3 таблицы A-F генерирует `summarize.py` | таблица одна (фаза x метрика x ФС x размер), min/max/IQR есть, CV нет, режима нет | major, частично |
| 10 | §1.2 «M4/M5 только offline-варианты» | offline есть, `under-load` нет | ожидаемо (Прил. B) |
| 11 | Прил. B: «ни одного шага, который молча продолжает после ошибки» | `unmount`, `stop_lab_instances`, BACKUP STAGE, sampler — глушат | H1 + minor |
| 12 | Прил. B: «никаких захардкоженных путей» | `/usr/sbin/mariadbd`, `/usr/bin/*`, `/usr/share/sysbench` — дефолты с флагами, приемлемо; `run/`, `fs/instances`, `fs/snapshots` захардкожены под раскладку `branchctl` | minor, документировать |

### H6 (major). Правила дисквалификации и калибровка отсутствуют

Ни один из семи пунктов §6.4 не проверяется, а §6.2 (калибровка) без таблицы F делает, по
словам плана, «таблицу результатов блока недействительной». Дешёвые проверки, которые можно
добавить без нового кода (данные уже есть):

* `snapshots.<name>.phase == "ready"` после `snapshot`/`branch create` — поле есть в
  `branchctl status` (`src/main.rs:283-286`), а `measure.py lab --require-running`
  (`:1000`) уже написан и **ни разу не используется**;
* `instances.<name>.running == true` перед фазой записи (сейчас проверяется только `main`
  после init, `run_branch_bench.sh:751`);
* `server.err` на `Shutdown complete` не после нашего `stop` (правило 6) — файлы уже
  копируются в `diagnostics/`;
* `btrfs filesystem usage -b` → `Device unallocated` < 10 % образа (правило 7) — парсер уже есть
  (`measure.py:177-196`), но `Device unallocated` не читается;
* `load1` до/после прогона (правило 1) — `ts_load1` пишется только во время записи;
* `COUNT(*)`/`SUM(k)` фикстуры до и после (правило 3).

## 8. Мелкие замечания

* **m6** `measure.py:268-272,328-331`: `ts_cpu_busy_pct = 100*(total-idle)/total` — `iowait`
  в Linux не входит в `idle`, поэтому «busy» и «iowait» считают его дважды (сумма > 100 %);
  `total` включает `guest`, который уже учтён в `user`. Считать `busy = total - idle - iowait`.
* **m11** `run_branch_bench.sh:233-247`: `--branchctl` с неисполняемым путём молча даёт пустую
  строку, и `preflight` пишет «branchctl not found; build it» вместо «путь неверный».
  `--check` (`:538-611`) не проверяет длину `$LAB_ROOT` (48 байт), доступность записи в
  `--artifacts-dir`, наличие замка и соответствие `state/fs.env` запрошенным `--fs/--size`.
* **m14** `prepare_fs.sh:150-152`: `size+extra > 1024` отвергается, хотя ограничение
  `branchctl` — на внутренний размер (`src/main.rs:26`), то есть `--size 1024` возможен.
  `:165-168` считает `${#LAB_ROOT}` (символы), а `branchctl` — байты (`main.rs:361`).
* **m15** `prepare_fs.sh:206-208` защищает `lab/` флагом `--drop-lab`, но `:228` удаляет
  `datadir/` и `dumps/` без вопросов; `--clean` оставляет корень и маркер; `--init-datadir`
  (`:332-345`) не используется ни одним сценарием.
* **m16** мёртвое: `mb_branchctl` (`common.sh:369`, не вызывается), `--require-running`,
  `--with-block-ddl`, `--strict`, `--expect`, `--extra`, `--split-labels`, `--samples`,
  `--duration` (реально используется только `--stop-file`).
* **m17** README не описывает `--no-prepare` (самый рискованный флаг), `--artifacts-dir`,
  `--write-workload`, `--rand-seed`, `--database`, `--no-summary`; §7 обещает JSON в
  `snapshot.json`; §9.5 предлагает искать в нём `"online": false`.
* **m18** `tests/smoke.sh` не покрывает: round-trip `write_state`/`mb_state_load` (в т.ч. с
  пробелом), `measure.py watch`, `flock`, `summarize --split-labels`, `--label` длиной > 64,
  симлинк внутри корня (проверяется только `/etc` и путь вне корня). `check_env.sh:270`
  вытаскивает версию как шестое поле из человеческой строки, `:322` использует `$MDB_ROOT` как regex.
* **m19** `dry_run.sh:110`: label = `prefix-fs-sizeG-dry`, длина не проверяется → напечатанная
  команда может упасть на `mb_require_label`; `--extra-gib`/`--min-free-gib` в матрицу не
  входят, поэтому `--full` не показывает их влияние.
* **m20** `run_branch_bench.sh:511-516`: в trap `local rc=$?` — на INT/TERM это код последней
  команды, а не 130; trap ставится только на `:816`, поэтому сбой в `prepare_fs`/`mb_state_load`
  не размонтирует ФС; `meta.json` не пишется при аварийном выходе (`mb_meta_flush` только на
  `:865`), хотя `meta.env` уже есть.

## Что проверено и подтвердилось

1. **Bash-каркас.** `set -euo pipefail` во всех четырёх скриптах; `bash -n` чисто; все
   внешние команды идут через `mb_run`/`mb_timed`; кавычки расставлены; `--dry-run` не трогает
   диск (проверено `dry_run.sh --full` и оба `--dry-run`).
2. **`tests/smoke.sh` проходит целиком** (44 проверки, включая `probe`, `sysbench`, `lab`,
   сводку и guard-тесты) — на macOS, без root, без нагрузки.
3. **`mb_safe_rm_rf` не выпускает за корень** — шесть векторов, см. §1.
4. **CLI `branchctl` совпадает** — все команды/флаги/имена/поля JSON, см. таблицу §3;
   `init --size-mib` в диапазоне `1024..=1048576`; `stop`/`start`/`unmount`/`status` — как в
   `src/main.rs`; `--version` есть (clap `version`).
5. **Пути раскладки совпадают**: `run/<name>/{server.sock,server.pid}`, `fs/instances/<name>`,
   `fs/snapshots/<name>` — по `src/main.rs:112-115` и `server.rs:144`.
6. **Потоки stdout/stderr разобраны верно**: `status`/`init`/`branch` печатают JSON в stdout
   (`main.rs:449,469`), ошибки — в stderr + `exit 1`; харнесс это использует (`lab-init.json`,
   `*_cmd_ms`) и не парсит stdout как JSON с примесью stderr — кроме `mb_watch` (H7).
7. **Семантика offline-снапшота понята правильно**: `stop` → `snapshot` → `start` внутри
   `capture()` (`main.rs:195-206`), поэтому простой, измеренный вокруг `snapshot`/`branch create`,
   — это реальный простой источника; `branch create` тоже перезапускает `main` (через
   `capture()`), и README §3 это честно описывает.
8. **Online-путь корректно не измеряется**: `capture_online` требует ровно `13.2.2`
   (`main.rs:216`) до взятия блокировки, поэтому отказ безопасен; справочный BACKUP STAGE
   повторяет ту же последовательность, что `server.rs:407,504` (без `BLOCK_DDL`), и README §1
   это верно описывает.
9. **Единицы метрик не перепутаны** (мс/с, байты/ГиБ, iops, KiB/s, await ms) — см. §4.
10. **`summarize.py` не падает на пропусках и нулях**, медиана/IQR/CSV/JSON корректны;
    `summarize.py` без данных → exit 2.
11. **Паспорт частично полон**: label, fs, size, runs, branchctl/mariadb/sysbench версии,
    fill/write-параметры, host (kernel/cpu/mem/os/git_commit cdc-bench-infra), start/finish/status.
12. **Идемпотентность `prepare_fs.sh`**: повторный вызов — no-op, `--check` только читает,
    adopt после крэша по метке+размеру, отказ форматировать образ с чужой подписью.
13. **Артефакты изолированы**: `--label` валидируется `[A-Za-z0-9._-]` (traversal невозможен),
    `--force-label` удаляет только каталог под `--artifacts-dir` (каноническая проверка).

## Что не проверено (ограничения ревью)

* **Живой прогон на Linux не выполнялся** (это macOS, нет root/loop/branchctl/MariaDB-13.2.1
  на хосте; на homelab тяжёлые прогоны без разрешения не запускались). Всё, что касается
  `mount`/`loop`/`branchctl`, проверено по коду и документации, а не исполнением.
* Поведение `mkfs.btrfs`/`mkfs.xfs` на предвыделенном файле, `fallocate` на конкретной
  хост-ФС, реальные числа `btrfs filesystem du` — не воспроизводились.
* Аутентификация `mysql` через unix_socket на живом сервере не проверялась; вывод «сработает»
  сделан по конструкции: харнесс вызывает клиент ровно так же, как сам `branchctl`
  (`server.rs:305-318`), который без этого не смог бы поднять ни один инстанс.
* `run_raw_branch.sh` (появился в 00:48, дописывается) не ревьюился.

## Порядок исправлений до первого прогона

1. **B1** — переименовать измерение в `outer_fs`/`branch_method`; иначе первые же числа по
   `xfs` будут прочитаны как XFS-ветвление (Прил. B плана).
2. **H1** — не удалять лабораторию после провала `branchctl unmount`; иначе первый же сбой
   оставит смонтированную btrfs без образа и с потерянным манифестом.
3. **H4** — проверка `findmnt`/`[ -b $LOOP ]` перед прогоном (одна строка, защищает от
   типовых неверных чисел).
4. **H2 + H3** — `branchctl stop b$run` (и `btrfs filesystem sync`) перед `after-write`;
   закрывает и M3, и дрейф состояния между прогонами.
5. **H7** — писать stderr отдельно и разбирать `offline shutdown/snapshot/restart: N ms`;
   заодно `.json`-артефакты станут валидным JSON.
6. **H5, H6, H8** — прогревочный прогон, правила дисквалификации, коммит `branchctl` в паспорт
   (§6.3, §6.4, §7.2) — это не код ради кода, а условия, при которых план разрешает
   публиковать таблицы.
7. Дальше — minors по списку §8, начиная с m1 (state-файл) и m4 (flock), потому что они
   ломают повторные запуски.

## Как проверялось

```
bash bench/branching/tests/smoke.sh                     # 44 checks, OK
bash bench/branching/dry_run.sh --fs xfs --size 10 --full
python3 bench/branching/summarize.py <синтетический CSV>  # edge cases: 0, нет baseline, n=1
python3 bench/branching/measure.py watch -- /tmp/fake-branchctl ...   # простой 30..400 мс
python3 -c "import measure; measure.socket_up(...)"      # 200/200 на двух стилях слушателя
# state/fs.env с пробелом в --root:  . "$path"  -> rc=127, "with: command not found"
# mb_safe_rm_rf: симлинк/../относительный/пусто/чужой корень/без маркера -> отказ
# fd 9: ребёнок держит flock после закрытия fd у родителя
# rm --one-file-system на смонтированной точке и на родителе точки (docker, ubuntu:24.04)
gh api repos/drrtuy/mdb-branching/contents/src/{main.rs,server.rs,storage.rs,README.md}
```

Источники: `docs/branching-bench-plan.md` (§3.3, §5.5–5.11, §6, §7, Прил. B/C),
`docs/reviews/bench-harness-review.md` (формат и требования к коду),
`mdb-branching` @ `c0eb83a8` (`src/main.rs`, `src/server.rs`, `src/storage.rs`).

## Сверка документации с кодом (docs consistency review)

> Источник: `docs/reviews/docs-consistency-review.md`

- **Дата:** 2026-12-14, снимок ~00:50 CET.
- **Репозиторий:** `cdc-bench-infra`, ветка `main`, HEAD `28503be`.
- **Что сверялось:** `README.md`, все `docs/*.md`, `docs/reviews/*.md`, `bench/README.md`,
  `bench/branching/README.md`, `ansible/README.md`, `local/README.md` — против кода
  (`local/`, `ansible/`, `bench/`, `terraform/`), git-индекса и фактического состояния дерева.
- **Режим:** только чтение и статические проверки. Docker/Ansible на стенде не запускались,
  на homelab ничего не отправлялось, файлы кода не правились. Из исполняемого — только
  `scripts/check-repo.sh --only markdown` (read-only линтер).

> **Важно про снимок.** На момент сверки `bench/lib/common.sh`, `bench/run_*.sh`,
> `bench/summarize.py`, `bench/queries/03_order_by_k.sql` и `bench/remote/*` были
> **изменены в рабочем дереве** (mtime 00:46–00:47) другим агентом: в них добавляются
> lock, `pending_records`-совместимость и правка комментария про индекс `k`. Всё, что ниже
> помечено «HEAD», относится к коммиту `28503be`; ссылки на `bench/*` без пометки могут
> сдвинуться после коммита этих правок. К 00:52 другой агент начал править и `bench/README.md`
> (добавляет fallback-имена счётчиков, блокировку, коды возврата), поэтому **все ссылки на
> `bench/README.md` ниже — по HEAD** (`git show HEAD:bench/README.md`); в рабочем дереве файл
> уже другой, и часть замечаний 5/17/18/25 может закрыться после его коммита.
> Остальные документы (`README.md`, `docs/*`, `local/README.md`) не менялись.

## Сводка

| Severity | Кол-во |
|---|---:|
| blocker | 4 |
| major | 20 |
| minor | 7 |

Главные риски: (1) по документам стенд поднимается «с нуля», а двух конфигов нет в git;
(2) ключевое объяснение маршрутизации ProxySQL в `local/README.md` и `local-stand.md`
противоречит и живому эксперименту, и `docs/proxysql-routing.md`; (3) версии плагина/API
названы четырьмя разными способами; (4) набор A–E в `bench-methodology.md` описывает
не тот харнесс, который дал числа в `measurements-local.md`.

## Противоречия

| № | Sev | Документ:строка | Противоречие | Доказательство | Что правильно / как исправить |
|---|---|---|---|---|---|
| 1 | blocker | `docs/local-stand.md:6-7`, `:632-636`; `README.md:5` | «По документу стенд поднимается с нуля», «все упомянутые пути существуют», но свежий клон не поднимает стенд: `local/up.sh` копирует два `.cnf`, которых нет в git (и `local/images/mariadb/duckdb-pair/` тоже не существует). | `git ls-files local/config` → только 4 `*.tmpl`; `git check-ignore -v local/config/99-local-source.cnf` → `.gitignore:15:*.cnf`; `local/up.sh:239-240` → `cp config/99-local-*.cnf runtime/config/`; `ls local/images/mariadb/duckdb-pair` → No such file. Блокер уже описан в `docs/reviews/2026-12-13-pre-bench-review.md:196,221`, но в более новом `local-stand.md` не упомянут, а §8 утверждает обратное. | Либо переименовать в `99-local-*.cnf.tmpl` и рендерить в up.sh, либо добавить в `.gitignore` исключения `!local/config/99-local-*.cnf` и закоммитить файлы. В `local-stand.md` §7/§8 убрать «с нуля»/«все пути существуют» или оговорить, что нужны артефакты пары. |
| 2 | blocker | `local/README.md:281-285`; `docs/local-stand.md:498`, `:537-545` | Утверждается: «ProxySQL матчит не исходный SQL, а нормализованный `digest_text`; пробелы после запятых в нём убираются». Это неверно для `match_pattern` (а правило использует именно его): пробел после запятой меняет маршрутизацию, т.е. матчится текст запроса; нормализация — только у `match_digest`/`stats_mysql_query_digest`. | `docs/proxysql-routing.md:20-26` («`match_pattern` — PCRE по сырому тексту, `match_digest` — по нормализованному»); `docs/measurements-local.md:77` («ProxySQL матчит сырой текст»); `bench/queries/03_order_by_k.sql:2-4` (комментарий «matches the raw statement text»); живой эксперимент в `docs/reviews/bench-harness-review.md:346-363` (два запроса с одинаковым digest ушли в 10 и 30). | Писать: правило 1 — `match_pattern`, поэтому оно сверяется с текстом запроса (пробелы после запятых важны); digest — для `match_digest` и для проверки маршрута в `stats_mysql_query_digest`. Заодно поправить `ansible/roles/proxysql/defaults/main.yml:35-37` (комментарий повторяет ту же ошибку). |
| 3 | blocker | `docs/measurements-local.md:10-11`; `local/README.md:126-131,190,195,223-224`; `ansible/group_vars/all.yml:99,110` | Версия пары названа по-разному: «2.0.1-3» (measurements) против «2.0.2» (local/README, роль) при том, что движок из пакета — 2.0.1. Число Plugin API: 10 (local/README, measurements, review), 8 (план AWS), 15 (дерево движка в features); при этом `local-stand.md:523-524` утверждает, что «число API в документации не фиксируется», хотя `local/README.md:195-196` фиксирует N=10. | `git show HEAD:ansible/group_vars/all.yml` (строки 99,110): `duckdb_engine_package_version: 1:13.2.1-2.0.1...`, `cdc_plugin_version: "2.0.2"`; `docs/CDC_APPLY_SPEED_AWS_PLAN.md:34` — «2.0.2, API 8»; `docs/features-local-bench.md:136-138` — перечень 8/10/15; `docs/measurements-local.md:10-11` — «2.0.1-3, API 10». | Зафиксировать один факт (что реально печатает `information_schema.PLUGINS` на паре) и одну формулировку: версия модулей = PLUGIN_VERSION из VERSIONS (роль пиннит 2.0.2; движок из пакета — 2.0.1), API = фактическое N с суффиксом `;duckdb-api=N`. В плане AWS пометить «API 8» историческим; в `local-stand.md:523-524` убрать «не фиксируется» или сослаться на §«Какие версии» в local/README. |
| 4 | blocker | `docs/bench-methodology.md:177-187`, `:215-220` | Набор A–E описан иначе, чем в харнессе, который дал числа: по methodology C — без отчётов, D — отчёты напрямую + OLTP через прокси, E — «главный прогон» с отчётами через прокси. В коде/README: C — OLTP через прокси + параллельные отчёты в hostgroup 30, D — 8 аналитических запросов на DuckDB (напрямую и через прокси), E — те же запросы на InnoDB. Методика также утверждает, что E «в роли нет, запускается вручную» — в харнессе E реализован. | `bench/README.md:191-197`; `bench/run_proxysql.sh` (HEAD):4-12, 164-170, 435 (`scenario_d`), 457 (`scenario_e`); `docs/measurements-local.md:53-66` использует смысл D=DuckDB, E=InnoDB. | Переписать §5 methodology под текущий харнесс (A: direct; B: proxy без правил; C: proxy + правило + отчёты; D: 8 запросов DuckDB; E: 8 запросов InnoDB) либо явно разделить «набор A–E роли Ansible» и «набор A–E `bench/run_proxysql.sh`» и дать ссылку на второй. |
| 5 | major | `bench/README.md` (HEAD):141,157,171,174,177 | README харнесса документирует счётчики `Duckdb_cdc_backlog_records`, `Duckdb_cdc_src_transactions`, `Duckdb_cdc_apply_thread_cpu_us`, которых, по ревью плагина, в API нет; в ansible-роли и methodology те же метрики называются `pending_records`/`received`, а CPU-счётчика нет вовсе. Пока имена не сведены, `--check`/drain/paced либо падают, либо меряют не то. | `bench/lib/common.sh` (HEAD):371,407 — `backlog_records`; `bench/run_cdc_apply.sh` (HEAD):328-329 — preflight требует `Duckdb_cdc_backlog_records`; `bench/summarize.py` (HEAD):32,35,38 — `src_transactions`, `backlog_records`, `apply_thread_cpu_us`; `docs/bench-methodology.md:46,81,373` и `ansible/roles/bench/files/summarize.py:74` — `pending_records`/`received`; `docs/reviews/bench-harness-review.md:218-268` — в `status[]` плагина есть `pending_records`/`received`, backlog/CPU-счётчиков нет. | Привести harness к фактическому API (`pending_records`, `received`), удалить/переопределить `apply_cpu_us_per_tx`, добавить в `--check` полный список ожидаемых имён и синхронизировать `bench/README.md` с кодом. Если сборка 2.0.1-3 действительно отдаёт `backlog_records`, зафиксировать это в README как версионную разницу и проверять оба имени. |
| 6 | major | `local/README.md:7-12`; `docs/local-stand.md:38-41` | Таблица портов говорит `127.0.0.1:13306/13307` и «ProxySQL 6033 (MySQL), 6032 (admin)», а compose публикует порты на всех интерфейсах и наружу отдаёт 16033/16032; строка 12 того же README противоречит таблице («16033 (MySQL) и 16032 (admin)»). | `local/compose.yaml:26,51,80-81`; `local-stand.md:31` (16033→6033, 16032→6032) и §6 самого local-stand прямо перечисляет это расхождение. | В таблице local/README указать host-порты 16033→6033, 16032→6032 и что bind идёт на 0.0.0.0 (или поменять compose на `127.0.0.1:...` и оставить README). |
| 7 | major | `docs/bench-methodology.md:126-128`; `docs/local-stand.md:574-580` | «В Docker стенд drain в текущем виде не проходит», «для локального drain нужен отдельный драйвер на stop/start и копию тома». При этом drain и paced в Docker уже прогнаны и дали числа; харнесс делает их через `apply_hold` без остановки сервера и копии datadir. | `docs/measurements-local.md:31-33` (drain/paced на docker-стенде); `bench/run_cdc_apply.sh` (HEAD):413-488 — `fill_backlog` ставит `duckdb_cdc_apply_hold=ON`, затем `OFF`, datadir не копируется; `bench/README.md:138-153`. | Разделить два drain: (а) ansible-роль `bench/tasks/drain.yml` + `drain_node.py` (systemctl, копия datadir, только не-Docker) — не проходит в контейнере; (б) `bench/run_cdc_apply.sh --scenario drain` — работает в Docker и дал числа. В local-stand §6 заменить «нужен отдельный драйвер» на ссылку на харнесс. |
| 8 | major | `docs/bench-methodology.md:89-94` | §3 описывает drain как «CDC выключается, MariaDB останавливается, datadir копируется, drain_node.py восстанавливает копию и меряет». Это не тот drain, который описан в `bench/README.md:138-153` и которым получены числа. | `bench/run_cdc_apply.sh` (HEAD):413-445; `bench/README.md:138-146` (apply_hold, без остановки и копии). | Оговорить, что §3 — ansible-роль, а не `bench/`; либо переписать §3 под harness. |
| 9 | major | `docs/measurements-local.md:14,100`; `docs/local-stand.md:591-594`; `docs/features-local-bench.md:161` | Один и тот же стенд описан с разным размером фикстуры: measurements — 8×1 000 000 строк, local-stand/features — 8×100 000 (и local.yml задаёт 100 000). Числа §3 (время запросов, drain) сняты на другой фикстуре, чем документирует стенд. | `ansible/playbooks/local.yml:86-92` (`bench_table_size: 100000`); `local-stand.md:591-594`; `features-local-bench.md:161`; `measurements-local.md:14,100`; `bench/README.md:70` (дефолт `--table-size 100000`). | Указать, чем реально готовилась фикстура (похоже, `--create-fixture --table-size 1000000`), и обновить local-stand/features либо переснять числа на 100k. В паспорт прогона — фактический `COUNT(*)`, как уже требует methodology §6. |
| 10 | major | `docs/measurements-local.md:32,88-90` | Числа «бэклог / tx/s / секунды» не сходятся: 276 389 / 3,91 = 70 688, а не 74 139 (74 139×3,91 = 289 883, +4,9 %). В калибровке то же: calib-1 75 936/11,5 = 6 603 vs 6 328 (−4,2 %); calib-2 104 613/2,75 = 38 041 vs 34 871 (−8,3 %); calib-3 82 266/2,82 = 29 172 vs 27 422 (−6,0 %). paced, наоборот, сходится: 69 097×3,98 = 275 006. | Арифметика по таблицам `measurements-local.md:32,88-90`. | Либо пересчитать (похоже, drain-бэклог был 289 883, а 276 389 попал из paced), либо явно написать, что `backlog_at_release` ≠ `Δapplied` за окно и почему. Сейчас читатель не может воспроизвести ни одну строку. |
| 11 | major | `docs/measurements-local.md:98-99` | «Один прогон на сценарий. CV посчитать не на чем» противоречит §3 (по три прогона на конфигурацию, колонка CV 2,4/3,1/2,1 %) и §4a (три прогона калибровки). Там же порог «эффект меньше 10–15 % не отличим» противоречит §4a: «нельзя верить эффектам меньше 3–5 раз». | `measurements-local.md:43-51` (CV-колонка), `:84-94` (калибровка и «3–5 раз»), `:98-99`. | Переписать §5: для OLTP — 3 прогона и CV есть; для CDC — один прогон и разброс 5,5×, поэтому выводы только качественные; порог шума — один (например, «2×IQR калибровки»), а не 10–15 % и 3–5× одновременно. |
| 12 | major | `README.md:17` | В списке документов указан `docs/gpu-analytica-bench.md`, которого нет; по сообщению коммита `e033245` GPU-работа уже переехала в приватный `liqlos/duckdb-gpu-bench`. | `find docs -name '*gpu*'` — пусто; `git log --all -S gpu-analytica-bench` — единственный коммит `e033245`, где строка добавлена. | Убрать пункт из README или заменить на ссылку на `liqlos/duckdb-gpu-bench` без пути `docs/`. |
| 13 | major | `README.md:9-17`; `bench/README.md` (HEAD):3 | README («Что здесь есть») вообще не упоминает `bench/` — ни CDC/ProxySQL-харнесс, ни `bench/branching/`; в списке `docs/` нет `branching-bench-plan.md`. При этом `bench/README.md:3` говорит «два набора замеров», хотя в `bench/branching/` лежит третий. | `ls bench` (три раннера + `branching/`); `docs/branching-bench-plan.md` существует; README-таблица строк 11-17. | Добавить строку `bench/` (харнессы + branching) и документ branching в список `docs/`; в bench/README поправить «два» → «три» и дать ссылку на `branching/README.md`. |
| 14 | major | `README.md:23` | «`make check` … то же, что в CI» — неверно: `make check` = `secrets lint test` (включая `tests/smoke.sh`), а CI = права на `scripts/*.sh`, shellcheck только `scripts/*.sh`, `check-secrets.sh`, `check-repo.sh`; smoke в CI не запускается. Кроме того `make lint-md` вызывает несуществующий `scripts/check-md.py` и молча печатает SKIP. | `Makefile:19-49` (`lint-md: python3 scripts/check-md.py`, при ошибке печатается SKIP), `.github/workflows/ci.yml:49-79`, `ls scripts` — `check-md.py` нет. | Развести описание: «make check = секреты + линтеры + smoke; CI = права/shellcheck/check-secrets/check-repo». Либо добавить `scripts/check-md.py`, либо убрать цель/упоминание линтера markdown. |
| 15 | major | `README.md:46-50` | Таблица «Стенд»: `client` — «контейнер с sysbench и ProxySQL», но в compose ProxySQL — отдельный сервис, а в клиентском образе его нет; строка `proxysql` в таблице отсутствует, хотя в схеме выше он есть. | `local/compose.yaml:60-90` (client и proxysql — разные сервисы); `local/README.md:5-10` (четыре сервиса); `local/images/client/Dockerfile`. | Добавить строку `proxysql` (ProxySQL 3.0.13, порты) и убрать ProxySQL из описания client; либо оговорить, что на AWS ProxySQL ставится на client. |
| 16 | major | `docs/local-stand.md:11-15` | Документ объявляет себя описанием «рабочего дерева на 2026-12-13», где цель `analytics-pair` «пока не закоммичена», а «всё остальное совпадает с main». Сейчас дерево чистое, цель и Dockerfile закоммичены, документ сам лежит в `main`. | `git status` (до правок других агентов) — чисто; `git log --oneline -- local/images/mariadb/Dockerfile` → `4ce6fec`, `89da005`; HEAD `28503be`. | Убрать абзац про «незакоммиченные изменения» или заменить на «состояние HEAD <hash>»; каталог `duckdb-pair/` по-прежнему отсутствует — это оставить. |
| 17 | major | `bench/README.md` (HEAD):365-366 | «CDC сейчас не включён… реальные прогоны начнутся после установки пары» — устарело: `measurements-local.md` §2 содержит live/drain/paced прогоны, а сам bench/README:34-37 требует CDC `ACTIVE` для набора 1. | `docs/measurements-local.md:29-33`; `bench/README.md:34-37`. | Переписать «Что осталось»: CDC прогнан, осталось свести имена счётчиков (см. п.5), повторить paced (см. п.18) и снять числа на AWS. |
| 18 | major | `bench/README.md` (HEAD):148-153 | paced описан как «перед снятием hold ставится `reader_max_tps`». В коде (HEAD) пейс ставится **до заливки**, и там же комментарий, что иначе окно измеряет обычный drain. Числа paced в measurements получены старым порядком, т.е. документ и код описывают разные эксперименты. | `bench/run_cdc_apply.sh` (HEAD):446-461 (`bench_cdc_set duckdb_cdc_reader_max_tps "$PACE"` до `fill_backlog`, комментарий «Pace the reader for the whole fill»), `:478-479`; `docs/measurements-local.md:33,76` (пейсинг не сработал, ставить до накопления). | Описать текущий порядок («пейс выставляется до заливки; `pace_before_fill=1` в meta»). В measurements пометить, что 69 097 tx/s снято до этой правки и после неё требует повторного прогона (что и записано в §6). |
| 19 | major | `docs/local-stand.md:335` | «source поднимает `ssl-cert/ssl-key/ssl-ca` и отвечает `have_ssl=YES`» — код роли кладёт приватный ключ `0600 root:root`, а `mariadbd` работает под `mysql`; ревью считает это блокером, при котором `have_ssl` не поднимется. | `ansible/roles/common/tasks/tls.yml:52-58,162-171` (`mode: "0600"`, `group: root`); `docs/reviews/2026-12-13-pre-bench-review.md:146-150` (A2, блокер, не исправлен); `local-stand.md:638-640` сам говорит, что живой прогон не делался. | Либо починить роль (`owner: root, group: mysql, mode: 0640` для `server-key.pem`), либо в local-stand помечать утверждение как непроверенное; сейчас документ обещает работающий TLS, которого код не даёт. |
| 20 | major | `ansible/README.md:68-69`; `ansible/playbooks/_secrets.yml:11` | «В `--check` режиме prompts пропускаются, чтобы проверка была неинтерактивной» — ревью на ansible-core 2.20.5 показало, что `vars_prompt` вычисляется и в check mode (при закрытом stdin подставляется пустой default). | `docs/reviews/2026-12-13-pre-bench-review.md:183` (A11); `_secrets.yml:12-30` (`vars_prompt` с `default: ""` и assert). | Проверить на текущей версии ansible-core; если подтверждается — убрать `vars_prompt` из check-пути (assert наличия секретов) и поправить оба текста. |
| 21 | major | `ansible/README.md:93` | Таблица тегов: «`local.yml` — `common,mariadb,engine,cdc,bench`». В `local.yml` тегов плей нет, только `tags: [always]` на трёх задачах гейта, поэтому `--tags cdc` и т.п. не работают как обещано. | `ansible/playbooks/local.yml:29,34,42` (единственные `tags`); grep по файлу других тегов не даёт. | Либо проставить теги плеям в local.yml, либо убрать теги из строки README (оставить «—»). |
| 22 | major | `docs/CDC_APPLY_SPEED_AWS_PLAN.md:4,37` | План ссылается на `docs/cdc-speed-plan.md` и `docs/cdc-apply-speed-changes.md` как на документы репозитория. Первого в репозитории нет; про второй `bench-methodology.md:348` прямо говорит «этого файла нет в репозитории… не цитируйте как источник». | `find docs -name 'cdc-*'` — только `CDC_APPLY_SPEED_AWS_PLAN.md`; `docs/bench-methodology.md:348`; `docs/features-local-bench.md:25-27` (оба файла — дерево движка, не репозиторий). | В плане дать внешние пути (`~/fancy-duckdb-engine/docs/...`) или сноску «документы ветки движка, не репозитория»; `cdc-speed-plan.md` либо указать как внешний, либо убрать. |
| 23 | major | `local/README.md:331-333`; `ansible/README.md:159`; `docs/local-stand.md:597-599` | Взаимно противоречивые утверждения про arm64: local/README — «плагин имеет arm64-пакеты, но готовый .deb engine только amd64; режим repo собирается и на arm64»; local-stand — «режим repo собирается, но .deb движка только amd64»; ansible/README — «проверен локальный Docker-стенд на arm64: DuckDB YES». | `local/README.md:331-335`, `local-stand.md:597-599`, `ansible/README.md:159-160`; `docs/CDC_APPLY_SPEED_AWS_PLAN.md:33` (в архиве amd64+arm64 только server/test/SDK, не plugin). | Свести матрицу «режим × архитектура × что проверено»: `analytics` (release .deb) — amd64; `analytics-pair` — только под архитектуру сборки; на arm64 проверять pair/собранный движок, а не релизный .deb. Убрать или уточнить «проверен на arm64». |
| 24 | major | `docs/reviews/bench-harness-review.md:38-41,218-268,346-363`; `docs/reviews/2026-12-13-pre-bench-review.md:97-114,146-150,183` | Ревью не отмечают, что часть блокеров уже исправлена, а часть — нет. A1 (`regex_search`) исправлен; Q1/Q3 (проба и запрос 03) исправлены; при этом L1 (конфиги не в git), A2 (права TLS), M1–M3 (имена счётчиков) и H1 (лок есть только в `bench/branching`, в CDC/ProxySQL-раннерах HEAD его нет) остаются. Документы создают впечатление «2 блокера» / «5 блокеров», не говоря, какие закрыты. | `ansible/roles/cdc_plugin/tasks/position.yml:13-21` (фикс A1); `bench/run_proxysql.sh` (HEAD):300 и `bench/queries/03_order_by_k.sql` (id,k без пробела); `bench/lib/common.sh` (HEAD) — lock отсутствует; `docs/measurements-local.md:77` («исправлено»). | Добавить в оба ревью колонку/раздел «статус на 2026-12-14»: fixed (A1, Q1/Q3), open (L1, A2, M1–M3, H1). Иначе docs/reviews противоречат и коду, и measurements. |
| 25 | minor | `bench/README.md` (HEAD):229 | «Сортировка по неиндексированному `k`» — неверно: sysbench создаёт `KEY k_1 (k)`, и InnoDB отвечает по индексу; в measurements сказано ровно это. | `docs/measurements-local.md:68` («InnoDB отдаёт первые 20 строк по индексу»); `docs/reviews/bench-harness-review.md:405` (EXPLAIN: `index k_1, 20 rows`); в рабочем дереве комментарий `bench/queries/03_order_by_k.sql` уже правится на «index k_1 is usable». | Писать «сортировка по `k`, индекс `k_1` используется для первых 20 строк; DuckDB сортирует колонку целиком»; убрать «неиндексированный» и из README, и из комментария запроса. |
| 26 | minor | `docs/local-stand.md:423-436` | Описание `status.sh`: «replica: … `Duckdb_cdc_state`, `pending_records`, `applied`» и «не проверяет наличие ошибки в `Duckdb_cdc_error`». Скрипт печатает больше: `source_connected`, `applied`, `received`, `pending_records`, `apply_lag_seconds`, `error`, `duckdb_cdc_enabled`. | `local/status.sh:157-190`. | Либо перечислить фактический вывод, либо формулировать «печатает, но не проверяет/не валидирует» — сейчас список неполный и создаёт ложное впечатление, что error/lag не видны. |
| 27 | minor | `docs/features-local-bench.md:160` | В списке AWS-чисел «63-66k, 98,5k, 120k, 52-63k» стоит ссылка на `docs/bench-methodology.md:347`, где 120k нет; 120k фигурирует в `docs/infra-review.md:32` (по docs движка). | `bench-methodology.md:347` (63–66k, 98,5k, 5–6k, 41k, 52–63k); `infra-review.md:32` (`drain ~120k`). | Поставить ссылку на infra-review для 120k либо убрать 120k из строки. |
| 28 | minor | `docs/reviews/bench-harness-review.md:443-444` | Ссылка на `release-pair.json` как на существующий артефакт, в котором версионируется пара; файла в репозитории нет. | `find . -name '*release-pair*'` — ничего. | Убрать упоминание или сослаться на раздел «Какие версии должны совпадать» в `local/README.md`. |
| 29 | minor | `docs/branching-bench-plan.md:6,1322` | План датирован `main @ f4dc73a`, фактический HEAD — `28503be` (два коммита позже). Ссылка на measurements обещает «правило „3–5 повторов, медиана“», а там сказано «минимум 5 пар» (и это парный дизайн, а не повторы). | `git log --oneline -3` (28503be, e033245, f4dc73a); `measurements-local.md:94`. | Обновить hash или писать «main на 2026-12-14»; переформулировать ссылку («парный дизайн, ≥5 пар»). |
| 30 | minor | `bench/README.md` (HEAD):9; `docs/local-stand.md:21` | Одна и та же сеть названа по-разному: «compose-сеть `cdc-bench`» и «сеть `cdc-bench-net`». Фактически проект `cdc-bench`, сеть `cdc-bench-net` (ключ в compose — `cdc-bench`). | `local/compose.yaml:1` (`name: cdc-bench`), `:97-99` (`networks: cdc-bench: name: cdc-bench-net`). | В bench/README писать «сеть `cdc-bench-net` (ключ `cdc-bench`)» или наоборот, но одинаково. |
| 31 | minor | `docs/features-local-bench.md:279` | Ссылка «`bench/run_cdc_apply.sh:398-444`» для drain: после правок drain начинается на строке 413 (HEAD), 398 — уже хвост live. | `bench/run_cdc_apply.sh` (HEAD): `run_live` 344, `run_drain` 413, `run_paced` 446. | Обновить диапазон (413-445) или заменить ссылку на имя функции, чтобы не ломалась при правках. |

## Что проверено и подтвердилось

Ниже — то, что я реально сверил и что сошлось; это не «доверяем документам», а проверка по файлам.

1. **Арифметика §3 measurements.** Пересчитаны все ускорения: 222,9/4,03 ≈ 55; 58,9/1,67 ≈ 35; 350,3/6,84 ≈ 51; 296,8/11,1 ≈ 27; 443,2/14,7 ≈ 30; 217,7/3,38 ≈ 64; 382,7/20,7 ≈ 18; 0,23 vs 3,33 ≈ 14× медленнее. Проценты прокси: 1141→909 = −20,3 %, 1141→796 = −30,2 %; p95 +1,6 и +6,5 мс. Всё сходится с текстом (кроме несходимости drain/калибровки — п.10).
2. **Таблица proxysql-routing против measurements.** A/B/C (1141/909/796 TPS, p95 4,3/5,9/10,8 мс) совпадают дословно.
3. **local-stand §1.1 против compose.** Порты 13306/13307, 16033→6033, 16032→6032, тома, healthcheck только у source/replica, `restart: unless-stopped`, сеть `cdc-bench-net` — совпадают с `local/compose.yaml`.
4. **local-stand §3.2 против роли cdc_plugin.** Таблица опций совпала с `ansible/roles/cdc_plugin/defaults/main.yml`: spool 8 GiB, group 1000 мс/32 MiB, batch 200 мс/32 MiB, inject-workers 4, pipeline/accumulate/native-decode ON, checkpoint-wal 256 MiB, vacuum swap/every/online = ON/4/ON; server-id 112405, stream `cdc-bench`, БД `cdc_bench`.
5. **server-id.** 101 / 3 / 112405 в `local-stand.md:351-362` совпадают с `group_vars/all.yml` и `ansible/roles/mariadb/defaults/main.yml`.
6. **Версии MariaDB/ProxySQL/sysbench.** 13.2.1 и пакет `1:13.2.1+maria~ubu2404` — `group_vars/all.yml`, Dockerfile, compose, local/README; ProxySQL 3.0.13 — `group_vars/all.yml:125` и compose; sysbench 1.0.20 — local/README и клиентский образ. Расхождений по этим трём нет.
7. **README про legacy.** `deploy/` — 48 файлов, из них 41 `.sh`, 5 `.py`, 2 `.lua`; `measure/` — 64 файла. Совпадает с README:76 и infra-review.
8. **README про terraform/ansible.** Каталоги `terraform/envs/{arm-article,fast-x86,one-node,build}` и `archive` существуют; роли и плейбуки перечислены верно; `ansible/inventories/local/hosts.yml` есть; симлинки `playbooks/roles` и `playbooks/group_vars` существуют.
9. **README про CI.** Состав `ci.yml` (права, shellcheck, check-secrets, check-repo, без AWS) совпадает с README:72; `tests/smoke.sh` действительно прогоняет 5 наборов (terraform/ansible/yaml/compose/secrets).
10. **local-stand §2.5 против group_vars/local.** `duckdb_engine_install_mode: repo`, `install_packages: false`, `cdc_plugin_install_mode: so`, `install_artifact: false`, `so_src: local/artifacts/duckdb_cdc.so`, `mariadb_manage_service: false`, `cdc_plugin_manage_etc_hosts: false`, `cdc_source_hostname: source`, `duckdb_engine_memory_limit/checkpoint: 1G` — всё совпало.
11. **bench/README smoke-числа.** «1000 tx/s, 200 мкс/транзакция, TPS 999.5» — `bench/tests/make_fixture.py:5,47` и `bench/tests/smoke.sh:158` (`abs(tps-999.5)<0.01`).
12. **Markdown-линт.** `scripts/check-repo.sh --only markdown` проходит (на момент прогона — 27 файлов; после добавления соседних ревью — 32) — утверждение `local-stand.md:635` подтвердилось.
13. **Branching: online недоступен.** `bench/branching/README.md:19-24` и `docs/branching-bench-plan.md:19-23,77` согласованы: `branchctl --online` требует 13.2.2, публично её нет; `prepare_fs.sh:353-356` использует `--fs` только как внешнюю ФС, что честно оговорено в плане (Приложение B, 1249-1252).
14. **Описание статусов CDC.** `local-stand.md:391-396` («принимается STOPPED, RUNNING не требуется») совпадает с `ansible/roles/cdc_plugin/tasks/enable.yml:76` — это не противоречие, а честно описанное ограничение.
15. **Проверка маршрута в up.sh.** `local/up.sh:350` вызывает `check-routing.sh`; `local/check-routing.sh` чистит digest и требует hostgroup 30 — совпадает с `local/README.md:288-312`.

## Что не проверено

- Живой стенд, Docker, Ansible, MariaDB и плагин **не запускались** (правила задачи); всё, что требует ответа сервера
  (имена счётчиков, PLUGIN_VERSION/API, `have_ssl`, фактический размер фикстуры, работа `--check`/drain в Docker),
  проверено только по коду/документам. Поэтому пункты 3, 5, 19 — это «документы расходятся», а не «доказано, какое значение верно».
- Исходники движка (`duckdb-engine`, `dt-plugin`, `mdb-branching`) в этой сессии недоступны; утверждения из
  `docs/features-local-bench.md` про `ha_duckdb.cc`/`plugin.cc` и строки из `docs/cdc-experiments.md` не сверялись.
- AWS-числа (63–66k, 98,5k и т.д.) взяты из документов; сырых данных в репозитории нет (`local/artifacts/` пуст),
  пересчитать их нельзя.
- Ветка `main` во время сверки менялась другими агентами: к 00:50 в `bench/` были незакоммиченные правки.
  После их коммита часть замечаний (например, п.5 про `pending_records`, п.25 про индекс) может закрыться,
  а номера строк в `bench/*` — сдвинуться.

## Как проверялось (воспроизводимо)

```bash
git -C . log --oneline -3                 # HEAD 28503be
git ls-files local/config                 # 4 tmpl, 0 cnf
git check-ignore -v local/config/99-local-source.cnf
git show HEAD:local/config/proxysql.cnf.tmpl | sed -n '30,33p'
git show HEAD:local/config/proxysql-apply.sql.tmpl | sed -n '21,23p'
git show HEAD:bench/lib/common.sh | sed -n '360,420p'      # backlog/pending, нет lock
git show HEAD:bench/run_cdc_apply.sh | grep -n 'reader_max_tps|apply_hold|run_drain|run_paced'
git show HEAD:bench/summarize.py | grep -n 'SRC_TX|CPU_US|BACKLOG'
grep -rn 'pending_records|backlog_records' ansible/ bench/ docs/ | head
bash scripts/check-repo.sh --only markdown  # PASS
python3 - <<'PY'  # арифметика measurements
print(276389/3.91, 74139*3.91, 75936/11.5, 104613/2.75, 82266/2.82)
PY
```

## Документация: что исправлено по сверке (docs consistency review)

> Источник: `docs/reviews/docs-fixes-applied.md`

- **Дата:** 2026-12-14, ветка `main` (HEAD на момент правок — `00523a8`).
- **Что сделано:** закрыты расхождения из
  [docs-consistency-review.md](docs-consistency-review.md): 4 блокера, 20 major
  и 7 minor. Правились только документы; код, `Makefile`, `compose.yaml` и
  роли не менялись (замечания к коду — в конце файла, для их владельцев).
- **Как проверено:** `bash scripts/check-repo.sh --only markdown` — PASS
  (63 файла, включая этот отчёт); все 32 относительные ссылки на файлы в
  `*.md` существуют (обход markdown-ссылок, кодовые блоки исключены). Живых
  прогонов не было: Docker/Ansible/AWS не запускались.

## Как читать статусы

- **fixed** — текст документа приведён к коду и проверен по файлам репозитория.
- **fixed (docs)** — документация исправлена, но остаётся код, который надо
  править владельцу (перечислен в конце).
- **wrong review** — замечание ревью не подтвердилось при проверке; вместо
  правки добавлено пояснение.

## Блокеры

| № | Статус | Что сделано |
|---|---|---|
| 1 | fixed | `99-local-source.cnf` и `99-local-replica.cnf` **уже в git** (исключения `!local/config/99-local-*.cnf` в `.gitignore`), поэтому «стенд не поднимается с нуля» снято: `docs/local-stand.md` (шапка и §8) говорит «состояние `main` на 2026-12-14, свежий клон поднимает режим `analytics`», а про `local/images/mariadb/duckdb-pair/` — что это артефакты оператора и в git их нет |
| 2 | fixed (docs) | «ProxySQL матчит digest» заменено на «правило 1 — `match_pattern`, PCRE по сырому тексту; нормализация — только `match_digest` и `digest_text`»: `local/README.md`, `docs/local-stand.md` (таблица симптомов и §5.3, включая заголовок), `ansible/roles/proxysql/README.md`. Комментарий в `ansible/roles/proxysql/defaults/main.yml:42-44` повторяет старую ошибку — это код |
| 3 | fixed | Одна версия и один API: `2.0.1-3;duckdb-api=10`. Доказательство из дерева движка (ветка `cdc-apply-speed`, HEAD `f32fc83` «chore: release 2.0.1-3 for plugin API 10»): `VERSIONS` = `2.0.1-3`, `duckdb_plugin_api.h` = `DUCKDB_PLUGIN_API_VERSION 10U`. Исправлены `local/README.md` (таблица версий и ожидаемый вывод `status.sh`), `docs/local-stand.md` §5.2 (убрано «число API не фиксируется»), `docs/CDC_APPLY_SPEED_AWS_PLAN.md` (API 8 — историческое), `docs/features-local-bench.md` §1.5 п. 6 |
| 4 | fixed | §5 `docs/bench-methodology.md` переписан: сначала таблица соответствия «буква → `bench/run_proxysql.sh` → ручная сборка ролью `bench`» (A: direct; B: proxy без правил; C: proxy + правило + поток отчётов; D: 8 запросов к DuckDB; E: те же запросы к InnoDB), затем семантика харнесса и формулы оверхеда под неё. Явно сказано, что в роли `bench` сценариев A–E нет |

## Major

| № | Статус | Что сделано |
|---|---|---|
| 5 | fixed (docs) | `bench/README.md` уже документировал оба набора имён (HEAD `b29d130`); добавлено в `docs/bench-methodology.md` §9: `pending_records` (2.0.1-2) и `backlog_records` (2.0.1-3) — одна метрика, харнесс выбирает по данным, `--check` печатает выбор. Роли по-прежнему используют старые имена — см. «Осталось» |
| 6 | fixed | `local/README.md`: строка `proxysql` — «16033 → 6033, 16032 → 6032», у source/replica — `127.0.0.1:13306/13307`. `docs/local-stand.md` §1.1: порты с `127.0.0.1`, абзац «порты без адреса слушают все интерфейсы» заменён на `${LOCAL_BIND_ADDR:-127.0.0.1}` (compose уже приведён к loopback) |
| 7 | fixed | Разделены два drain: `docs/bench-methodology.md` §3 получил врезку «это drain роли, а не харнесса», а пункт «В Docker стенд drain в текущем виде не проходит» заменён на «drain роли не проходит (systemctl/drop_caches), локальные drain/paced делает `bench/run_cdc_apply.sh` через `apply_hold` — так и получены числа». `docs/local-stand.md` §6 — то же |
| 8 | fixed | Та же врезка в §3 закрывает и это: копия datadir — свойство сценария роли, у харнесса другой механизм и ссылка на него |
| 9 | fixed | `docs/measurements-local.md` §1: «часть прогонов §3 шла на меньшей фикстуре — §4b»; `docs/local-stand.md` §6: локальный `local.yml` задаёт 100k, но прогоны в measurements сняты в том числе на `--table-size 1000000`, поэтому сверять `table_size_requested`/`table_size_measured` в `meta.json`; `docs/bench-methodology.md` §8 и `docs/features-local-bench.md` §2.2 — «8×1M (часть на меньшей)» |
| 10 | fixed | `docs/measurements-local.md` §2: абзац «строки не перемножаются» с арифметикой (276 389 / 3,91 = 70 688 против 74 139; 74 139 × 3,91 = 289 883) и причиной (`backlog_at_release` ≠ `Δapplied` за окно, см. §4b); в §4a-до — то же для calib-1..3. Пересчитать сами числа нельзя: артефактов `local/artifacts/` в дереве нет |
| 11 | fixed | §5 `docs/measurements-local.md` переписан: CDC §2 — один прогон на сценарий, но в §3 три прогона (CV 2,4/3,1/2,1 %) и в §4a десять (CV 8,6 %); порог один — `T = max(10 % × med(A), 2 × IQR)` из `features-local-bench.md` §3.3, «3–5 раз» отнесено к больному харнессу до починки |
| 12 | fixed | Из списка документов `README.md` убран `docs/gpu-analytica-bench.md` (файла нет); GPU-работа — в приватном `liqlos/duckdb-gpu-bench` |
| 13 | fixed | В `README.md` добавлена строка `bench/` и в список `docs/` — `branching-bench-plan.md`, `branching-results-local.md`, `pre-run-gate.md`, `demo-contract.md`. `bench/README.md` говорит про три набора (CDC, ProxySQL, `branching/`) и ссылается на `branching/README.md` |
| 14 | fixed | `README.md`: раздел «CI и локальные проверки» — `make check` = секреты + локальные линтеры + `tests/smoke.sh`; CI = права/shellcheck по `scripts/*.sh`, `check-secrets.sh`, `check-repo.sh`, офлайн-смоук, смоук харнесса и тесты статистики; отмечено, что наборы не совпадают и что `make lint-md` — заглушка без `scripts/check-md.py` (markdown линтует `check-repo.sh --only markdown`) |
| 15 | fixed | `README.md`: в таблице «Стенд» появилась строка `proxysql` (3.0.13, 16033/16032), у `client` убрано «и ProxySQL» (это отдельный сервис в compose); добавлен абзац про `LOCAL_BIND_ADDR` |
| 16 | fixed | `docs/local-stand.md`: убран абзац про «незакоммиченные изменения»; документ описывает `main` на 2026-12-14, цель `analytics-pair` и `.cnf` в git, а `duckdb-pair/` — артефакты оператора |
| 17 | fixed | `bench/README.md` «Что осталось»: CDC прогнан (live/drain/paced, числа в measurements §2), осталось повторить paced, снять 3–5 прогонов и пересобрать числа на AWS |
| 18 | fixed | `bench/README.md` про paced: `reader_max_tps` ставится **до** заливки, `pace_before_fill=1` в `meta.json`; объяснено, почему старый порядок давал 69k (это был drain), и что числа §2 сняты до правки |
| 19 | fixed | `docs/local-stand.md` §3.3: `have_ssl=YES` привязано к entrypoint (права `root:mysql`, cert 0644, key 0640) и помечено, что в Ansible-роли `common/tasks/tls.yml` ключ до сих пор `0600 root:root` (A2 из pre-bench-review — открыт) |
| 20 | fixed (docs) | `ansible/README.md`: убрано «в `--check` prompts пропускаются»; написано, что `vars_prompt` вычисляется и в check mode (проверено на ansible-core 2.20.5; при неинтерактивном stdin подставляется пустой default), поэтому секреты передаются `-e @ansible/secrets.yml`. Комментарий в `ansible/playbooks/_secrets.yml:9-10` ещё утверждает обратное — это код |
| 21 | wrong review | Проверено `ansible-playbook … local.yml --list-tags`: теги `common,mariadb,engine,cdc,bench` (плюс `tls`/`snapshot`/`verify`) стоят на задачах ролей, поэтому `--tags cdc` отрабатывает; отсутствуют теги только на плейях. Строку таблицы оставил, добавил абзац-пояснение и команду проверки |
| 22 | fixed | `docs/CDC_APPLY_SPEED_AWS_PLAN.md`: шапка-баннер — план от 2026-12-06, ветка ушла вперёд; `docs/cdc-speed-plan.md` и `docs/cdc-apply-speed-changes.md` — документы дерева движка (`~/fancy-duckdb-engine/docs/`), в этом репозитории их нет; «версия 2.0.2, API 8» помечено историческим |
| 23 | fixed | Матрица сведена: пакет из архива MariaDB — есть arm64 (локальный стенд проверен на macOS/arm64, `ansible/README.md`), релизный `.deb` движка из GitHub release — только amd64, пара `.so` — под архитектуру сборки (homelab через `--context`). Правки в `ansible/README.md` и `docs/local-stand.md` §6 |
| 24 | fixed | В `docs/reviews/2026-12-13-pre-bench-review.md` и `docs/reviews/bench-harness-review.md` добавлены баннеры «статус на 2026-12-14»: fixed (A1, L1, H1, Q1/Q3, оба набора имён счётчиков), open (A2, A11, M1–M3, числа measurements) |

## Minor

| № | Статус | Что сделано |
|---|---|---|
| 25 | fixed | `bench/README.md` на HEAD уже писал «индекс `k_1`»; проверено — в таблице запросов «лёгкая сортировка по `k` (индекс `k_1`) с LIMIT 20», слова «неиндексированный» нет |
| 26 | fixed | `docs/local-stand.md` §4.1 перечисляет фактический вывод `status.sh`: `state`, `source_connected`, `applied`, `received`, `pending_records` (на 2.0.1-3 — `<unset>`, там `backlog_records`), `apply_lag_seconds`, `error`, `duckdb_cdc_enabled`; добавлено «печатает, но не валидирует» |
| 27 | fixed | `docs/features-local-bench.md` §2.2: ссылка на 120k ведёт в `docs/infra-review.md:32`, остальные числа — в §8 methodology; битый указатель на `bench-methodology.md:347` убран |
| 28 | fixed | `docs/reviews/bench-harness-review.md`: `release-pair.json` как артефакт репозитория убран, вместо него — раздел «Какие версии должны совпадать» в `local/README.md` |
| 29 | fixed | `docs/branching-bench-plan.md`: вместо хэша `f4dc73a` — дата и `git log -1`; ссылка на measurements переформулирована («парный дизайн, минимум 5 пар, медиана разностей», плюс CV 8,6 % после починки) |
| 30 | fixed | `bench/README.md`: сеть `cdc-bench-net` (ключ в compose — `cdc-bench`) |
| 31 | fixed | `docs/features-local-bench.md`: ссылки на строки `bench/run_cdc_apply.sh:398-444` и др. заменены на имена функций (`run_drain`, `fill_backlog`, `run_paced`, `run_live`, `run_checks`, `record_status`) — они не ломаются при правках |

## Дополнительно (не из отчёта)

- `ansible/roles/proxysql/README.md` переписан по фактическому коду:
  `proxysql_threads` (4), `proxysql_max_connections` (4000),
  `proxysql_monitor_history` (600000), `proxysql_config_group` (`proxysql`,
  `0640`); `/etc/proxysql.cnf` читается только при пустом datadir, поэтому
  авторитетный путь — `apply.sql.j2` + проверка `runtime_global_variables`;
  `mysql-threads` не динамическая (рестарт в `apply.yml`), старт — в
  `configure.yml`; поправлено и утверждение про digest.
- `ansible/roles/bench/README.md`: добавлены `bench_drain_received_ratio`
  (0.99), `bench_drain_hold_ratio` (0.05), остальные `bench_drain_*` и
  `bench_paced_*`; `bench_table_size` исправлен на фактический дефолт
  `10000000`; drain описан на **дельте** `Duckdb_cdc_received`
  (`--target-records` — дельта, а не накопительный порог). То же
  синхронизировано в `docs/bench-methodology.md` §3 («где он врёт»).
- `ansible/README.md`: `teardown.yml` документирован полностью — удаляет
  `99-cdc-source.cnf`, `97-replica-base.cnf`, `z90-duckdb-cdc.cnf`,
  `99-duckdb-tuning.cnf`, `duckdb.cnf` и `50-duckdb.cnf`, `source-ca.pem`,
  каталог спула CDC; `98-duckdb.cnf` из списка убран (его никто не пишет).
- `bench/README.md` «Состав» дополнен новыми файлами (`toggle_series.sh`,
  `paired_ab.py`, `prerun_gate.sh`, `analyze_stages.py`, `branching/`).

## Осталось (код и другие владельцы)

1. `ansible/roles/proxysql/defaults/main.yml:42-44` — комментарий «ProxySQL
   матчит digest_text, пробелы после запятых убираются». Значение паттерна
   верное, объяснение — нет (правило 1 использует `match_pattern`).
2. `ansible/playbooks/_secrets.yml:9-10` — «Check mode skips prompts too».
   Проверено на ansible-core 2.20.5: prompts вычисляются и в `--check`.
3. `ansible/roles/common/tasks/tls.yml` — ключ `0600 root:root` (A2
   pre-bench-review): `mariadbd` под `mysql` его не прочитает, на AWS
   `have_ssl=YES` под вопросом. Документация это теперь оговаривает.
4. Имена счётчиков: роли (`live.yml`, `drain.yml`, `paced.yml`,
   `summarize.py`) ждут `pending_records`/`received`, а сборка 2.0.1-3
   отдаёт `backlog_records`/`src_transactions`. `bench/` понимает оба
   набора, `local/status.sh` — только `pending_records` (на 2.0.1-3 печатает
   `<unset>`, это описано в `local-stand.md` §4.1).
5. `Makefile` — цель `lint-md` вызывает отсутствующий `scripts/check-md.py`
   и молча печатает SKIP (в `README.md` это описано как заглушка).
6. `local/.gitignore` — каталог `local/images/mariadb/duckdb-pair/` не
   закрыт: `.so` и конфиг с паролем легко закоммитить.
7. Числа `docs/measurements-local.md` §2 и §4a-до не пересчитаны: сырых
   артефактов в дереве нет, а расхождение `backlog_at_release`/`Δapplied`
   задокументировано. После правок харнесса серию надо переснять.

## Раунд 2: local-стенд после `fix-local2`

Документация приведена к новому коду (коммит `local: readiness probes, atomic
secrets, project scoping and reset --full`):

- `local/README.md`: `--name`/`--force`/`--purge`/`--full` в блоке запуска;
  `COMPOSE_PROJECT_NAME` как идентичность стенда (контейнеры `<project>-*`,
  сеть `<project>-net`, тома `<project>_*`); `STAND_ROOT` и nonce-проверка
  `runtime/.stand-probe` для `--context` (bind-mount'ы разрешает демон, build
  context передаёт CLI); новые разделы «Два клона на одном демоне» и «reset:
  что сохраняется и что сбрасывается»; шаги `up.sh` переписаны под readiness,
  атомарный `.env` + `ALTER USER`, `secrets.yml` до гейта, переприменение
  runtime-SQL; `.dockerignore` описан без «в контексте только `images/`»;
  `down --purge` снимает оба тега (`-duckdb` и `-pair`); в Ansible-раздел
  добавлено, что инвентарь адресует дефолтные `cdc-bench-*` и что для
  `--name` нужен свой инвентарь.
- `docs/local-stand.md` §1.1: readiness-пробы (MariaDB `healthcheck.sh`,
  ProxySQL `proxysql-healthcheck.sh`, `depends_on: service_healthy`), тома
  `<project>_*`, имена для дефолтного и именованного проекта; §1.3: лок вне
  клона, атомарный `.env`, `ALTER USER`, `secrets.yml` до гейта, шаги 1–10;
  §1.4: `--context`/`STAND_ROOT`/`--name`/`--force`; §4.2: `secrets.yml`
  теперь пишется раньше гейта; §7: `reset` сохраняет `.env`/TLS, «с нуля» —
  только `--full`.
- `docs/features-local-bench.md` §5.5/приложение: сброс фикстуры
  `./local/reset.sh` (данные пересоздаются, `.env`/TLS сохраняются; полный
  сброс — `--full`).
- `bench/README.md`: `cdc-bench-*` — имена дефолтного проекта; для `--name`
  харнессу передаются `BENCH_*_CONTAINER`; это же учтено в описании лока.
- `ansible/README.md`: локальный инвентарь адресует дефолтные
  `cdc-bench-*`; для `--name` нужен свой инвентарь; после выкатки новых
  `local/images/*` образы надо пересобрать: проба MariaDB (`healthcheck.sh`)
  запекается в образ, а проба ProxySQL монтируется из `local/config/`.

Проверка та же: `bash scripts/check-repo.sh --only markdown` — PASS,
32/32 относительные ссылки существуют.

## Ревью финальных фиксов: `86b5bf5`, `56636f3`, `ecea325`, `c9c4e9a`

> Источник: `docs/reviews/final-fixes-review.md`

Предмет: последние четыре коммита `main` — `86b5bf5` («calibration: 10 A/A drain runs…», в нём же
закрытие R1–R13 из `docs/reviews/ansible-review.md`, правки `local/` и `bench/`, тесты
`from_terraform.py`), `56636f3` (ansible-блокеры + имена/лок/rule 90/фикстура в `bench/`),
`ecea325` (использование rule 90 в `run_proxysql.sh`, фолбэки `summarize.py` по данным, размер
фикстуры, тесты) и `c9c4e9a` (`--set NAME=VALUE`). Отчёт-источник задачи: задание lead,
2026-12-14. База для ссылок — `HEAD` = `c9c4e9a`.

Ревью независимое: код не правился, коммитов нет, живой стенд не поднимался. Всё, что можно
проверить без нагрузки, проверено прогоном локально (см. «Что проверено» в конце). В рабочем
дереве параллельно идёт чужая работа (untracked `ansible/roles/grafana/`), в объём она не входила.

## Вердикты по пунктам задания

| # | Вопрос | Вердикт | Severity |
|---|---|---|---|
| 1 | Ansible: собственные handlers `cdc_plugin`/`duckdb_engine`, двойной рестарт, определение `mariadb` | Механизм верен: при `mariadb` в плеe рестартит только она (проверено), fallback работает; но в `duckdb_engine` health-wait ссылается на чужую registered-переменную и падает при срабатывании. Если оба fallback-роли окажутся в одном плеe без `mariadb` — двойной рестарт (сегодня такого плея нет). | major (латентный) / minor |
| 2 | `site.yml` `capture_position` | **Blocker**: новый pre-task assert видит роль-дефолт `false` (role vars в pre_tasks не видны), поэтому дефолтный `site.yml` падает, хотя сам же плей ставит `cdc_plugin_capture_position: true`. | blocker |
| 3 | `from_terraform.py`: `yaml.safe_load` + fallback, кавычки, вложенные группы | Кавычки (`"source":`) теперь принимаются в обоих путях (проверено). Расхождение путей: с PyYAML вложенные группы отвергаются (ложный «missing»), без PyYAML fallback принимает хост, названный как группа (ложный PASS). На этой машине `python3` без PyYAML, то есть реально работает fallback; PyYAML-тесты скипаются и в CI/`make test` не подключены. | minor / nit |
| 4 | Teardown asserts | Оба assert теперь выполнимы одним значением; но `teardown_confirm=REMOVE_DATA` без `teardown_remove_data=true` молча ничего не удаляет, а сам флаг удаляет только CDC-спул (не данные). | nit |
| 5 | `drain_node.py`: swap datadir | Для исключений Python swap корректен (restore проверен прогоном), но SIGTERM/SIGKILL не обрабатывается — docstring обещает restore по SIGTERM, чего нет; restore оставляет сервис остановленным и `z95-drain.cnf`; `os.rename` ломается, если `/var/lib/mysql` — точка монтирования. | minor / nit |
| 6 | `paced.yml` `always` | Для ошибок задач `always` работает; при Ctrl-C (SIGINT) — **нет** (проверено), а сброса в начале плея нет: `apply_hold=ON` остаётся, следующий эксперимент (и `drain.yml` с ожиданием `pending==0`) ломается. | major |
| 7 | `bench --set`: парсинг, восстановление, meta, `--keep-hold` | Парсинг и применение/восстановление работают; **в `meta.json` ничего не пишется**, хотя `--help`, commit message и `docs/features-local-bench.md` это обещают. С `--keep-hold` восстановление молча отключается. Применяется после `preflight` (ошибка в имени «трогает» стенд раньше времени). | major / minor |
| 8 | Lock ownership (token) | Токен/EPERM/start-time/endpoint работают (smoke PASS), но остаются дыры: release сносит чужой лок, если owner-файл нечитаем/исчез; takeover не атомарен в заявленном смысле (стресс: 1 двойной захват на 300 попыток); текущий docker-context не учитывается в имени лока. | minor / nit |
| 9 | rule 90 | Закрыто корректно: `--check` FAIL при active, preflight снимает остаток до нагрузки, C отказывается стартовать, D проверяет, что правило снято; снимок правил переживает `--force-label`. | — (мелкие nit) |
| 10 | `summarize` fallback | Закрыто корректно: выбор по данным, предупреждения с именами колонок, partial-прогоны в excluded с причиной; тесты на новых фикстурах PASS. | — (nit) |
| 11 | `local/.dockerignore` | Ничего нужного не выкинуто: оба Dockerfile `COPY` только из `images/` (проверено), `runtime/`, `.env`, ключи исключены. Утверждение README «в контексте только `images/`» неверно — `config/`, `*.sh`, `compose.yaml` всё равно уезжают. | nit |
| 12 | `local/reset.sh --context` | Работает: контекст уходит и в `down.sh`, и в `up.sh` (проверено подстановкой заглушек). Но `--context=NAME` понимают не все скрипты (см. nit). | — / nit |
| 13 | Порты `127.0.0.1` | Корректно: публикуются на loopback, `LOCAL_BIND_ADDR` переопределяет; на стенде это ничего не ломает (ansible/bench ходят `docker exec`/docker-сетью). Footer `up.sh` всё равно печатает `127.0.0.1` — косметика. | nit |
| 14 | Идемпотентность `up.sh` | В основном да, но есть дыра: после `compose restart proxysql` (пересоздан бэкенд) runtime SQL **не** применяется, хотя комментарий/README говорят, что он нужен именно после рестарта. | minor |
| 15 | Инвентарь: `client` под `local` | На `HEAD` корректно: `ansible-inventory --graph` = `@all → @local → {source, replica, client}`, переменные клиента на месте (`ansible_connection=community.docker.docker`, `cdc_node_role=client`, `mariadb_mode=none`, `bench_use_proxysql=false`); проверено и прогоном плея на копии дерева. Но коммит `86b5bf5` сам был сломан (host `client` без группы) — починен в `56636f3`. | — / nit (история) |

---

## 1. Ansible: handlers и `site.yml`

### 1.1. `site.yml`: pre-task assert не видит role vars — дефолтный прогон падает

**Severity: blocker.** `ansible/playbooks/site.yml:57-85`, `ansible/roles/cdc_plugin/defaults/main.yml:36-38`.

Плей «Initial snapshot and CDC catch-up» в `pre_tasks` проверяет `cdc_plugin_capture_position`
(строка 68), а сам в `roles:` ставит `cdc_plugin_capture_position: true` (строка 83). Роль-параметры
(`roles: - role: X vars:`) в `pre_tasks` и в задачах плея **не видны** — видны только role defaults,
то есть `false` из `defaults/main.yml:38`. Поэтому выражение

```
(... cdc_plugin_source_file ... и ... position ...) or cdc_plugin_capture_position | default(false) | bool
```

всегда `false` на чистом стенде, и `site.yml` с дефолтным `site_prepare_data: true`
(`ansible/group_vars/all.yml:167`) падает в самом начале снапшот-плея.

Доказательство (playbook с реальными defaults роли и реальным выражением; роль-заглушка с
`defaults` из `cdc_plugin`, `vars: cdc_plugin_capture_position: true`):

```
ansible-playbook ... play3.yml            # как в коммите
fatal: [localhost]: FAILED! => {"assertion": "...", "evaluated_to": false,
  "msg": "site.yml takes the initial snapshot ..."}

ansible-playbook ... play3.yml -e cdc_plugin_capture_position=true   # обход -- проходит
ansible-playbook ... play4.yml            # capture_position в vars плея -- проходит
```

Контрольные прогоны, объясняющие причину: в `pre_tasks` `probe_var` (role default) = `default_value`,
а `rp`/`probe_flag` (role vars) = `UNDEF`/`False`; то есть роль-дефолт виден, роль-параметр — нет.

Оговорка для честности: и до `86b5bf5` этот плей на чистом стенде падал — внутри роли на assert в
`cdc_plugin/tasks/snapshot.yml:12-21`, потому что `capture_position` был `false`. То есть регрессии
от рабочего состояния нет, но и заявленный фикс не достигает цели: добавленный `capture_position: true`
не виден проверке, которая должна была «упасть один раз и понятно».

Следствия: (а) заявленный фикс R2 («site.yml спрашивает позицию, как local.yml») не работает;
(б) `fail_msg` предлагает передать `-e cdc_plugin_capture_position=true` — ровно то, что роль уже
ставит, то есть подсказка вводит в заблуждение; (в) `local.yml` не затронут — там нет pre-task, а
роль-параметр `cdc_plugin_capture_position: true` виден самой роли (`ansible/playbooks/local.yml:99-106`).

**Фикс:** продублировать значение на уровне плея (`vars:` плея видны `pre_tasks`), например

```yaml
- name: Initial snapshot and CDC catch-up
  hosts: replica
  vars:
    cdc_plugin_capture_position: true
```

или ослабить assert до `cdc_plugin_capture_position | default(true) | bool` (плей и так только что
включил захват). Первый вариант проверен прогоном и предпочтительнее: значение одно и то же для
pre-task и роли.

### 1.2. `duckdb_engine`: health-wait handler ссылается на чужую переменную

**Severity: minor (латентный, при срабатывании — падение плея).**
`ansible/roles/duckdb_engine/handlers/main.yml:48-54`.

Handler регистрирует `duckdb_engine_container_state` (строка 51), а `until` читает
`cdc_plugin_container_state` (строки 53-54) — copy-paste из `cdc_plugin`. Ansible падает не на
«условие ложно», а на «переменная не определена»:

```
[ERROR]: Task failed: Error while evaluating conditional:
  'cdc_plugin_container_state' is undefined
```

(проверено probe-плеем с `until` на неопределённую переменную). Сработает это только в
container-режиме без роли `mariadb` в плеe. Сегодня такого плея нет: `engine.yml:11-17` и
`cdc.yml:25-31` содержат `mariadb`, поэтому fallback `duckdb_engine` не запускается вовсе — код
мёртвый и одновременно сломанный. Комментарий в шапке (`:5-8`) утверждает обратное («in engine.yml/
cdc.yml … the mariadb role is not in those plays») — это неверно; fallback реально нужен только
`cdc_plugin` (снапшот-плеи `site.yml`/`local.yml`).

**Фикс:** `until: duckdb_engine_container_state...`; переименовать два контейнерных handler'а
(«for the CDC plugin» → «for the DuckDB engine»); поправить комментарий.

### 1.3. Двойной рестарт, если обе роли в одном плеe без `mariadb`

**Severity: nit (латентный).** `ansible/roles/cdc_plugin/handlers/main.yml:24-58`,
`ansible/roles/duckdb_engine/handlers/main.yml:26-63`.

Оба fallback-набора слушают `mariadb restart` и оба включаются при `'mariadb' not in
ansible_play_role_names`. Проверено probe-плеем: роли engine+cdc без mariadb → оба handler'а
выполнились (два рестарта); с ролью, буквально названной `mariadb`, — только её handler (один
рестарт). Сегодня ни один плей репозитория не содержит duckdb_engine и cdc_plugin без mariadb:
`site.yml:28-44` и `cdc.yml:22-31` содержат mariadb, поэтому заявление в комментариях
(«no such play exists») верно, но держится на честном слове — первый же новый плей (например,
«только cdc+engine на local») даст двойной рестарт.

**Фикс:** оставить владельцем рестарта одну роль (например, `cdc_plugin` fallback включать только
если `'duckdb_engine' not in ansible_play_role_names`), либо вынести fallback в отдельную роль
«mariadb-restart» и подключать её один раз; как минимум — тест/линт на такие плеи.

### 1.4. Что проверено и работает

* При `mariadb` в плеe собственные handler'ы ролей действительно пропускаются (`ansible_play_role_names`
  содержит `mariadb`), сервер рестартится один раз — проверено probe-плеем.
* `cdc_plugin` handler'ы используют правильную переменную и в service-, и в container-ветке;
  `mariadb_manage_service`/`mariadb_container_name` берутся с `default(...)`, так что снапшот-плей
  без роли mariadb работает и на AWS (service), и на локальном стенде (container).
* `cdc_plugin_manage_switch` в `site.yml:44`/`local.yml:76` и `when` в `tasks/main.yml:19-21`
  корректно отключают `SET GLOBAL duckdb_cdc_enabled` при провижининге; `enable.yml` по-прежнему
  единственное место, которое трогает runtime-переключатель (и только в снапшот-плее).

---

## 2. `from_terraform.py`: кавычки, вложенные группы, fallback

**Severity: minor (вложенные группы / расхождение путей), nit (остальное).**
`ansible/inventory/from_terraform.py:198-237`.

Заявленное — работает: `yaml.safe_load` принимает `yamlencode` с кавычками, текстовый fallback
тоже (`^\s+(?:"|')?group(?:"|')?:[ \t]*$`), unit-тесты это закрепляют. Прогон на реальных
данных (12 тестов, 2 скипнуты) — OK.

Но путь с PyYAML и fallback расходятся:

```
### system python3 (PyYAML: False)
quoted flat              -> parsed: False missing: ['replica', 'client']
hosts named like groups  -> parsed: False missing: []            <-- ложный PASS (fallback)
nested groups            -> parsed: False missing: []            <-- fallback принимает
### ansible venv python (PyYAML: True)
quoted flat              -> parsed: True  missing: ['replica', 'client']
hosts named like groups  -> parsed: True  missing: ['replica', 'client']
nested groups            -> parsed: True  missing: ['source','replica','client']  <-- ложный FAIL
```

То есть: (а) `groups_in()` смотрит только `all.children`, поэтому валидный инвентарь с группами,
вложенными на уровень глубже (например, `all.children.aws.children.source`), отвергается — это
ложный отказ, причём текстовый fallback тот же вход принимает; (б) без PyYAML хост, названный как
группа, удовлетворяет текстовой проверке. Для текущей формы terraform-выхода (`terraform/envs/*/outputs.tf:23-46`:
хосты — ключи `module.cluster.nodes`, группы — роли) (б) замаскировано: хост `client` существует
только если роль client есть, то есть группа тоже есть. Но (а) — реальная хрупкость: проверка
стала строже, чем сам Ansible.

**Фикс:** искать группы рекурсивно по разобранному дереву (обход `children` на любую глубину) и
использовать результат разбора как единственный источник истины; fallback оставить только для
нечитаемого YAML.

Дополнительно:
* **nit:** на этой машине `python3` (`/opt/homebrew`) без PyYAML, поэтому «авторитетная»
  проверка не работает, а два PyYAML-теста скипаются. `ansible/README.md:162` предлагает ручной
  `python3 -B -m unittest discover …`; в `make test`/CI эти тесты не подключены (`tests/smoke.sh`
  гоняет только tf/ansible/yaml/compose/secrets, `.github/workflows/ci.yml` — secrets/repo checks).
  Стоит добавить discover в CI и отдельный шаг с PyYAML.
* **nit:** сообщение об ошибке (`main`:261-264) говорит «the output did not parse as an inventory»,
  даже если YAML разобрался, но не в `all.children`; итоговая строка `main`:313
  (`value.get('hosts', {})`) упадёт, если значение группы — не mapping.

---

## 3. Teardown asserts

**Severity: nit.** `ansible/playbooks/teardown.yml:19-37, 61-65`.

Главный баг R5 закрыт: `-e teardown_confirm=REMOVE_DATA -e teardown_remove_data=true` проходит оба
assert'а, `-e teardown_confirm=yes` проходит первый и не требует второго. Замечания:

1. `teardown_confirm=REMOVE_DATA` **без** `teardown_remove_data=true`: первый assert доволен
   (строка 22), второй пропускается (`when` строка 37) — teardown останавливает сервисы и убирает
   конфиги, но ничего не удаляет. Человек, набравший `REMOVE_DATA`, ожидает удаления.
2. Единственный потребитель `teardown_remove_data` — удаление CDC-спула (строки 61-65);
   `/var/lib/mysql`, пользователи и фикстура остаются. Текст `fail_msg` (24-26) «delete the data
   as well» это завышает.

**Фикс:** либо `set_fact: teardown_remove_data: "{{ teardown_confirm == 'REMOVE_DATA' }}"` в
первом плеe (тогда REMOVE_DATA подразумевает флаг), либо отдельный assert/варнинг на «REMOVE_DATA
без remove_data»; в сообщении писать «remove the CDC spool».

---

## 4. `drain_node.py`: swap datadir

**Severity: minor (надёжность при сбоях), nit (остальное).**
`ansible/roles/bench/files/drain_node.py:7-13, 87-150, 252-262`.

Что проверено прогоном (импорт модуля, синтетические datadir/snapshot в `/tmp`, без MariaDB):

```
== case 1: normal swap, backup dropped      datadir=[new.ibd], backup/staging gone
== case 2: failure after install -> restore  datadir=[old.ibd], backup gone
== case 3: died between the two renames      datadir restored from backup, staging ready
== case 4: copy fails (ENOSPC)               datadir intact, staging half-tree left
== signal handlers present: False
```

То есть заявленный R11 для **исключений** работает: старый datadir восстанавливается, staging
убирается следующим запуском, проверка свободного места считает пиковое потребление правильно
(staging копируется рядом, переименования места не требуют). Дыры:

1. **SIGTERM/SIGKILL не обрабатывается.** В файле нет `signal`/`try/finally` вокруг сигналов;
   `except Exception` ловит только исключения Python. Docstring (`:7-13`) обещает «SIGTERM from
   the Ansible timeout -- restores the previous datadir» — это неверно. Если процесс убьют между
   `os.rename(datadir, backup)` (`:128`) и `os.rename(staging, datadir)` (`:132`), datadir исчезнет.
   Восстановление из `stage_datadir` (`:100-104`) выполнится только при следующем вызове
   `drain_node.py`, а `drain.yml:18-29` сначала опрашивает реплику (pending==0) и упадёт раньше —
   то есть автоматического recovery нет, нужен ручной запуск/скрипт.
2. **Restore оставляет сервис остановленным и `z95-drain.cnf` на месте** (`:252-262`: stop, restore,
   `return 1`, start нет). На AWS это чинит `always` в `drain.yml:182-216`, но только пока жив
   контроллер и `mariadb_manage_service=true`; при Ctrl-C остаётся остановленная реплика с
   apply-hold в конфиге (та же болезнь, что в п. 5).
3. **Точка монтирования.** `os.rename` для `/var/lib/mysql` не сработает, если это отдельный EBS,
   смонтированный в datadir (`EBUSY`). Terraform модуль тома создаёт
   (`terraform/modules/bench-cluster/main.tf:115`), роли их не монтируют — сегодня предпосылка
   выполняется, но её стоит задокументировать или предусмотреть fallback (copy staging→datadir
   после переименования backup).
4. **nit:** `stage_datadir` (`:100-103`) удаляет оставшийся backup, если datadir существует. Если
   прошлый запуск умер сразу после установки staging, «новый» datadir может быть нерабочим, а
   последняя хорошая копия будет удалена. Лучше сохранять backup до подтверждённого старта
   (он и так удаляется после `wait_service`, но остаток от *прошлого* запуска — нет).

---

## 5. `paced.yml`: `always`

**Severity: major.** `ansible/roles/bench/tasks/paced.yml:234-271`.

Комментарий (строки 234-237) обещает снятие hold/pacing после «failed or interrupted run
(sampler timeout, a sysbench error, Ctrl-C)». Для ошибки задачи `always` действительно
выполняется, а для Ctrl-C — нет. Проверено на ansible-core 2.20.5:

```
TASK [long pause] *** Pausing for 30 seconds
[ERROR]: User interrupted execution
# always не выполнился (маркера ALWAYS RAN в логе нет)
```

Последствия: после Ctrl-C на реплике остаются `duckdb_cdc_apply_hold=ON` (и, возможно,
`duckdb_cdc_reader_max_tps=<paced>`) из `paced.yml:29-36`. У плея **нет** сброса в начале:
весь `apply_hold` в роли — только в block/always (`paced.yml:21-36, 132-147, 181-196, 238-271`),
в `main.yml` нет pre-task'а. Следующий paced/live замер идёт на замороженном apply, а
`drain.yml:18-29` вообще не дождётся `pending==0` — упадёт на первом же ожидании.

**Фикс:** добавить в начало paced-плея (и `drain.yml`) идемпотентный сброс до `block:`

```yaml
- name: Reset the CDC hold before the experiment
  ansible.mysql.mysql_variables: {variable: "{{ item.name }}", value: "{{ item.value }}", mode: global, ...}
  loop:
    - {name: duckdb_cdc_apply_hold, value: "OFF"}
    - {name: duckdb_cdc_reader_max_tps, value: "0"}
```

`always` оставить как быстрый путь. Это же чинит и следующую проблему: «предыдущий прогон
оставил hold». Ещё nit: `always` восстанавливает жёстко `OFF`/`0`, а не значения, которые были
до эксперимента (они не снимаются), — если оператор держал hold осознанно, он будет снят.

---

## 6. `bench`: `--set`

### 6.1. `--set` не пишется в `meta.json`

**Severity: major.** `bench/run_cdc_apply.sh:96-98, 641-649, 675-691`;
`docs/features-local-bench.md:553`.

Обещания: `--help` («recorded in meta.json»), commit message c9c4e9a («writes set_overrides to
meta.json») и `docs/features-local-bench.md:553` («факт пишется в meta.json как `set_overrides`»).
Кода нет: `BENCH_SET_OVERRIDES` только собирается и экспортируется (строки 679-690), ни одного
`bench_meta_set` с ним нет; `tools/write_meta.py` конвертирует только `meta.env`. Проверка:

```
grep -rn 'BENCH_SET_OVERRIDES' bench/   # только определение/append/export в run_cdc_apply.sh
grep -rn 'set_overrides' bench/        # пусто
```

То есть по артефакту нельзя понять, что прогон шёл с тогглом — ровно то, ради чего это писалось.
Сама `docs/features-local-bench.md:574` при этом числит «переключатель должен попадать в meta.env
и паспорт автоматически» как TODO — документ противоречит сам себе.

**Фикс:** в `run_one` рядом с `cdc_backlog_var` (`run_cdc_apply.sh:600-601`) добавить

```bash
if [ -n "${BENCH_SET_OVERRIDES:-}" ]; then bench_meta_set set_overrides "$BENCH_SET_OVERRIDES"; fi
```

(export тогда не нужен, переменная и так видна в подоболочке).

### 6.2. `--keep-hold` молча отключает восстановление `--set`

**Severity: minor.** `bench/run_cdc_apply.sh:641-649, 99`.

`bench_restore_set_overrides` выходит без работы при `BENCH_KEEP_HOLD=1`. `--set` обещает
«the previous value is restored on exit», но с `--keep-hold` стенд остаётся с тогглом, и нигде
это не записано (см. 6.1). `--keep-hold` вообще не описан в `bench/README.md`, сочетание — тем
более.

**Фикс:** не связывать `--set` с `--keep-hold` (флаг про hold/pacing), или как минимум писать
`set_overrides` и `set_overrides_kept=1` в meta и предупреждать в логе.

### 6.3. `--set` применяется после `preflight`

**Severity: minor.** `bench/run_cdc_apply.sh:673-691`.

`preflight` (строка 673) успевает сделать `ensure_source_fixture` (может выполнить
`sysbench prepare/cleanup`!), `bench_measure_source_fixture`, проверки CDC, и только потом
разбирается `--set` (678-691). Опечатка в имени/значении обнаруживается после того, как стенд уже
потрогали. Валидация дешёвая: `bench_cdc_set` проверяет префикс `duckdb_cdc_` и charset значения —
её можно вызвать до preflight (применение оставить после).

Ещё nit: `--set NAME=` (пустое значение) отбивается как «suspicious value», а имя, у которого
значение пустое, — как «does not expose». Сообщения стоит уточнить.

---

## 7. Lock

### 7.1. `bench_lock_release` всё ещё может снести чужой лок

**Severity: minor.** `bench/lib/common.sh:557-583`.

Защита по PID+токену работает (smoke: «a forced-over lock survives the old owner release»), но
если owner-файл **нечитаем** (`[ -r "$owner" ]` ложно: другой пользователь, umask 077, NFS),
код уходит в `else` и удаляет каталог (`:577-580`) — это тот же баг 1.1 из прошлого ревью, теперь
только для нечитаемого файла. То же — если owner-файла нет вовсе: окно между `mkdir` (`:521`) и
`bench_lock_write_owner` (`:546`) у нового владельца, в которое старый процесс на release удалит
его каталог. Окно микроскопическое, но обе ситуации реальны.

**Фикс:** запоминать inode/ctime каталога при захвате и удалять только при совпадении; при
нечитаемом owner-файле — не удалять, а предупреждать (лучше оставить лок, чем снести чужой).

### 7.2. Захват не атомарен в заявленном смысле

**Severity: minor.** `common.sh:489-500`; README (`bench/README.md:104-105`) утверждает, что два
одновременных `--force` «не могут оба стать владельцами».

`bench_lock_take_over` делает `mv dir stale.$$` + `mkdir dir`. Гонка: A сделал `mv` и `mkdir`;
B в этот момент делает `mv` — и уносит **свежий** каталог A, после чего создаёт свой; оба считают
себя владельцами. Стресс-прогон (300 итераций, два одновременных захвата мёртвого лока):

```
both=1 once=299 neither=0
[not releasing ...: it belongs to another run now (owner pid ...); this run lost the lock to --force]
```

То есть 1 из 300 раз оба процесса «взяли» лок (редко, но последствие — два параллельных прогона по
одному стенду). Плюс сообщение выше показывает, что owner-файл одного перезаписан другим.

**Фикс:** самый простой и переносимый — после `bench_lock_write_owner` подождать ~0.1 с и
перечитать owner; если там не наши PID+токен — выйти 75. Надёжнее — сериализовать захват
`python3 -c 'fcntl.flock(...)'` на файле в `BENCH_LOCK_DIR` (python3 и так требуется).

### 7.3. Имя лока не учитывает текущий docker context

**Severity: nit.** `common.sh:344-364`.

`bench_docker_endpoint` берёт endpoint из `BENCH_DOCKER_CONTEXT`/`DOCKER_HOST`, иначе —
`unix:///var/run/docker.sock`. Но если пользователь сделал `docker context use homelab` и не
передал `--context`/`DOCKER_HOST`, CLI пойдёт в homelab, а имя лока будет как у локального сокета —
два способа адресовать один демон дадут разные лока (остаток бага 1.2). **Фикс:** при пустых
`BENCH_DOCKER_CONTEXT`/`DOCKER_HOST` читать `docker context show`/`inspect`, либо явно требовать
`--context`/`DOCKER_HOST` и проверять это.

### 7.4. Что проверено и работает

`bash bench/tests/smoke.sh` — PASS: второй прогон 75 до контейнеров, перехват мёртвого лока,
токен на release, EPERM жив, переиспользованный PID мёртв, один демон через `--context` и
`DOCKER_HOST` = один лок, разные endpoint'ы = разные лока, `.gate`/`.stale.*` не остаются.
`BENCH_LOCK_DIR` по-прежнему на контроллере — ограничение задокументировано в README.

---

## 8. Rule 90

**Severity: — (закрыто корректно).** `bench/lib/common.sh:1249-1298`, `bench/run_proxysql.sh:237-437,
523-641, 751-790`.

Проверено статически и smoke-тестом:

* `--check` (`run_proxysql.sh:318-327`) показывает FAIL при активном rule 90 и PASS для inactive/absent;
  три состояния классифицируются (`bench_proxy_rule90_state`, тест в smoke PASS);
* `preflight` (`:782-789`) для сценариев b/c/d (и `E_VIA_PROXY`) снимает остаток **до** любой
  нагрузки и пишет `proxy_rule90_leftover` в meta (`:684-690`), а если снять не удалось — `bench_die`;
* сценарий C (`:531-547`) отказывается стартовать при активном rule 90;
* сценарий D после снятия правила проверяет состояние (`:620-626`) и делает прогон partial, если
  правило осталось;
* снимок правил (`proxy_snapshot_rules`, `:335-347`) кладётся ещё и в
  `local/artifacts/bench-state/proxy-rules/` (`common.sh:1272-1289`), путь — в meta;
  восстановление пишет `proxy_rules_restored` (`:352-380`), неудача — partial;
* порядок в `cleanup` правильный: `proxy_restore_rules` (строка 740) **до** `bench_meta_flush`
  (744), поэтому поле реально попадает в `meta.json`.

nit: проверяется только `runtime_mysql_query_rules`; правило 90, сохранённое на диск
(`SAVE ... TO DISK`), после рестарта вернётся и будет снято уже следующим preflight — приемлемо.
`bench_proxy_rules_restore` восстанавливает только колонку `active`, а не добавленные/удалённые
правила (pre-existing).

---

## 9. `summarize.py`: фолбэки по данным, rollup

**Severity: — (закрыто корректно), nit.** `bench/summarize.py:343-420, 465-500, 948-1065`.

* `choose_metric_column` выбирает первого кандидата, у которого есть числовые значения
  (`numeric_count > 0`), и пишет warning с именами обеих колонок; пустая предпочтительная уступает
  заполненной альтернативе, полностью пустая — пропускается с предупреждением. Проверено новыми
  фикстурами `--empty-preferred`/`--empty-backlog` (smoke PASS: `backlog_records`, `source_per_s`
  берутся из fallback с warning; при отсутствии данных метрика исчезает с warning).
* Появились per-window предупреждения («metric has no computable value in this window»), чтобы
  метрика не пропадала из таблицы молча.
* Rollup: partial-прогоны остаются в `excluded` с причиной из `partial_reasons`, в `summary.md` —
  предупреждение и причина у каждого исключённого; `summary.json` несёт `reason`. Smoke PASS.

nit: формулировка «the stage counters are empty» появляется и когда пуста только часть
stage-колонок (`summarize.py:633-635`).

---

## 10. Размер фикстуры (побочный эффект правок)

**Severity: minor.** `bench/lib/common.sh:1005-1041`, `bench/run_cdc_apply.sh:602`,
`bench/README.md:58-65, 129-134`.

`short` (фикстура меньше `--table-size`) — `bench_die` (правильно). `long` (больше) —
`bench_partial` → код 3 и прогон **исключается из rollup**. При этом дефолт харнесса
`TABLE_SIZE=100000` (`run_cdc_apply.sh:34`) не совпадает с фикстурой AWS-роли 10 000 000
(`ansible/group_vars/all.yml:143`), поэтому дефолтный прогон харнесса по AWS-стенду даст только
partial-прогоны, а rollup по метке скажет «Успешных прогонов нет» — хотя числа валидны для
subset-workload. Это ловушка: «long» — не дефект измерения, а другой workload.

**Фикс:** для «long» писать `fixture_consistent=0` + warning и оставлять `status=ok` (или включать
partial в медианы с пометкой — прошлое ревью, 3.3), и/или согласовать дефолт харнесса с
`bench_table_size` стенда и падать с подсказкой до нагрузки.

---

## 11. `local/`

### 11.1. `up.sh`: ProxySQL рестартится, а runtime SQL не применяется

**Severity: minor.** `local/up.sh:358-374, 399-417`; `local/README.md:319-322`.

Комментарий (`:358-360`) и README (`:321-322`) говорят, что runtime SQL нужен, «иначе ProxySQL
после рестарта может оставить старое правило из `/var/lib/proxysql`». Код: при пересоздании
бэкенда делается `compose restart proxysql` (`:372`), но `docker restart` **сохраняет container
ID**, а условие применения — `PROXY_SHA == applied && PROXY_ID == applied` (`:409`). Поэтому сразу
после рестарта печатается «unchanged, not reapplied» — ровно в том случае, ради которого SQL
предусмотрен. На практике смонтированный `proxysql.cnf` содержит servers/users/rules, и рестарт
обычно всё восстанавливает; но полуприменённый прошлый запуск или старый `proxysql.db` теперь
переживёт рестарт.

**Фикс:** после рестарта инвалидировать состояние (`PROXY_APPLIED_SHA=''`/записать `restarted`),
либо применять SQL сразу после каждого рестарта.

### 11.2. `reset.sh --context` — работает

Проверено подстановкой заглушек `down.sh`/`up.sh` в копии `local/`:

```
reset.sh --context homelab --pair
  DOWN --volumes --context homelab
  UP --context homelab --pair
reset.sh --context=homelab --no-build --reset-stats
  DOWN --volumes --context homelab
  UP --context homelab --no-build --reset-stats
reset.sh --context            -> '--context needs a name', rc=2
```

Тома и старт идут на одном демоне — заявленное закрыто.

### 11.3. `.dockerignore` — безопасен, но README завышает

**Severity: nit.** `local/.dockerignore:1-33`; `local/README.md:99`.

Оба Dockerfile'а `COPY` только из `images/` (`local/images/mariadb/Dockerfile:43,73-76`,
`local/images/client/Dockerfile` — без COPY), поэтому исключение `runtime/`, `artifacts/`, `.env`,
ключей, `*.md` ничего не ломает (проверено по содержимому Dockerfile'ов). Но фраза «оставляет в
контексте только то, что нужно Dockerfile'ам (`images/`)» неверна: `config/`, `*.sh`, `compose.yaml`,
`images/client` в контекст всё равно попадают. Если нужен именно «только images/» — `*` + `!images/`.

### 11.4. Порты `127.0.0.1`

**Severity: nit.** `local/compose.yaml:23-27, 51-53, 80-85`.

Публикация на loopback корректна и ничего не ломает: ansible ходит `community.docker.docker`,
bench — `docker exec`/docker-сеть, `up.sh`/`status.sh`/`check-routing.sh` — `compose exec`. На
удалённом `--context` порты теперь не видны с контроллера — это ожидаемое следствие и описано
(`LOCAL_BIND_ADDR`). nit: `up.sh:519-521` всё равно печатает `127.0.0.1:13306/13307/16033`, даже
если `LOCAL_BIND_ADDR=0.0.0.0`.

### 11.5. `run_queries.sh`: каталог метки создаётся раньше `.env`/стенда

**Severity: minor.** `bench/run_queries.sh:184-200`.

После переноса лока вверх каталог метки, `meta.env` и `events.jsonl` создаются (184-189) **до**
`bench_load_env` (191-195). `bench_load_env` падает, если `local/.env` нет/нечитаем или пуст
обязательный пароль, — а каталог метки уже непуст, и повторный запуск с тем же `--label` будет
отказан (`bench_prepare_base_dir`) без `--force-label`. До правки `.env` читался раньше каталога.
То же для упавшей `bench_require_stand` (196-200), но это уже осознанный компромисс «метка — до
стенда»; случай с `.env` — нет.

**Фикс:** до создания каталога проверить `[ -r "$BENCH_ENV_FILE" ]` (не сорся), либо удалять
пустой каталог в cleanup, если ни один прогон не начался.

---

## 12. Инвентарь: `client` под `local`

**Severity: — (на HEAD корректно); nit (история).** `ansible/inventories/local/hosts.yml:31-40`,
`ansible/inventories/local/host_vars/client.yml`.

Проверено `ansible-inventory` на реальном инвентаре:

```
@all: |--@ungrouped: |--@local: |--@source: source |--@replica: replica |--@client: client |--localhost
(warnings: Found both group and host with same name: source/replica/client)
--host client: ansible_host=cdc-bench-client, private_ip=client, bench_source_host=source,
  bench_replica_host=replica, cdc_node_role=client, mariadb_mode=none, bench_use_proxysql=false,
  ansible_connection=community.docker.docker, ansible_become=false
```

То есть группа `client` не потеряла переменные: host-vars из `hosts.yml` (ansible_host/private_ip/
bench_source_host/bench_replica_host) на месте, `group_vars/client.yml` даёт `cdc_node_role`/
`mariadb_mode`/`bench_use_proxysql: true`, `host_vars/client.yml` переопределяет флаг в `false`,
`group_vars/local.yml` даёт docker-connection. Дополнительно прогнал плей `hosts: client` на копии
`ansible/` (чтобы не писать в репозиторий): `bench_use_proxysql=False ansible_connection=
community.docker.docker cdc_node_role=client mariadb_mode=none` — то есть и в play-time group_vars
подхватываются (Ansible ищет `group_vars` рядом с каталогом плейбука), и клиентские плеи пойдут в
контейнер, а не по ssh.

Историческая nit: в `86b5bf5` `client` был **хостом** группы `local` (без группы `client`),
поэтому `hosts: client` в `site.yml`/`bench.yml` не находил хостов; `56636f3` это починил, но
commit message `86b5bf5` («the client group sits under local again») описывает уже исправленное
состояние. Плюс каждый запуск Ansible печатает предупреждения про group/host с одинаковыми
именами — работает, но хрупко; переименование хостов (`src`/`rep`/`cli`) убрало бы и warning, и
особый приоритет group_vars над host vars из `hosts.yml`.

---

## 13. Прочие несоответствия документации коду (nit)

* `ansible/roles/bench/defaults/main.yml:37`: «the stand turns `bench_use_proxysql` off in
  `group_vars/local.yml`» — на самом деле в `ansible/inventories/local/host_vars/client.yml`
  (в `group_vars/local.yml` такого ключа нет).
* `local/README.md:63`: «`--context` понимают все скрипты» — `up.sh` и `down.sh` принимают только
  `--context NAME`; `--context=NAME` у них «unknown argument» (проверено: `./local/up.sh
  --context=homelab` → rc 2), тогда как `status.sh`/`check-routing.sh`/`reset.sh` понимают обе формы.
* `bench/README.md` не описывает `--set`/`--keep-hold` вообще (только `--help` и
  `docs/features-local-bench.md`).
* `docs/features-local-bench.md:553` против `:574` — см. 6.1.

---

## Что проверено статически

* Прочитаны диффы всех четырёх коммитов целиком (`git show 86b5bf5`, `56636f3`, `ecea325`,
  `c9c4e9a`) и текущие файлы под ревью: `ansible/playbooks/{site,local,teardown,engine,cdc}.yml`,
  `ansible/roles/{mariadb,cdc_plugin,duckdb_engine,bench}/**`, `ansible/inventory/from_terraform.py`,
  `ansible/inventories/local/**`, `bench/lib/common.sh`, `bench/run_{cdc_apply,proxysql,queries}.sh`,
  `bench/summarize.py`, `bench/tests/{smoke.sh,make_fixture.py}`, `bench/tools/write_meta.py`,
  `local/{up,down,reset,status,check-routing}.sh`, `local/compose.yaml`, `local/.dockerignore`,
  `local/README.md`, `bench/README.md`, `docs/features-local-bench.md`.
* `ansible-playbook --syntax-check` для `site/local/teardown/bench/cdc/engine.yml` — OK (все шесть).
* `git show`-сверка состава коммитов (что именно попало в каждый), `grep` по `BENCH_SET_OVERRIDES`,
  `set_overrides`, `apply_hold`, `teardown_remove_data`, `last_seen`, `bench_target_*`.
* Анализ путей поиска `group_vars` в ansible-core 2.20.5 (plugin `host_group_vars`, `vars/manager.py`)
  и поведения `always` при SIGINT.

## Что проверено прогоном

| Проверка | Результат |
|---|---|
| `bash bench/tests/smoke.sh` | **PASS** (все проверки: lock/token/EPERM/PID/endpoint, label guard, CDC-фолбэки shell, fixture size, rule 90, summarize на 4 фикстурах, rollup partial+reason, digest, meta writer, hygiene) |
| `python3 -B -m unittest discover -s ansible/inventory/tests -v` | **OK**, 12 тестов, 2 skip (PyYAML не установлен для `/opt/homebrew/bin/python3`) |
| `ansible-inventory -i ansible/inventories/local/hosts.yml --graph/--host client` | группа `client` под `local`, переменные на месте (см. §12) |
| Плей `hosts: client` на копии `ansible/` | docker-connection и `cdc_node_role=client` подхватываются в play-time |
| Probe реального assert из `site.yml` (role defaults + role vars) | **FAIL** на дефолте, PASS с `-e cdc_plugin_capture_position=true` и с `vars:` плея |
| Probe «role default виден в pre_tasks, role vars — нет» | подтверждено (`default_value` vs `UNDEF`) |
| Probe handler'ов (две fallback-роли, с `mariadb` и без) | с `mariadb` — 1 рестарт, без — 2 |
| Probe `until` с неопределённой переменной | `'cdc_plugin_container_state' is undefined`, play fails |
| Probe block/always + SIGINT | `[ERROR]: User interrupted execution`, `always` не выполнился |
| Probe `drain_node` (5 кейсов swap/restore/ENOSPC) в `/tmp` | swap/restore/восстановление backup работают; сигналов нет; staging-мусор остаётся |
| Стресс лока (300 пар одновременных захватов мёртвого лока) | `both=1 once=299 neither=0` — гонка воспроизводится |
| Probe `from_terraform` (system python без PyYAML и ansible-venv с PyYAML) | расхождение путей на вложенных группах и host-as-group |
| `reset.sh --context` с заглушками `down.sh`/`up.sh` в копии `local/` | контекст уходит в оба шага |
| `./local/up.sh --context=homelab` | «unknown argument», rc 2 |

**Ограничения:** живой стенд (MariaDB/DUCKDB_CDC/ProxySQL 3.0.13) не запускался, `docker` не
трогался; выводы про поведение плагина, ProxySQL и sysbench — из кода, документации и фикстур.
Shellcheck не установлен. Стресс лока — синтетический (локальные каталоги, без контейнеров).

## Что нужно проверить на стенде (по приоритету)

1. **`site.yml` на чистом стенде** после фикса §1.1 — снапшот и CDC должны подняться без `-e`.
2. **Ctrl-C paced-прогона** (§5): `SELECT @@global.duckdb_cdc_apply_hold` после прерывания и
   следующий `drain.yml` — должны стартовать (после добавления сброса).
3. **`local/up.sh --pair` дважды** (§11.1): после пересоздания реплики посмотреть, применяется ли
   runtime SQL и не остаются ли старые rules/servers.
4. **SIGKILL `drain_node.py`** между переименованиями (§4.1) — проверить, что реплика поднимается
   (сейчас нужен ручной запуск).
5. **`--set` + `--keep-hold`** (§6.1/6.2) — после фикса в `meta.json` должен быть `set_overrides`,
   а стенд — либо восстановлен, либо явно помечен как оставленный с тогглом.

## Что осталось (вне этого ревью)

* `bench/branching/` (28517bd) и untracked `ansible/roles/grafana/` — в объём не входили.
* Не исправлено этими коммитами (было в прошлых ревью): `--check` в `run_cdc_apply.sh:300-312`
  использует `bench_cdc_pick` (наличие), а прогон — `pick_value`; в rollup попадают только
  `status: ok`; `bench_harness_digest` включает `.md`; асимметрия кодов D (direct=1, proxied=3).
* Сам стенд не запускался — числа не перепроверялись.

## Ревью харнесса GPU-замера `liqlos/duckdb-gpu-bench`

> Источник: `docs/reviews/gpu-harness-review.md`

- Дата: 2026-12-14
- Объект: приватный репозиторий `liqlos/duckdb-gpu-bench`, коммит `ae25a92` («gpu bench: harness and measurement plan»), 35 файлов (включая 16 SQL и `cpu.sha256`), ~6,0 тыс. строк; клон для чтения `/tmp/gpu-review`, код не правился.
- План для сверки: `docs/gpu-analytica-bench.md` того же коммита (1279 строк).
- Режим: статический разбор + офлайн-эксперименты (DuckDB 2.0.1, sysstat 12.6.1, одноразовые контейнеры MariaDB 13.2.1). GPU-прогонов нет; запущенные контейнеры стенда `cdc-bench` не трогал — использовал только его образы в одноразовых контейнерах, которые после проверок удалены; ничего не коммитилось.
- Номера строк — по `ae25a92`. Репозиторий `cdc-bench-infra` правится параллельно другим агентом, поэтому `bench/queries` сверял с `git show HEAD` (28503be), а не с рабочим деревом.

## Как проверялось

| Проверка | Способ | Результат |
|---|---|---|
| Синтаксис и самопроверки | `bash dry_run.sh --no-plans` на macOS bash 3.2 | `== OK: 0 warning(s)`; `bash -n` 9 скриптов, `py_compile` 5 файлов |
| Shellcheck | `koalaman/shellcheck:stable -S warning *.sh lib/*.sh backends/*.sh` | только SC2337/SC2048/SC2221/SC2222 (советовательные), функциональных дефектов нет |
| SQL-копии CPU | `cmp`/`sha256` 8 файлов против `git show HEAD:bench/queries/*.sql` (28503be) | 8/8 совпадают; `queries/cpu.sha256` сходится |
| Семантика CPU vs GPU | DuckDB 2.0.1, синтетические `sbtest1..8` по 2000 строк, все 8 пар | 8/8 одинаковые результаты (значения, не только число строк) |
| Экспорт данных | офлайн `duckdb_io.py export/verify/compare` на синтетическом TSV (сам `prepare_data.sh` требует стенд и не запускался) | конвейер работает; расхождение сумм → rc=1 |
| Полный B-прогон | `run_gpu_bench.sh --config b --backend duckdb` + поддельный `nvidia-smi` в PATH | CSV по контракту, meta, summary; частичный CSV → run `failed`, rc=1, но summary всё равно собран |
| Граничные случаи контракта | поддельные бэкенды: лишние строки, пропущенный warmup, один запрос в C, `--gpus 2,3` на 4 картах | см. M1, M2, M14, M15 |
| Арифметика сводки | синтетические лейблы: пропавший запрос, `status=error`, упавший run, окно хост-метрик | см. B2, M3, M9 |
| sysstat | `cdc-bench/client:local` (sysstat 12.6.1): JSON mpstat/iostat, `dd` 200 МБ между двумя `iostat` | mpstat JSON — ключ `cpu-load`, парсер харнесса rc=1; iostat при `1 1` не меняется после 200 МБ (отчёт с загрузки) |
| MariaDB 13.2.1 | одноразовый контейнер `cdc-bench/mariadb:13.2.1`: `SELECT NULL, 'NULL'`, `LENGTH`/`CHAR_LENGTH`, `character_set_client`, `CHAR(10)` | `NULL` и текст `NULL` в batch-выводе неразличимы; `LENGTH('é')=2`, `CHAR_LENGTH=1`; клиент по умолчанию `latin1`; хвостовые пробелы CHAR срезаются (`LENGTH(c)=2`) |
| DuckDB mysql extension | `ATTACH ... AS cdc_src` к одноразовой MariaDB | `cdc_src.t` и `cdc_src.cdc_bench.t` работают, `cdc_bench.t` → Catalog Error; текст ошибки ATTACH содержит пароль из DSN |
| Пути и опции | `--artifacts`, `--data-dir`, `prepare_data --out`, `--gpus 2,3` на 4 поддельных картах | все четыре работают не так, как написано: см. M14, M18 |
| Заглушка и контракт | `backends/gpu_stub.sh` с полным окружением и `GPU_BENCH_DRY_RUN=1` | rc=3 без движка, rc=0 в dry-run; переменные проверяются через `:?` |
| Блокировки/CDC | `grep -rn 'flock\|cdc_apply_hold'` | ни блокировки, ни управления CDC в харнессе нет |

**Сводка: 3 blocker, 21 major, 19 minor (43 замечания).** Блокеры: B1 (нет честной базы A′ — «GPU-ускорение» не к чему считать), B2 (сводка печатает ускорение по неполному набору запросов; в синтетике получилось 3,33× при 1,00× по каждому запросу), B3 (нет доказательства, что GPU действительно исполнял — тихий CPU-fallback недетектируем). Сразу за ними M1–M3 (контракт CSV, warmup, упавшие прогоны), M5–M7 (данные и кодировки), M8–M11 (метрики хоста и статистика), M12–M15 (смысл конфигурации C) и M16 (слепой к резервации preflight).

## Коротко

1. **Считать «GPU быстрее» не к чему.** План требует пару A′→B (один и тот же parquet, CPU против GPU), а харнесс задаёт baseline только каталогом внутри одного лейбла, и launcher создаёт лишь `a/b/c`; A′ существует лишь как «b/c с бэкендом duckdb», но тогда в блоке нет настоящего B (B1).
2. **Сводка может выдумать ускорение.** Если GPU-движок не умеет `LENGTH` (а это прямо записано в TODO для Q5/Q6/Q8), эти запросы уйдут в `status=error`, и «Ускорение (сумма)» вырастет в разы при нулевом реальном выигрыше (B2).
3. **Не доказано, что считал GPU.** В контракте CSV нет ни `gpu_execution`, ни `fallback_reason`, ни `sirius_status()`; SM на картах во время запроса не проверяется (B3).
4. **`--config c` по умолчанию — это C1 из плана, а не C.** Он меряет inter-query параллелизм двух половин, а не масштабирование одного запроса; per-card utilization не считается (M12, M13).
5. **Данные и хост-метрики слабее, чем обещано.** `checks.tsv` никто не читает, CDC не замораживается, контрольные суммы считают байты против символов, кодировка клиента не закреплена, `iostat` даёт отчёт с загрузки, а `mpstat` не парсится вовсе (M5–M9).

---

## Блокеры

Все три пункта — **blocker**: без их исправления числа этого харнесса нельзя публиковать как GPU-результат.

### B1. Нет честной базы A′; «GPU-ускорение» считается к A (другой путь)

- **Где:** `summarize_gpu.py:54-55` (`--baseline` по умолчанию `a`), `summarize_gpu.py:344-362`; `run_gpu_bench.sh:31` (один `BACKEND` на весь блок); `README.md:142-144`; план `docs/gpu-analytica-bench.md:330-341` (§4.6), `:406-422` (§6.1).
- **Что не так:** план разводит два вывода: «GPU быстрее» — по паре **A′→B** (одинаковые parquet и SQL, разный исполнитель), «в продукте это даст столько» — по паре A→B с оговоркой про два изменения сразу. Харнесс физически не может получить A′ и B в одном блоке: `--backend` один на лейбл, A′ — это запуск b/c с бэкендом `duckdb`, а тогда настоящего GPU-бэкенда в блоке нет. Сводка задаёт baseline именем каталога конфигурации внутри одного лейбла, а launcher создаёт только `a/b/c` — отдельного каталога A′ нет; кросс-лейблового сравнения тоже нет. Итог: либо ускорение считается к A (MariaDB+MySQL-протокол против внешнего parquet — два изменения), либо не считается вовсе.
- **Доказательство:** `--backend duckdb` помечает b/c как `backend_kind=cpu-reference` (`run_gpu_bench.sh:306,313`), а `summarize_gpu.py --baseline` принимает только имя конфигурации внутри лейбла. В лейбле с реальным GPU A′ отсутствует, поэтому единственный baseline — A; если A в блок не включён, сводка пишет `baseline configuration 'a' has no measured rows: no speed-up is reported` (проверено на офлайн-прогоне B). README сам называет `--backend duckdb` — «это A′ из плана» (`README.md:26,142-144`).
- **Как исправить:** (а) `--baseline LABEL:CONFIG` и чтение второго лейбла (например, `cpu-ref:queries-b.csv`); (б) или два бэкенда в блоке — `--backend` (B/C) и `--backend-ref` (A′), с отдельным каталогом `cpu-reference/`; (в) писать в `meta.json` поле `speedup_basis` и печатать его в `summary.md`; (г) без A′ не печатать скаляр «ускорение GPU» вообще, только per-query латентности рядом.

### B2. Сводка считает ускорение по неполному набору запросов и печатает фиктивное «ускорение (сумма)»

- **Где:** `summarize_gpu.py:300-313` (в статистику идут только `status=ok`), `:328-341` (`total_median_ms` — сумма медиан, отсутствующая медиана = 0), `:345-362` (`speedup_total`), `:279-292` (предупреждений о покрытии нет); `run_gpu_bench.sh:422-441` (проверка только «строк не меньше ожидаемого», `:436` — `<`).
- **Что не так:** если в конфигурации запрос не выполнился (`status=error`), его медиана равна 0 и не попадает в сумму — «сумма медиан» B уменьшается, а «Ускорение (сумма)» печатается как настоящее. По per-query колонкам при этом стоит «—», но итоговая таблица и `summary.json` выглядят победой. Ровно этот сценарий ожидаем для GPU-движка без строковых функций: `queries/gpu/05:4-8`, `06:5-6`, `08:3-5` прямо разрешают, что `LENGTH` не поддержан.
- **Доказательство (синтетический лейбл):** A — 8 запросов с медианами 10–80 мс; B — те же времена, но Q5/Q6/Q8 записаны как `status=error` с латентностью 0,1 мс. Сводка печатает:

  ```
  | A — CPU (DuckDB в MariaDB) | 8 | 290.0 ms | ... | 1.00x |
  | B — GPU, одна карта        | 8 |  87.0 ms | ... | 3.33x |
  ...
  | 05_aggregate_columns | 55.0 ms | ... | — | — | — | — |
  ```

  Предупреждений о трёх пропавших запросах нет (есть только про `transfer_ms=0`). Второй синтетический случай — B отчитался по 7 запросам из 8: все per-query ускорения 1,00x, а «Ускорение (сумма)» 1,38x.
- **Как исправить:** считать сравнение по пересечению имён запросов во всех конфигурациях; для каждого запроса требовать одинаковое покрытие (n) в базе и в конфигурации; если в базе запрос есть, а в конфигурации нет ни одной ok-строки — исключать запрос из **всех** конфигураций и писать это в предупреждения; не подставлять 0 вместо медианы (`None` и явный `insufficient_coverage`); считать сумму по одному и тому же набору; в `check_backend_csv` проверять точное число строк и покрытие по запросам, а не `>=`.

### B3. Нет гейта «GPU действительно исполнял»: тихий CPU-fallback недетектируем

- **Где:** `lib/gpu_common.sh:35` (11 колонок CSV), `README.md:168-181`, `backends/gpu_stub.sh:28-41`; `summarize_gpu.py:310` (колонка `gpu` используется только для множества в JSON); в `run_gpu_bench.sh` после прогона нет ни проверки статуса движка, ни SM; план `docs/gpu-analytica-bench.md:317-326` (§4.5) и `:1064-1073` (Gate 2).
- **Что не так:** план объявляет число GPU-числом только если `backend_loaded=true`, `gpu_execution=true`, `fallback_reason IS NULL` и на карте была ненулевая загрузка SM. В контракте харнесса нет ни одного поля про исполнитель/fallback; `gpu` пишет сам бэкенд и никто не сверяет; `sirius_status()` не сохраняется; `enable_duckdb_fallback=false` не выставляется. Гипотеза H9 (тихий fallback) непроверяема, а значит любой «GPU-выигрыш» может быть CPU-числом.
- **Доказательство:** `grep -rn 'sirius_status\|gpu_execution\|fallback'` по коду харнесса даёт пусто (слова есть только в плане и README); после прогона B/C в артефактах нет ни `effective_config.yaml`, ни статуса движка; SM-метрики собираются, но `summarize_gpu.py` их не использует для валидации (только печатает медиану/p95).
- **Как исправить:** расширить контракт: обязательный `GPU_BENCH_RUN_DIR/engine-status.json` (или поля `executor`, `gpu_execution`, `fallback_reason` в CSV); в `run_gpu_bench.sh` после прогона читать его и падать/помечать прогон; в `summarize_gpu.py` исключать fallback-запросы из сравнения; в бэкенде Sirius — `enable_duckdb_fallback=false`, `SIRIUS_WRITE_EFFECTIVE_CONFIG=1`; проверять ненулевой SM на обеих картах хотя бы для одного запроса окна.

---

## 1. Контракт бэкенда

Все пункты `M1–M20` и `P2` ниже — **major**; мелкие замечания собраны в таблице «Minor (19)» в конце.

Контракт — исполняемый файл, окружение `GPU_BENCH_*` и CSV с 11 колонками (`lib/gpu_common.sh:35`, `backends/gpu_stub.sh:28-41`). Окружение и заглушка проверены: `gpu_stub.sh` с полным набором переменных выходит с rc=3, в dry-run — rc=0; `duckdb_parquet.sh` при отсутствии модуля duckdb — rc=3 с внятным сообщением. Ниже — что происходит с неполным CSV, лишними строками и падением посередине.

### M1. Контракт CSV проверяется односторонне: лишние строки проходят, покрытие по запросам не проверяется

- **Где:** `run_gpu_bench.sh:422-441`; особенно `:435-437` (`measure -lt expected`); `summarize_gpu.py:160-175` (колонка `config` из CSV перекрывает каталог).
- **Что не так:** проверка требует лишь «measure-строк не меньше, чем `REPEAT × число запросов`». Бэкенд может: записать лишние запросы (игнорируя `GPU_BENCH_QUERIES`), продублировать пары `(query, pass)`, перепутать `phase`/`pass`, записать `status` не из `{ok, error}` (пустой статус в сводке трактуется как `ok`), перепутать `config` — всё это проходит. Покрытие «каждый выбранный запрос × каждый проход ровно один раз» не проверяется.
- **Доказательство:** поддельный бэкенд, игнорирующий `GPU_BENCH_QUERIES`, при `--queries 01_group_by_bucket --repeat 2` записал 3 запроса × 2 прохода = 6 строк при ожидании 2: run получил `status: ok`, в сводке 6 выполнений (вместо 2). Второй случай: `config=B` (заглавная) в каталоге `b/run-1` — таблица «B ... 0 запросов», строка потеряна, предупреждения нет (только общий warning про отсутствие baseline).
- **Как исправить:** проверять точное равенство `REPEAT × QUERY_COUNT`, множество `(query, pass, phase)` без дублей, `pass` в диапазоне, `phase ∈ {warmup, measure}`, `status ∈ {ok, error}`, `config` равен ожидаемому; считать `warmup` отдельно; на несоответствие — fail run (а не warning). В сводке — не доверять `config` из CSV либо сверять его с каталогом и предупреждать об orphan-строках.

### M2. Warmup не проверяется: бэкенд может его не делать, и это никто не заметит

- **Где:** `run_gpu_bench.sh:452-453` (передаёт `GPU_BENCH_WARMUP`), `:435-437` (проверяются только measure-строки); `summarize_gpu.py:520-522` (просто печатает число warmup-выполнений).
- **Что не так:** контракт говорит, что `warmup` — фаза бэкенда, но харнесс не требует ни одной warmup-строки. Бэкенд, который warmup не делает, проходит проверку, и первый измеряемый проход остаётся холодным (контекст CUDA, загрузка расширения, первая передача).
- **Доказательство:** поддельный бэкенд, пишущий только `measure`, при `--warmup 2 --repeat 2` получил `status: ok`; в сводке `warmup 0`, предупреждений нет.
- **Как исправить:** требовать `warmup = WARMUP × QUERY_COUNT` строк (и/или выполнять warmup самим харнессом отдельным вызовом), а при нуле — warning и пометка блока; в сводке показывать warmup-латентность рядом с измеренной (она уже пишется в CSV — грех не использовать).

### M4. Нет сверки результатов A и B/C: проверяется только число строк

- **Где:** контракт `lib/gpu_common.sh:35` (поля `rows`, но не результат); `lib/query_runner.py:130-137` (возвращает только `len(rows)`); `summarize_gpu.py` (колонка `rows` нигде не сравнивается); план `docs/gpu-analytica-bench.md:698-708` (§9.5) и `:1070` (Gate 2, пункт про совпадение с A′).
- **Что не так:** план требует сверять результаты A′ и B/C (целочисленные суммы — байт-в-байт, `AVG/DOUBLE` — с допуском). Харнесс не сохраняет значения результата и не сравнивает их; агрегатный запрос, вернувший одно и то же число строк, но неверные суммы, пройдёт как корректный.
- **Доказательство:** в CSV нет ни одного поля результата; в коде нет сравнения между конфигурациями; `rows` — единственный прокси, а у агрегатов он всегда 1.
- **Как исправить:** писать в `GPU_BENCH_RUN_DIR/raw/result-<query>.json` (или `result_sha256` в CSV) отсортированный дайджест результата; в `summarize_gpu.py`/отдельном скрипте сверять A/A′/B/C и помечать расхождения; для `AVG` — допуск. Это же закроет проверку «движок вернул правильный ответ».

### M18. Опции путей (`--artifacts`, `--data-dir`, `prepare_data --out`) молча не работают

- **Где:** `lib/gpu_common.sh:16-19` (производные пути вычисляются при `source`), `lib/gpu_common.sh:160-163` (`gpu_label_begin` берёт `GPU_ARTIFACTS_ROOT`), `run_gpu_bench.sh:99-100` (разбор `--artifacts`/`--data-dir` уже после), `prepare_data.sh:60,87,295` (`--out` не влияет на `GPU_TABLES_TSV`/`GPU_MANIFEST_TSV`).
- **Что не так:** `--artifacts DIR` игнорируется при реальном прогоне (артефакты идут в `<repo>/artifacts`), хотя dry-run печатает запрошенный путь; `--data-dir DIR` меняет каталог parquet, но `tables.tsv`/`manifest.tsv` остаются в `<repo>/data`, и launcher падает с `no table map`; `prepare_data.sh --out DIR` пишет manifest/tables.tsv в `<repo>/data`, а parquet — в `DIR`, то есть layout несогласован.
- **Доказательство:** `--artifacts /tmp/gpu-work/art2` → каталога нет, файлы в `artifacts/e2e-art/`; `--data-dir /tmp/gpu-work/data` → `error: no table map at /tmp/gpu-review/data/tables.tsv`; `prepare_data.sh --dry-run --out /tmp/gpu-work/elsewhere` печатает `out dir: /tmp/...`, `manifest: /tmp/gpu-review/data/manifest.tsv`.
- **Как исправить:** вычислять производные пути после разбора аргументов (функция `gpu_paths_reset`) или передавать их явно; `--out` в prepare должен переключать `tables.tsv`/manifest; добавить проверки в `dry_run.sh`, что запрошенные каталоги совпадают с фактическими.

## 2. Данные: `prepare_data.sh`

Выгрузка двумя способами, контрольные суммы `SUM(id)`, `SUM(k)`, `SUM(LENGTH(c))`, `SUM(LENGTH(pad))` и `sha256` — правильная идея. Проверено офлайн: на ASCII-данных конвейер `export → verify → compare` работает и ловит расхождение строк/сумм (rc=1). Проблемы — в единицах измерения, кодировке и в том, что результат сверки потом никто не читает.

### M5. `checks.tsv` пишется, но не читается; на старте блока нет сверки сумм/sha256 и нет заморозки CDC

- **Где:** `prepare_data.sh:303-309` (пишет `checks.tsv` и падает при mismatch), `check_env.sh:298-333` (сравнивает только размеры файлов с manifest), `run_gpu_bench.sh:263-272` (preflight без `--require-data`, затем `gpu_require_data` — только существование файлов), `lib/gpu_common.sh:57-74`; `grep -rn 'checks.tsv'` — только `prepare_data.sh`.
- **Что не так:** после проваленной сверки parquet остаётся на диске, `checks.tsv` содержит `status=mismatch`, но ни `check_env.sh`, ни `run_gpu_bench.sh` его не читают. `check_env` сверяет лишь `wc -c` с manifest, а launcher вообще не передаёт `--require-data` — несовпадение размера будет максимум warning. `sha256` из manifest не проверяется нигде. Нет ни `duckdb_cdc_apply_hold=ON`, ни паузы записи, ни повторной сверки после серии (план `:507-516`, `:1055-1062`), поэтому A (таблицы MariaDB) и B/C (parquet) могут мерить разные данные.
- **Доказательство:** `grep -rn 'checks.tsv\|GPU_CHECKS_TSV'` — только запись в `prepare_data.sh`; `grep -rn 'cdc_apply_hold'` по репозиторию пуст; `run_gpu_bench.sh:268` вызывает `check_env.sh` без `--require-data`; `check_env.sh:322-324` сравнивает только размер.
- **Как исправить:** `check_env.sh` должен читать `checks.tsv` и падать на любой `status != ok`, а также сверять `sha256` из manifest; `run_gpu_bench.sh` — запускать `prepare_data.sh --verify-only` (или свою быструю сверку) перед блоком и после; добавить `--cdc-hold`/`--require-frozen` (или документировать, что заморозка — ручная и обязательная), писать в meta «данные заморожены: да/нет».

### M6. Контрольные суммы сравнивают байты MariaDB с символами DuckDB

- **Где:** `prepare_data.sh:233-234` (`SUM(LENGTH(c))`, `SUM(LENGTH(pad))` на стороне MariaDB), `lib/duckdb_io.py:37-42` (`SUM(LENGTH(c))` в DuckDB), `README.md:211-215` (подсказка про CHAR-паддинг).
- **Что не так:** в MariaDB `LENGTH()` — длина в **байтах**, в DuckDB `length()` — число **символов** (в DuckDB байты даёт `strlen`/`octet_length`). Для не-ASCII текста суммы заведомо разойдутся: выгрузка остановится с «mismatch», а подсказка отправит искать проблему в CHAR-паддинге. На `--from source` (InnoDB, utf8mb4) это гарантированный ложный отказ; на реплике результат зависит от того, кто вычисляет `LENGTH` (плагин/DuckDB — символы).
- **Доказательство:** MariaDB 13.2.1: `SELECT LENGTH(_utf8mb4'é'), CHAR_LENGTH(_utf8mb4'é')` → `2, 1`; DuckDB 2.0.1: `length('é')=1`, `strlen('é')=2`. Синтетика: control `sum_c_len=4`, parquet `2` → `compare rc=1`, `mismatch sum_c_len 2 != 4`, сообщение — общее. На текущей ASCII-фикстуре не проявляется.
- **Как исправить:** мерить одинаково: `CHAR_LENGTH` на обеих сторонах (тогда символы) или `OCTET_LENGTH`/`strlen` (тогда байты); записать выбранную единицу в manifest; поправить подсказку; добавить тест с не-ASCII строкой.

### M7. Кодировка клиента MariaDB не закреплена: в образе по умолчанию `latin1`

- **Где:** `prepare_data.sh:261-263` (`mariadb --skip-ssl -N -B --raw` без `--default-character-set`), `:242-244` (то же для контрольных сумм).
- **Что не так:** дамп TSV идёт в клиентской кодировке, которая зависит от образа/локали. В проверенном `cdc-bench/mariadb:13.2.1` это `latin1` (`character_set_client=latin1`): любой не-latin1 текст при выгрузке транскодируется/заменяется, а контрольные суммы могут либо поймать это (если длина изменилась), либо пропустить (если байтовая длина совпала). Для ASCII-фикстуры не проявляется, но свойство «данные не меняются» не гарантировано.
- **Доказательство:** `SHOW VARIABLES LIKE 'character_set_client'` в том же образе без опций → `latin1`; `LENGTH('é')=2` при utf8mb4 и `1` при latin1 — то есть перекодировка меняет длину.
- **Как исправить:** `--default-character-set=utf8mb4` во всех вызовах клиента, проверка `character_set_results`, тест с не-ASCII строкой; либо `--method ext` без текстового промежуточного формата (но см. M19).

### M19. `--method ext` не работает (каталог в ATTACH) и печатает пароль в тексте ошибки

- **Где:** `lib/duckdb_io.py:140-148` (`COPY ... FROM <database>.<table>`), `:151-163` (`ATTACH ... AS cdc_src`), `SECURITY.md:12-16` («пароль никогда не печатается»).
- **Что не так:** ATTACH делается с алиасом `cdc_src`, а запрос строится как `cdc_bench.<table>`. В DuckDB это разные имена: `cdc_bench.t` — это schema `cdc_bench` в текущем каталоге, а не привязанная база. Кроме того, при ошибке ATTACH DuckDB печатает весь DSN, включая `password=...`, — обещание SECURITY.md не выполняется на этом пути.
- **Доказательство:** на живой MariaDB 13.2.1 (одноразовый контейнер): `SELECT * FROM cdc_src.t` → строки; `SELECT * FROM cdc_src.cdc_bench.t` → строки; `SELECT * FROM cdc_bench.t` → `Catalog Error: ... schema cdc_bench does not exist`. Ошибка ATTACH в выводе: `Failed to connect ... user=... password=<redacted> database=cdc_bench`. `prepare_data.sh --method ext` дергает именно `export_table_ext`.
- **Как исправить:** обращаться к `cdc_src.<table>` (или ATTACH AS `cdc_bench`), пароль передавать не в DSN, а через секрет/переменную окружения, которую расширение не эхоит, либо перехватывать исключение и заменять DSN на `<redacted>`; добавить регрессионный тест на `--method ext` против контейнера.

## 3. Замеры: transfer/latency, повторы, статистика, метрики хоста

Контракт действительно разделяет `transfer_ms` и `latency_ms` (`README.md:168-181`), и это главное достоинство каркаса. Но само разделение ничем не проверяется, а метрики хоста, на которые опирается план, собраны неверно.

### M8. `iostat` даёт отчёт «с загрузки», `mpstat` не парсится вовсе: CPU/iowait/disk-util в артефактах отсутствуют или фиктивны

- **Где:** `collect_gpu.sh:169-171` (`iostat -o JSON -x 1 1`, `mpstat -o JSON -u -P ALL 1 1`), `:175-188`; `lib/sysstat_csv.py:74-78` (`entry.get('cpu')`).
- **Что не так:** (а) `iostat` с `interval count` печатает **первый** отчёт за время с загрузки системы (man iostat; `-y` его опускает) — `disk_util_pct` в сводке будет средним за аптайм, а не за окно; (б) в JSON `mpstat -u -P ALL` массив называется `cpu-load`, а парсер ищет `cpu` → ни одной строки, `sysstat_csv.py` возвращает 1, и `collect_gpu.sh` пишет warning «mpstat JSON output is not usable; CPU samples are skipped». В результате `cpu-metrics.csv` содержит только iostat-строки, `iowait_pct` в сводке всегда пуст.
- **Доказательство:** man iostat (<https://man7.org/linux/man-pages/man1/iostat.1.html>): «The first report ... provides statistics concerning the time since the system was booted, unless the -y option is used». sysstat 12.6.1 в `cdc-bench/client:local`: два вызова `iostat -o JSON -x 1 1` с записью 200 МБ между ними дали одинаковые `util=0.01`, `rkB/s=1.34` (среднее с загрузки); `iostat -o JSON -x -y 1 2` дал два разных отчёта. JSON mpstat содержит ключ `cpu-load`; запуск `lib/sysstat_csv.py --tool mpstat` на этом JSON → `sysstat_json: nothing to write for mpstat`, rc=1.
- **Как исправить:** `iostat -o JSON -x -y 1 2` и брать `statistics[-1]` (второй отчёт — за интервал); в парсере `entry.get('cpu-load')`; добавить юнит-тест на сохранённом JSON от sysstat 12.x; в сводке не печатать `disk_util_pct`, пока он не станет оконным.

### M9. Окно хост-метрик считается по общему интервалу всех прогонов, а не по окну каждого

- **Где:** `summarize_gpu.py:364-381`: `start = min(bound[0] ...)`, `end = max(bound[1] ...)`, затем фильтр `start <= epoch <= end`; `bounds` конкретного прогона проверяется только на существование.
- **Что не так:** в статистику хоста попадают warmup-сэмплы и простои между прогонами, если они лежат внутри общего интервала (а для трёх прогонов это почти всё время блока). README обещает «метрики хоста считаются по окну измерения» (`README.md:269-272`), план — то же (§9.4).
- **Доказательство:** синтетический лейбл: run-1 measure 100–105, run-2 measure 200–205, сэмпл 150 (warmup run-2, 300 Вт) → `gpu_samples=4`, `power mean=150` при медиане 100: 300-ваттный warmup вошёл в «окно измерения».
- **Как исправить:** фильтровать сэмплы по `bounds` своего прогона (и складывать уже отфильтрованное), либо считать статистику по каждому прогону отдельно и агрегировать медианами.

### M10. Нет cold/warm/hot: все числа — «как получилось»

- **Где:** `README.md:247-276` (фазы только warmup/measure), контракт `lib/gpu_common.sh:35` (нет поля режима кэша), `run_gpu_bench.sh` (нет `pin_table`/`unpin_table`/`sync`), план `docs/gpu-analytica-bench.md:617-629` (§8.5) и `:89-90` (термины).
- **Что не так:** план требует различать cold/warm/hot **по факту I/O** и фиксировать `pin_table`; харнесс не имеет ни режима, ни поля, ни проверки диска. Первый прогон после старта процесса может быть холодным, последний — горячим, и всё это смешивается в одну медиану. `transfer_ms` — единственный намёк на режим, но его пишет бэкенд.
- **Доказательство:** `grep -rn 'pin_table\|cache\|cold\|hot'` по коду — только README/план, в коде ничего; `phase` принимает только `warmup`/`measure`; summary фильтрует `phase=measure` и всё.
- **Как исправить:** добавить `--cache-mode cold|warm|hot`, писать `cache_mode` в meta и CSV, для cold проверять чтение с диска (`iostat`/`/proc/diskstats`), для hot — `pin_table` и `memory.used`; минимум — честно писать в отчёте, что режим не контролируется.

### M11. Статистика считает проходы, а не прогоны: псевдорепликация, нет пар, Δ, T и калибровки

- **Где:** `summarize_gpu.py:300-341` (все measure-строки пулятся в одну выборку), `:81-99` (медиана/IQR по этой выборке); `run_gpu_bench.sh:26-28` (`--runs 3`, `--repeat 3`); план `docs/gpu-analytica-bench.md:725-747` (§9.7).
- **Что не так:** независимая повторность — прогон (`--runs`), а проходы внутри прогона делят процесс, соединение и кэш; статистика же считается по проходам: при 3×3 n=9, p95 по 9 точкам — почти максимум, IQR не отражает межпрогонный разброс. План требует 5 пар, `Δ_i`, `med(Δ)`, `IQR(Δ)`, порог `T` и калибровку; ничего этого нет, `--runs 3` по умолчанию. Тренд по номеру прогона (правило дисквалификации §9.6) не проверяется.
- **Доказательство:** в `summary.json` `n` равно числу measure-строк (в офлайн-прогоне 2 прохода → n=2; в синтетике 3×3 → n=9), в `summary.md` `n` вообще не печатается; `grep -n 'pair\|delta\|calibrat'` в `summarize_gpu.py` пуст.
- **Как исправить:** сначала считать медиану по каждому прогону, затем медиану/Δ по прогонам; 5 пар и `T` из калибровки (`calibration.json`); проверять знак и тренд; печатать `n` и число пар в таблицах.

### M17. Инварианты `threads`/`memory_limit` не закреплены: A и B/C меряют с разным числом потоков

- **Где:** `run_gpu_bench.sh:35` (`THREADS=${GPU_BENCH_THREADS:-0}`), `:310` (`memory_limit … unset`), `:458-459`; `backends/duckdb_parquet.sh:42-43`; `README.md:37-38`; план `docs/gpu-analytica-bench.md:430-435` (§6.2).
- **Что не так:** README и план фиксируют `threads=8` и `memory_limit=8GB` на всю серию, иначе A и B несравнимы. Харнесс по умолчанию `threads=0` («auto»), а `duckdb_io.py:404-407` при 0 не делает `SET threads` вовсе; `GPU_BENCH_MEMORY_LIMIT` пуст, `memory_limit` не ставится. На 16 vCPU B получит 16 потоков против 8 у A — разница в числах будет не про GPU.
- **Доказательство:** `run_gpu_bench.sh --help`: `--threads N ... (default: 0 = auto)`; в офлайн-прогоне meta `memory_limit: unset`, CSV бэкенда с потоками по умолчанию; `README.md:37` требует 8.
- **Как исправить:** дефолты 8 и `8GB` (или обязательные флаги без дефолта), записывать фактические значения в meta, проверять в `check_env.sh`, что окружение совпадает с паспортом.

## 4. Два GPU: что именно реализовано в режиме C

План различает четыре разных смысла «два GPU» (`docs/gpu-analytica-bench.md:751-763`): intra-query, inter-query (пропускная способность), шардирование и ёмкость. Харнесс по умолчанию реализует **C1** (два процесса, набор запросов поделён) и называет это `c=C`; C из плана (один процесс, обе карты, `topology.num_gpus: all`) — только через `--multi-gpu`, бэкенда для которого нет. Это допустимо как заготовка, но как «два GPU» выдаваться не может.

### M12. `--config c` по умолчанию — это C1, а не C: измеряется inter-query параллелизм половин, а не масштабирование

- **Где:** `run_gpu_bench.sh:7-10`, `:502-529`; `README.md:295-306`; `run_gpu_bench.sh:313` (`config_map`: `c=C`); план `:414-417` (C и C1 — разные конфигурации), `:86-87`.
- **Что не так:** в режиме по умолчанию каждый запрос выполняется на одной карте; два процесса параллельно гоняют разные половины набора. Поэтому: (а) per-query латентности C сравнимы с B (это одна карта), а не показывают выигрыш второй; (б) «сумма медиан» C — не время прохода по всем запросам, а сумма параллельно измеренных половин, поэтому `speedup_total` C не масштабирование; (в) wall-clock C в сводке есть, но ни с чем не сравнивается; (г) QPS/конкурентность (H6 плана, 4–8 одновременных запросов) не измеряется — у `query_runner` есть `--concurrency`, launcher его не передаёт. Плюс meta пишет `c=C` без режима, а `config_map` не различает C и C1.
- **Доказательство:** лог запуска: `c/run-1: two processes, device 0: ...; device 1: ...`; в `meta.json` `multi_gpu=0`, `split=interleave`, но `config_map` — `c=C`; summary предупреждает «each query ran on one device» — то есть сам знает, что это C1. `run_gpu_bench.sh --help` не имеет `--concurrency`; `grep -n concurrency run_gpu_bench.sh` пуст.
- **Как исправить:** явные имена/режимы: `c1` (два процесса, split), `c2` (sharding), `c-multi` (один процесс, обе карты) — и в meta, и в отчёте; для C1 считать QPS = N/время окна при конкурентности 1/2/4/8 (прокинуть `--concurrency`); для C — intra-query и `speedup_2gpu`/`efficiency`; не печатать «C = две карты» без режима.

### M13. Нет per-card utilization: нельзя проверить, что вторая карта вообще работала

- **Где:** `summarize_gpu.py:386-394` (одна `sm_pct`/`power_w` на конфигурацию), `collect_gpu.sh:269-273` (колонка `gpu` в CSV есть), `summarize_gpu.py:310` (множество `gpus` только в JSON).
- **Что не так:** для C сэмплы обеих карт смешаны в одну медиану. План (§10.4, E1) требует смотреть **обе** карты: если вторая загружена на 5 %, движок не распараллелил запрос, и «2 GPU» — только цифра в конфиге. Сводка этого не показывает и не проверяет.
- **Доказательство:** `metric_values` фильтрует только по `epoch` и полю, но не по `gpu`; в `summary.md` одна колонка «GPU util медиана».
- **Как исправить:** группировать `gpu-metrics.csv` по `gpu`, печатать per-device util/power/temp; для C проверять `sm_pct > 0` на обеих картах и добавлять warning/флаг, если вторая простаивает.

### M14. `--gpus` игнорируется в C (жёстко 0 и 1); preflight не ограничен выбранными картами

- **Где:** `run_gpu_bench.sh:143-160` (`config_gpus`), `:516-519` (жёсткие `0` и `1`), `:268` (в `check_env.sh` не передаётся `--gpus`), `check_env.sh` (опции `--gpus` нет; проверяются все видимые карты, `:248-258`).
- **Что не так:** на машине с четырьмя картами `--gpus 2,3` проходит валидацию (`gpu_check_gpu_set`), но два процесса C всё равно получают `CUDA_VISIBLE_DEVICES=0` и `=1`. При этом preflight проверяет свободность **всех** карт, а не 2,3: если 0/1 заняты, блок не стартует, хотя мерить собирались 2,3; если 0/1 свободны, а 2,3 заняты — preflight может быть зелёным, а реальный запуск пойдёт на занятые 0/1. `--gpus 0,0` тоже принимается.
- **Доказательство:** поддельный `nvidia-smi` с 4 картами, `--config c --gpus 2,3`: лог бэкенда показывает `CVD=0 GPUS=0` и `CVD=1 GPUS=1`; dry-run печатает те же 0/1; `check_env.sh --help` не содержит `--gpus`.
- **Как исправить:** брать устройства из `GPUS_OVERRIDE` по индексу шарда (`list0 → gpus[0]`, `list1 → gpus[1]`), валидировать уникальность; добавить `--gpus` в `check_env.sh` и проверять только выбранные устройства; тест в `dry_run.sh` на список из 4 карт.

### M15. Один запрос в C: пустой список шарда трактуется бэкендом как «все запросы»

- **Где:** `run_gpu_bench.sh:503-519`; `lib/gpu_common.sh:199-212` (`gpu_query_stems` с пустым фильтром = все); контракт `backends/gpu_stub.sh:15` («пусто — все»).
- **Что не так:** при нечётном/малом числе запросов один шард остаётся пустым, и в `GPU_BENCH_QUERIES` уходит пустая строка. По контракту это «все запросы», поэтому один процесс выполняет весь набор, а второй — свою половину. `check_backend_csv` для пустого шарда ожидает 0 строк, поэтому лишние строки проходят.
- **Доказательство:** `--config c --queries 08_scan_columns` → в логе `device 0: ; device 1: 08_scan_columns`; env бэкенда на gpu0 — `QUERIES=`; CSV gpu0 — 9 строк (8 запросов + заголовок), gpu1 — 2; сводка насчитала 9 выполнений вместо 1. Это ровно сценарий пилота P1 из плана (один Q8 в A′, B, C).
- **Как исправить:** гарантировать каждому шарду хотя бы один запрос (при малом числе — `--split halves` или один процесс), либо изменить контракт: пусто = ничего, а «все» — отдельный маркер (`all`); в `check_backend_csv` для пустого шарда требовать 0 строк и падать при лишних.

## 5. `check_env.sh`: что будет, если карты заняты

### M16. Preflight слеп к резервации GPU-брокера: карты могут быть «свободны» и одновременно обещаны LLM

- **Где:** `check_env.sh:248-258` (только `memory.free`), `:259-277` (только `--query-compute-apps`); `README.md:313-316`; план `docs/gpu-analytica-bench.md:845-851` (§11.2) и `:1045-1053` (Gate 0).
- **Что не так:** занятость определяется двумя способами: свободная VRAM и список процессов. Резервация брокера (`gpu_reserve`) — это не процесс: по факту из плана обе карты были в активной резервации `gpuq:Projects`, а модель — `loaded:false`, агентов и очереди нет, то есть `nvidia-smi --query-compute-apps` пуст. В этом состоянии `check_env` скажет «no process on the devices» и «24 ГБ свободно» → зелёный свет, хотя брокер может загрузить модель в середине блока. `gpu_status`/`gpu_queue_status` харнесс не читает, `env/before.txt` не пишет, TTL резервации не проверяет.
- **Доказательство:** план §11.2 фиксирует именно такое состояние как штатное; в `check_env.sh` нет ни одного обращения к брокеру/резервации (`grep -n 'gpu_status\|gpuq\|reserve' check_env.sh` пуст); проверка `APPS=$(gpu_compute_apps)` при пустом выводе даёт `ok compute apps`.
- **Как исправить:** читать `gpu_status`/`gpu_queue_status` (read-only) или принимать файл состояния брокера (`--broker-state`), падать при активной резервации/очереди; сохранять состояние в `env/before.txt` и `env/after.txt`; предупреждать, что `nvidia-smi` не видит резервации. Если брокер недоступен — требовать явного `--allow-busy` и писать это в meta.

## 6. Запросы `cpu/` и `gpu/`

Семантика проверена: на DuckDB 2.0.1 все 8 пар дали одинаковые результаты на синтетических таблицах; `queries/cpu` байт-в-байт совпадает с `cdc-bench-infra` HEAD (28503be) и с `queries/cpu.sha256`. Замечания — про то, что будет, если применить документированные fallback-и.

Конструкции, которых у GPU-бэкенда может не быть: `%` (Q1, Q4, Q5, Q6, Q7), `LENGTH` (Q5, Q6, Q8), `VALUES` в Q4 и алиас в `ORDER BY` (Q1, Q4, Q6, Q7). Первые три помечены `TODO(backend)`, алиас в `ORDER BY` — только у Q6/Q7 (m14). Сам харнесс поддержку не проверяет: неподдержанный запрос просто вернёт `status=error`, и сработает B2.

### M20. Варианты GPU-запросов не фиксируются: fallback-и меняют работу, а отчёт этого не отличит

- **Где:** `queries/gpu/04_join_small.sql:6-9` (если `VALUES` не поддержан — убрать join), `queries/gpu/05_aggregate_columns.sql:4-8` (добавить `c_len` в parquet), `queries/gpu/06_group_by_k1000.sql:5-6` (`ORDER BY 2`), `README.md:234-243`; `run_gpu_bench.sh:319` (в meta только git HEAD и `git_dirty`).
- **Что не так:** эти fallback-и меняют выполняемую работу (join исчезает, `LENGTH` заменяется чтением готовой колонки, сортировка — номером колонки), а харнесс не пишет, какой вариант реально исполнялся: в CSV/артефактах нет ни хэша `queries/gpu/*.sql`, ни поля `query_variant`. Отчёт может сравнить «Q4 без join» с «Q4 с join» и назвать это ускорением GPU.
- **Доказательство:** `sha256` в launcher/lib используется только для manifest и parquet (`run_gpu_bench.sh:326`, `lib/duckdb_io.py:100-105`), хэшей `queries/gpu/*.sql` и поля `variant` нет; README сам просит «отразить в отчёте», но поля нет.
- **Как исправить:** писать `sha256` всех `queries/gpu/*.sql` в meta; при правке файла — новый `query_variant` и явная пометка в сводке; для Q5/Q8 при добавлении `c_len` менять имя запроса (`05b_...`) и не смешивать с базовым в одном сравнении.

## 7. `summarize_gpu.py`: падение прогона и что считается ускорением

### M3. Упавшие и частичные прогоны попадают в сводку; старые `run-*` при повторной метке тоже

- **Где:** `run_gpu_bench.sh:564` (`gpu_run_begin`), `lib/gpu_common.sh:169-180` (`mkdir -p`, каталог не чистится); `run_gpu_bench.sh:528-538` (при провале проверки CSV остаётся); `summarize_gpu.py:191-206` (читаются все `run-*`, `meta.json` прогона не читается).
- **Что не так:** прогон с неполным CSV помечается `status: failed` в своём `meta.json`, но его `raw/*.csv` остаётся на диске и попадает в медианы наравне с успешными. При повторном запуске с той же меткой старые `run-*` не удаляются и тоже суммируются; если новый бэкенд не перезаписал CSV, может быть прочитан старый файл. `label/meta.json` со `status: failed` сводка не смотрит.
- **Доказательство:** синтетика: run-2 упал после 2 строк (`meta.json` — `failed`), сводка включила их — у q1 стало n=4 и IQR 1,25 мс вместо 0. Офлайн: бэкенд записал 2 строки при ожидании 4 → run `failed`, rc=1, но `summary.md` содержит «измеренных выполнений 2» и медиану по этим двум.
- **Как исправить:** читать `meta.json` каждого прогона и исключать `failed` (или явно помечать `runs_used`); чистить каталог лейбла при старте или использовать уникальные `run-id`; при неполном CSV — удалять/переименовывать его; в `summary.md` печатать статус лейбла и число использованных прогонов. Сводка также не читает `status` лейбла, а `rows.failed` есть только в JSON — читатель не видит, что часть выполнений была ошибками.


## 8. Соответствие плану `docs/gpu-analytica-bench.md`

Матрица конфигураций и гейтов — в разделе «Матрица плана» ниже. Главные расхождения: B1 (нет A′), B3 (Gate 2), M12 (C/C1), M11 (статистика), M5 (Gate 1), M10 (cold/warm/hot), M16 (Gate 0). Отдельно — отсутствующие артефакты следующего шага.

### P2. Часть обязательных артефактов плана отсутствует, и это не отмечено как статус

- **Где:** план `:1029-1043` (чего не хватает), `:1198-1218` (что должно лежать в репозитории); дерево репозитория.
- **Что не так:** нет `configs/sirius-b.yaml`, `configs/sirius-c.yaml`, `configs/duckdb-cpu.sql`, `queries/heavy/*` (X1–X5, D1), `run_two_gpu.sh` (E1–E3), `calibration/`, `tests/smoke.sh`, `docs/measurement-protocol.md`, `NDA.md`, `env/<label>/`. Отсутствие `backends/sirius.sh` README честно объясняет (`README.md:55-59`), остальное — нет; README выглядит как «каркас готов», хотя план считает эти пункты критериями готовности.
- **Доказательство:** `ls` по репозиторию: этих путей нет; `README.md` не содержит таблицы «есть/нет/почему» для §14.1.
- **Как исправить:** добавить в README таблицу статуса пунктов §14.1 и §17.2 (есть / нет / почему / кто делает), а `tests/smoke.sh` и `configs/` — минимальными заглушками с проверками, чтобы `dry_run.sh` проверял их наличие.

---

## Minor (19)

Все 19 пунктов — **minor**.

| ID | Где | Что и доказательство | Как исправить |
|---|---|---|---|
| m1 | `lib/query_runner.py:163-191` | Первый **измеряемый** запрос конфигурации A включает установку соединения: `connect()` вызывается внутри замеряемого блока, а warmup шёл с одноразовыми соединениями (`[None]` на каждый запрос) и их не закрывает. Для Q2 (8,6 мс на стенде) это заметная доля; в CSV это никак не помечено. | Подключиться до warmup, переиспользовать соединение; warmup-соединения закрывать; первый запрос после connect — отдельный warmup. |
| m2 | `lib/gpu_common.sh:35`, `summarize_gpu.py:397-401` | `transfer_ms` ничем не проверяется: предупреждение только если **все** запросы во всей конфигурации дали 0; один 0 или «передача внутри latency» пройдёт молча. Нет `transfer_bytes`, `effective_bw`, PCIe (`dmon -s t`) — план §9.2 требует. | Предупреждать на любой `transfer_ms=0` у GPU-конфигурации; добавить байты/`rxpci`/`txpci` и `effective_bw`; сверять transfer с профилем. |
| m3 | `collect_gpu.sh:206`, `summarize_gpu.py:382-394` | План §9.3/§11.5 требует throttle/temperature/энергию и `dmon -s pucvmet`; харнесс снимает `-s pucm` (нет violations/ECC/PCIe), `nvidia-smi -q -d PERFORMANCE` не вызывается, энергию (Дж/запрос) не считает, активный throttle не дисквалифицирует прогон. | Добавить `v`/`e`/`t` в dmon (или `-q -d PERFORMANCE` до/после), интеграл мощности, правило «активный throttle → прогон недействителен». |
| m4 | `run_gpu_bench.sh:372-381`, `collect_gpu.sh:269-273` | Сэмплер готов, как только записан заголовок CSV (файл уже непустой), а время сэмпла — `date +%s` в момент чтения строки, не время dmon; при буферизации метки «плывут». Если dmon умирает, `collect_gpu.sh` завершается, но run об этом не узнаёт (только `collector.log`). | Ждать первую data-строку; писать время из dmon (`-o DT`) или монотонный timestamp; считать «0 строк» ошибкой сэмплера и писать в meta. |
| m5 | `run_gpu_bench.sh:26-28`, `summarize_gpu.py:545-571` | Дефолт 3 прогона × 3 прохода (план — 5 пар); `n` не печатается в `summary.md`, p95 по 9 точкам близок к максимуму; `--runs`/`--repeat` не связаны с калибровкой. | 5 прогонов по умолчанию; печатать `n` и число прогонов; p95 считать по прогонам, не по проходам. |
| m6 | репозиторий целиком | Блокировки нет (`grep -rn flock` пуст): два одновременных блока делят карты, сэмплер и каталог артефактов; при одной метке — общий `artifacts/<label>`. | `flock` на каталог артефактов, `--force`, pid+started_at в lock; уникальные run-id. |
| m7 | `lib/duckdb_io.py:133-135` | `nullstr='NULL'` неотличим от текстового значения `NULL`: MariaDB batch печатает и SQL NULL, и строку `NULL` как `NULL` (проверено: `SELECT NULL, 'NULL'` → `NULL NULL`), DuckDB превращает оба в NULL. Для `c`/`pad` это ловят суммы, для остальных колонок — нет; подсказка винит CHAR-паддинг. | Отдельный маркер NULL (например, предварительно заменять NULL в SQL на `\N` или использовать `--nullstr` с уникальным токеном), либо `--method ext` без текстового промежуточного формата. |
| m8 | `prepare_data.sh:222-246`, `lib/duckdb_io.py:112-119` | В контрольных суммах нет `COUNT(c)`, `COUNT(pad)`, `SUM(c IS NULL)`: замена NULL на пустую строку сохраняет все четыре суммы и проходит; суммы также не ловят перестановку значений между строками (нет дайджеста). | Добавить `COUNT`/`SUM(IS NULL)` по текстовым колонкам и/или per-row hash (например, `SUM(crc32(id,k,c,pad))`), сверять; для маленьких таблиц — `EXCEPT`. |
| m9 | `lib/duckdb_io.py:47-65` | `decimal` → `DOUBLE` — молчаливая потеря точности; комментарий обещает «unexpected → VARCHAR, суммы упадут громко», но decimal/float в маппинге есть, а суммы по ним не считаются. Для фикстуры int/char не проявляется. | `decimal` → `DECIMAL(38, ...)` или `VARCHAR`; добавить контрольные суммы по всем числовым колонкам или проверять `typeof`. |
| m10 | `prepare_data.sh:261-263` | `--raw` без экранирования: таб или перевод строки в тексте ломает TSV (таб — лишние поля, ошибка sniffing; перевод строки — разбиение строки, возможна тихая порча при последней текстовой колонке); число полей в строке не проверяется. Для sysbench-строк (алфавитно-цифровые) не проявляется. | Проверять число полей на строку; экранировать/заменять табы и переводы строк; или использовать `--method ext`/CSV. |
| m11 | `lib/duckdb_io.py:239-257` | В manifest нет `origin` (stand/synthetic) и версии генератора, которых требует план `:511-513`; по манифесту нельзя отличить стендовые данные от синтетики. | Добавить `origin` и `generator` в manifest и `prepare.txt`; печатать в сводке. |
| m12 | `summarize_gpu.py:328-361,553,626-635`; `run_gpu_bench.sh:597-600` | Мелочи сводки: при пустой базе печатается `0.00x` вместо «—»; заголовки «Ускорение a→B / a→C» жёстко зашиты при любом `--baseline`; «IQR — разброс … внутри запуска» — на самом деле пул всех проходов; `speedup_queries` и per-query `errors` есть в JSON, но не в `summary.csv/md`; падение `summarize_gpu.py` в launcher — только warning (лейбл остаётся `ok`). | Печатать `—`/`N/A`; брать буквы из `--baseline`; переписать формулировку; добавить поля в CSV/md; падение сводки — в `FAILED`. |
| m13 | `summarize_gpu.py:287-292`; `run_gpu_bench.sh:308` | В режиме `--multi-gpu` печатаются оба взаимоисключающих предупреждения: «one multi-device process» и «split the query set between two processes» (потому что `split` пишется всегда). Проверено на синтетике. | Условие для второго warning — `multi_gpu == 0`; `split` писать только для C1. |
| m14 | `queries/gpu/01_group_by_bucket.sql:12`, `04_join_small.sql:17` | В Q1/Q4 остался `ORDER BY bucket` по алиасу, хотя GROUP BY переписан на выражение именно из-за строгих планировщиков; TODO про `ORDER BY 2` есть только у Q6/Q7. Если движок не разрешает алиасы в ORDER BY, Q1/Q4 упадут, а не «адаптируются». | Либо `ORDER BY` выражением/номером везде, либо явно записать, что алиасы в ORDER BY поддержаны; добавить в TODO Q1/Q4. |
| m15 | `run_gpu_bench.sh:503-511` | Разбиение `halves` может положить все тяжёлые запросы (Q5/Q6/Q8) на одну карту; какое разбиение фактически было — не пишется в meta (только в `run.log`), поэтому wall-clock C нельзя интерпретировать. | Писать `list0`/`list1` в meta; предупреждать о дисбалансе (сумма медиан по половинам); по умолчанию interleave. |
| m16 | `check_env.sh:341-350` | Скрипт заявлен «read-only» (`:4`), но создаёт `data/` и `artifacts/` (`mkdir -p`) и печатает `[ ok ] data dir`. Проверено: до запуска каталогов нет, после — есть. | Не создавать каталоги в preflight; проверять `-d`/`-w`; создание — отдельным `--prepare-dirs`. |
| m17 | `lib/gpu_common.sh:109-111`, `check_env.sh:266-277` | `gpu_compute_apps` глотает ошибку nvidia-smi (`|| true`): если запрос не удался, вывод пуст и check_env скажет «no process on the devices» (ложно-зелёный). Классификация брокера — по подстрокам имени (`vllm`, `qengine`, `gpustack`), процесс `python` будет назван «foreign», но это только текст. | Различать «пусто» и «ошибка запроса»; при ошибке — fail; список процессов брокера держать в конфиге/по pid, а не по имени. |
| m18 | `run_gpu_bench.sh:443-462`, `lib/duckdb_io.py` | Таймаута бэкенда нет: `GPU_BENCH_QUERY_TIMEOUT_S` только передаётся, reference-бэкенд его игнорирует, `timeout` в launcher не используется; зависший запрос вешает блок. | Обернуть вызов бэкенда в `timeout` (общий дедлайн) и реализовать per-query timeout в эталонном бэкенде. |
| m19 | `lib/gpu_common.sh:21-24`, `prepare_data.sh:52`, `queries/` | `sbtest8` экспортируется, требуется `gpu_require_data` и check_env, но ни один из 8 запросов его не использует (grep `sbtest8` по `queries/` пуст) — лишние ~120 МБ и время выгрузки. | Либо использовать в X1 (план), либо не требовать/не экспортировать по умолчанию. |

## Матрица плана

| Пункт плана | Где в плане | Статус в харнессе | Комментарий |
|---|---|---|---|
| A (стенд) | §6.1 | есть | `config a`, `lib/query_runner.py` (тот же код, что в CPU-харнессе, отличается только комментариями и дефолтом `repeats` 5→3) |
| A′ (внешний CPU) | §6.1, §4.6 | частично | `--backend duckdb` даёт A′ в слотах b/c, но несовместим с настоящим B в одном блоке (B1) |
| B (1 GPU) | §6.1 | есть | `config b` |
| C (1 процесс, 2 GPU) | §6.1 | нет | только `--multi-gpu`; бэкенда нет, проверки обеих карт нет |
| C1 (2 процесса) | §6.1 | есть, но называется C | M12 |
| C2 (шардирование) | §6.1 | нет | — |
| A″ (`gpu_execution=false`) | §4.6 | нет | опция плана |
| X1–X5, D1 | §8.2 | нет | P2 |
| Gate 0 (доступ, карты, резервация, topo, io_uring/O_DIRECT) | §14.2 | частично | карты/диск/драйвер есть; резервация, topo, io_uring, O_DIRECT, throttle — нет (M16, m3) |
| Gate 1 (данные) | §14.3 | частично | суммы/sha256 пишутся; `checks.tsv` не гейтится, CDC не заморожен, `origin` нет (M5, m11) |
| Gate 2 (GPU исполнял) | §14.4 | нет | B3 |
| Gate 3 (методика: калибровка, T) | §14.5 | нет | M11 |
| cold/warm/hot | §8.5 | нет | M10 |
| 5 пар, Δ, IQR(Δ), T | §9.7 | нет | M11 |
| Энергия Дж/запрос | §9.3 | нет | m3 |
| Per-card utilization | §10.4 | нет | M13 |
| Transfer bytes / PCIe / effective_bw | §9.2 | нет | m2 |
| `env/<label>/` (topo, throttle, effective config) | §15.1 | частично | per-run `host-info.txt`/`gpu-info.txt` есть; остального нет |
| `configs/`, `queries/heavy`, `run_two_gpu.sh`, `calibration/`, `tests/smoke.sh`, `measurement-protocol`, `NDA.md` | §14.1, §17.2 | нет | P2 |
| Инварианты threads=8, memory=8GB | §6.2 | нет | M17 |

## Что проверено и подтвердилось

- **SQL-копии.** `queries/cpu/*.sql` байт-в-байт совпадают с `git show HEAD:bench/queries/*.sql` (коммит `28503be`), 8/8; `queries/cpu.sha256` сходится. Рабочее дерево `cdc-bench-infra` параллельно правится: на момент проверки `03_order_by_k.sql` в рабочем дереве уже отличался от HEAD (только комментарии и однострочная запись), копия в GPU-репо соответствует HEAD.
- **Семантика запросов.** На DuckDB 2.0.1 все 8 пар `cpu/`↔`gpu/` дали одинаковые результаты на синтетических `sbtest1..8` (2000 строк): Q1 100 строк, Q2 1, Q3 20, Q4 16, Q5 1, Q6 10, Q7 5, Q8 1 — совпало по значениям.
- **Каркас запускается без GPU.** `bash dry_run.sh --no-plans` → `== OK: 0 warning(s)`; `bash -n` 9 скриптов, `py_compile` 5 файлов; `--help` и неизвестная опция дают rc=2; shellcheck — только советовательные SC2337/SC2048/SC2221/SC2222.
- **Заглушка честно отказывается.** `backends/gpu_stub.sh` с полным окружением — rc=3 и текст контракта; `GPU_BENCH_DRY_RUN=1` — rc=0. `backends/duckdb_parquet.sh` без модуля duckdb — rc=3 с внятным сообщением.
- **B-путь работает end-to-end офлайн.** С поддельным `nvidia-smi` и `--backend duckdb`: `run_gpu_bench.sh --config b` пишет `raw/queries-b.csv` по контракту, `meta.json`, `events.jsonl`, `run.log`, `gpu-info.txt`, `host-info.txt` и `summary.md/csv/json`; заголовок CSV ровно 11 колонок; `--no-collect` корректно отключает сэмплер.
- **Неполный CSV ловится на уровне прогона.** Бэкенд, записавший 2 строки при ожидании 4, даёт `warning: only 2 measured row(s) ...`, `status: failed` в meta и rc=1 у блока — но сводка всё равно строится (M3).
- **Экспорт данных работает на ASCII.** Офлайн `export → verify → manifest → compare` на синтетическом TSV: суммы сошлись; при подмене суммы `compare` вернул 1 и записал `mismatch`; `verify`+`compare` читают manifest/control с заголовками (проверено прямым вызовом `duckdb_io.py`; `prepare_data.sh --verify-only` целиком не запускался — нужен стенд).
- **Сводка считает медиану/IQR/p95 корректно по своему определению** (линейная интерполяция, как у numpy), per-query таблица соответствует входным значениям; предупреждения про отсутствие baseline, `cpu-reference`, нулевой transfer и multi-gpu печатаются.
- **A-раннер — тот же измерительный код,** что в `bench/remote/run_queries.py` (diff: только комментарии и дефолт `repeats` 5→3), поэтому A методологически сравнима с CPU-серией.
- **Гигиена.** Пароль не уходит в argv (`docker exec -e BENCH_DB_PASSWORD`), IPv4-литералов нет, `dry_run.sh` проходит; `meta.json` не содержит пароля. (Но `--method ext` печатает DSN при ошибке — M19.)
- **C two-process действительно запускает два бэкенда** с разными `CUDA_VISIBLE_DEVICES`, отдельными CSV и половинами набора (для чётного числа запросов), а сводка предупреждает, что каждый запрос шёл на одной карте.

## Что осталось проверить на живой машине

1. **Sirius-бэкенд** (его нет): `INSTALL sirius`, `sirius_status()`, `enable_duckdb_fallback=false`, `pin_table`, `transfer_ms` и `SIRIUS_WRITE_EFFECTIVE_CONFIG=1` — всё, что делает B и C настоящими GPU-конфигурациями.
2. **A на стенде:** `query_runner` через клиент → реплика → `ha_duckdb.so`; фактические медианы на 8×1M (в плане уже есть числа, но их надо воспроизвести в артефактах этого харнесса).
3. **`nvidia-smi dmon` на драйвере 570+ и 3090:** имена колонок, шапка `-o DT`, буферизация, `mtemp` (на 3090 может быть N/A), поведение `stdbuf`.
4. **sysstat на homelab:** версия ≥12 и реальные JSON-файлы (после правки M8); проверить, что `cpu-metrics.csv` заполняется и `iowait` появляется.
5. **Брокер:** `gpu_status`/`gpu_queue_status` до/после окна, резервация и её TTL, `nvidia-smi --query-compute-apps` при `loaded:false` — подтвердить, что check_env без правки M16 даёт ложный зелёный.
6. **Тепло/питание:** температуры и throttle на реальном блоке, энергия на запрос; power limit не трогать.
7. **Реальные пары:** 5 прогонов, IQR/CV, шум; сравнить с локальной калибровкой (5,5× разброс из `docs/measurements-local.md`).

## Приоритеты

1. **B2** — пересечение наборов и запрет 0-медиан: самое дешёвое исправление, без него любые числа опасны.
2. **B1** — A′ как отдельная база (второй лейбл или второй бэкенд) и печать базы сравнения.
3. **B3** — контракт с `engine-status.json` и гейт «GPU исполнял»; без Sirius-бэкенда это заготовка, но проверять fallback надо с первого дня.
4. **M5–M7** — чтение `checks.tsv`, `CHAR_LENGTH`/`strlen`, `--default-character-set=utf8mb4`; после этого данные можно считать замороженными.
5. **M8–M9** — починить `mpstat`/`iostat` и окно; иначе разговоры про iowait/диск — фантазия.
6. **M12–M15** — разделить C1/C2/C-multi, per-card utilization, `--gpus` и пустой шард.
7. **M1–M3** — валидация CSV, warmup, упавшие прогоны.
8. **M4, M10, M11, M16–M20** — сверка результатов, cache-режимы, статистика, резервация, инварианты, пути, ext, варианты запросов.

## Приложение: как воспроизвести ключевые проверки

```bash
# 1. Каркас без GPU
bash dry_run.sh --no-plans

# 2. Shellcheck
docker run --rm -v "$PWD":/mnt -w /mnt koalaman/shellcheck:stable -S warning \
  check_env.sh prepare_data.sh run_gpu_bench.sh collect_gpu.sh dry_run.sh lib/*.sh backends/*.sh

# 3. Семантика CPU/GPU на DuckDB (любая синтетическая фикстура sbtest1..8)
python3 - <<'PY'
import duckdb, glob, os
c = duckdb.connect()
# ... CREATE TABLE sbtest1..8 ...
# для каждого файла: убрать комментарии, выполнить cpu- и gpu-вариант, сравнить sorted(rows)
PY

# 4. Единицы LENGTH
python3 -c "import duckdb; print(duckdb.sql(\"select length('é'), strlen('é')\").fetchall())"
docker exec <mariadb> mariadb -uroot -p... -N -B \
  -e "SELECT LENGTH(_utf8mb4'é'), CHAR_LENGTH(_utf8mb4'é')"

# 5. sysstat: iostat с загрузки и ключ mpstat
docker run --rm --entrypoint sh cdc-bench/client:local -c \
  'iostat -o JSON -x 1 1 > /tmp/a.json; dd if=/dev/zero of=/tmp/f bs=1M count=200 conv=fsync; \
   iostat -o JSON -x 1 1 > /tmp/b.json; python3 -c "...сравнить util..."'
mpstat -o JSON -u -P ALL 1 1 | python3 lib/sysstat_csv.py --tool mpstat --epoch 1 --out /tmp/x.csv

# 6. C с одним запросом и с --gpus 2,3 (поддельный nvidia-smi с 4 картами)
run_gpu_bench.sh --config c --queries 08_scan_columns --dry-run
run_gpu_bench.sh --config c --gpus 2,3 --dry-run
```

**Статус репозитория, на который смотрело ревью:** `liqlos/duckdb-gpu-bench` @ `ae25a92`; в `cdc-bench-infra` этот отчёт — единственное изменение, сделанное ревью.

## Ревью локального стенда (`local/`)

> Источник: `docs/reviews/local-stand-review.md`

- Дата: 2026-12-14
- Ревьюер: `rev-local` (субагент, код не правил, ничего не коммитил)
- HEAD: `28503be` (main). В рабочем дереве есть незакоммиченные правки других агентов (`bench/`, другие `docs/reviews/`) — их я не трогал.
- Объект: `local/compose.yaml`, `local/images/mariadb/{Dockerfile,entrypoint.sh}`, `local/images/client/Dockerfile`, `local/{up,down,reset,status,check-routing}.sh`, `local/config/*`, `local/.gitignore`, `.env`/`secrets.yml`/`runtime` (сгенерированные), `local/README.md`.
- Метод: статическое чтение; `docker compose config`; `shellcheck` в одноразовом контейнере; **read-only** инспекция уже поднятого локального стенда на Docker Desktop (не homelab); SQL-эксперименты; репродукции в копиях из `git archive HEAD` в `/tmp`. На homelab ничего не запускалось, стенд не перезапускался, пароли не менялись.
- Проверка живого стенда: контейнеры `cdc-bench-*` подняты ~2 часа, режим `analytics` (движок DuckDB 2.0, CDC-модуля нет), это соответствует документации для пустого `local/artifacts/`. В ProxySQL добавлены только строки digest от моих `SELECT`-проб.

## 0. Сводка

| ID | Severity | Где | Суть |
|---|---|---|---|
| B1 | **blocker** | `.gitignore:15`, `local/config/99-local-*.cnf`, `local/up.sh:239-240` | двух конфигов первого запуска нет в git → свежий клон не поднимает стенд |
| D1 | major | `local/reset.sh:5-6`, `local/down.sh:11` | `reset.sh --context` сносит тома на локальном демоне, а поднимает удалённый |
| D2 | major | `local/up.sh:27-28`, `local/README.md:335-339`, `local/compose.yaml:29-30,54-56,69,83` | `--context` не работает с bind-mount'ами, если путь на демоне другой; README это рекламирует |
| D3 | major | `local/reset.sh:1-6`, `local/up.sh:235-258,429` | reset не «с нуля»: сохраняет `.env`, `secrets.yml`, TLS, `runtime`, `artifacts` |
| D4 | major | `local/compose.yaml:29,54`, `local/up.sh:273-306`, `ansible/playbooks/local.yml` | настройки Ansible лежат в слое контейнера и теряются при пересоздании; источник молча остаётся без binlog |
| D5 | major | `local/compose.yaml:1,22,47,65,74,99`, `local/up.sh:159` | фиксированные project/container/network + лок на каталог: два worktree делят один стенд и тома |
| D6 | minor | `local/down.sh:5-10` | `--purge` неявно удаляет и тома |
| D7 | minor | `local/down.sh:21-25` | `down --volumes` неатомарен и без подтверждения/бэкапа |
| D8 | minor | `local/compose.yaml` (нет `stop_grace_period`) | дефолтные 10 с до SIGKILL для MariaDB/DuckDB |
| S1 | major | `local/` (нет `.dockerignore`), `local/compose.yaml:16-19,35-41` | `.env`, `secrets.yml`, `runtime/tls/*key*`, `runtime/init/*.sql`, `runtime/client-work/bench/*.cnf` уходят в build-контекст |
| S2 | major | `local/config/*-init.sql.tmpl:2-10`, `local/up.sh:172-185,325-350,429-436` | `.env` неатомарен и не мигрируется; `CREATE USER IF NOT EXISTS` не меняет пароли; `secrets.yml` пишется после гейта → ротация пароля клинит стенд |
| S3 | minor | `local/compose.yaml:30,55`, `local/images/mariadb/entrypoint.sh:18-24` | приватный ключ CA попадает в оба контейнера БД |
| S4 | minor | `local/up.sh:332-333,345-346`, `local/status.sh:199-204`, `local/check-routing.sh:26-32` | пароль в argv docker CLI (`-e MYSQL_PWD=...`) |
| S5 | minor | `local/up.sh:86-94`, `local/.gitignore:1-6` | `.env.XXXXXX` при сбое остаётся с секретами и не игнорируется git |
| P1 | major | `local/compose.yaml:25-26,50-51,79-81` | все порты, включая admin ProxySQL 16032, слушают `0.0.0.0`/`[::]` |
| P2 | minor | `local/config/proxysql.cnf.tmpl:6`, `local/compose.yaml:97-99` | admin 6032 на 0.0.0.0 внутри сети; сеть фиксированная и не `internal` |
| P3 | minor | `local/status.sh:188-194`, `local/config/99-local-replica.cnf` | `have_ssl=YES` при `@@ssl_cert IS NULL` — не проверка TLS |
| R1 | major | `local/up.sh:158-170`; `down.sh`, `reset.sh`, `status.sh`, `check-routing.sh` | лок только в up.sh и только на каталог; down/reset/check не блокируются |
| R2 | minor | `local/up.sh:163-169` | fallback-лок на macOS остаётся после SIGKILL, без PID/stale-детекта |
| R3 | major | `local/up.sh:323,345,350`, `local/config/proxysql-apply.sql.tmpl:1,9,21`, `local/check-routing.sh:40` | повторный up.sh рвёт соединения и обнуляет статистику ProxySQL — посреди замера |
| H1 | major | `local/compose.yaml:3-8,85-89`, `local/up.sh:308-321` | healthcheck = liveness (`ping`), не readiness; proxysql зависит от него |
| I1 | major | `local/up.sh:204-220,230-233` | неудачный `--pair` записывает `REPLICA_TARGET=analytics-pair` в `.env`, после чего любой обычный `up.sh` падает |
| I2 | minor | `local/up.sh:239-240,268-271,429-436` | каждый запуск перезаписывает runtime-конфиги и `secrets.yml` |
| I3 | minor | `local/up.sh:189-192,273-292` | нет проверки соответствия `MARIADB_VERSION`/`MARIADB_PACKAGE_VERSION` и версии после старта |
| X1 | major | `local/config/*-init.sql.tmpl` vs `ansible/roles/mariadb/tasks/users.yml:22` | локально пользователи не обновляются (`CREATE IF NOT EXISTS`), в роли — `update_password: always` |
| X2 | minor | `local/up.sh:242-258`, `ansible/group_vars/local.yml:10,21` | локальный TLS мимо ролей; `common_stage_tls=false`, проверка `provided` не выполняется |
| X3 | minor | `local/config/replica-init.sql.tmpl:8-10` | placeholder `sbtest3 (id,k)` не совпадает со схемой sysbench; маршрутный гейт проходит на 1 строке |
| X4 | major | `local/config/proxysql*.tmpl`, `ansible/roles/proxysql/*` | правило маршрутизации существует в 4 видах; локальное применённое — чувствительно к пробелам; в ansible SQL теряет `\s` |
| X5 | minor | `local/config/99-local-*.cnf` vs `ansible/roles/mariadb/templates/*.j2` | дублирование конфигов; файлы ролей живут в контейнере, а не на хосте |
| X6 | major | `ansible/playbooks/local.yml:72-75,97-104`, `local/up.sh:459,469` | в pair-режиме `local.yml` без `-e local_cdc_available=true` вообще не включает CDC, хотя up.sh обещает обратное |
| M1 | minor | `local/down.sh:12`, `local/up.sh:440-442`, `local/README.md:7-12,281`, `docs/local-stand.md:498` | неверные подсказки/документация: `127.0.0.1`, «admin/admin», digest vs raw |
| M2 | minor | `local/down.sh:27`, `local/.gitignore`, `scripts/check-secrets.sh:27` | `--purge` чистит мёртвый тег и не чистит `-pair`; pair-артефакты не в ignore; скан пропускает файлы >2 МБ |
| M3 | minor | `.github/workflows/ci.yml:60-73`, `tests/compose.sh` | CI не шеллчекает `local/*.sh`; smoke не проверяет up/down/reset и ссылки на нетрекаемые файлы |

Severity: `blocker` — стенд не воспроизводится; `major` — потеря данных/неверные замеры/тихая поломка; `minor` — риск/UX/документация.

## 1. Блокер: свежий клон не поднимает стенд

**B1. `local/config/99-local-source.cnf` и `local/config/99-local-replica.cnf` не отслеживаются git.**

- Где: `.gitignore:15` (`*.cnf`), `local/up.sh:239-240` (`cp config/99-local-source.cnf runtime/config/...`, `cp config/99-local-replica.cnf ...`), `local/.gitignore:1-6`.
- Что не так: оба файла лежат в рабочем дереве, но игнорируются корневым `*.cnf`; `git ls-files local/config` содержит только четыре `.tmpl`. `up.sh` работает под `set -euo pipefail`, поэтому первый же `cp` завершает его до Docker.
- Доказательство: `git check-ignore -v local/config/99-local-source.cnf` → `.gitignore:15:*.cnf`; `git archive HEAD local | tar -x` + `bash up.sh` (в `/tmp`) → `cp: config/99-local-source.cnf: No such file or directory`, `exit=1`; при этом `.env` уже создан. Это же замечание было в `docs/reviews/2026-12-13-pre-bench-review.md` (L1) и осталось открытым.
- Как исправить: переименовать в `99-local-source.cnf.tmpl`/`99-local-replica.cnf.tmpl` (шаблоны без подстановок) и копировать в runtime, либо добавить в `.gitignore` точечные исключения `!local/config/99-local-*.cnf`; добавить тест, что каждый файл, который `up.sh` копирует из `config/`, есть в `git ls-files`.

## 2. Данные: где их можно потерять

**D1. `reset.sh --context` сносит не тот стенд.**

- Где: `local/reset.sh:5-6` (`"$DIR/down.sh" --volumes` и `"$DIR/up.sh" "$@"`), `local/down.sh:11` (`--context` разбирается только в down.sh), `local/up.sh:14,41-46`.
- Что не так: `--context` уходит только в `up.sh`. `down.sh` без аргумента смотрит на `DOCKER_CONTEXT` из окружения, которого нет, — то есть на локальный демон. С `./local/reset.sh --context homelab` будут удалены тома **локального** демона, а поднимется удалённый стенд; если локального стенда нет — `down` тихо ничего не сделает, а на homelab останутся старые тома, то есть reset фактически не сработает. `status.sh` и `check-routing.sh` вообще не разбирают аргументы (`status.sh:5-9`, `check-routing.sh:8-12`) и молча игнорируют `--context`.
- Доказательство: симуляция в копии из `git archive HEAD` с заглушками `docker`/`up.sh`: `down.sh` вызвал `docker compose -f compose.yaml down --volumes --remove-orphans` (без `--context`), а `up.sh` получил `--context homelab`. Это не homelab и не реальный Docker — только проверка проброса аргумента; вывод приложен в §14.
- Как исправить: вынести разбор `--context` в общий `local/lib.sh`; `reset.sh` передавать те же аргументы в `down.sh`; записывать выбранный контекст в состояние (`.env`/`runtime/context`) при up.sh и читать его в down/status/check; перед `down --volumes` печатать `docker context show` и требовать `--yes`.

**D2. `--context` несовместим с bind-mount'ами, если абсолютный путь на демоне другой.**

- Где: `local/compose.yaml:29-30,54-56,69,83` (`./runtime/...`, `./artifacts`), `local/up.sh:27-28` (реклама `--context`), `local/README.md:335-339`, `docs/local-stand.md:120-124`.
- Что не так: compose резолвит source bind-mount'ов в абсолютные пути **на control-хосте** и отдаёт их демону; демон монтирует эти пути из своей файловой системы. `docker compose config` на этой машине показывает `/Users/aleksei/Projects/.../local/runtime/...`. С `--context homelab` build-контекст действительно передаётся по сети, а bind-mount'ы указывают на путь macOS; Docker создаст на homelab пустые каталоги по этому пути, и стенд либо не стартует (конфиг/сертификаты — каталог), либо работает без TLS/артефактов. Корректно только если клон лежит на homelab по тому же абсолютному пути. README говорит «build context передаётся с хоста», что верно только для build.
- Доказательство: вывод `docker compose config` (§14), в нём абсолютные пути; `docker context ls` на этой машине не содержит `homelab` (только `default`, `desktop-linux`), поэтому живой удалённый прогон не выполнялся.
- Как исправить: либо запускать `up.sh` из клона на целевом хосте (README сделать это основным путём, а `--context` — только для сборки), либо вводить переменную `STAND_ROOT` и compose-override с путями целевого хоста, либо перейти с bind-mount'ов на named volumes + Docker configs; добавить в up.sh проверку `test -f` для всех bind-источников на демоне (через `docker run`/`docker exec` или заранее) и понятную ошибку.

**D3. `reset.sh` не «с нуля» и не лечит типовые поломки.**

- Где: `local/reset.sh:1-6` (комментарий «Recreate the containers and their data volumes from scratch»), `local/up.sh:235-258` (TLS создаётся только если нет `server-cert.pem`), `local/up.sh:429-436` (secrets.yml), `local/.gitignore:1-6` (`artifacts/` и `runtime/` игнорируются).
- Что не так: reset = `down --volumes` + `up`. Он сохраняет `local/.env`, `local/secrets.yml`, `runtime/tls` (CA и сертификаты), `runtime/config`, `local/artifacts/*.so`. Поэтому он не помогает при: испорченном/устаревшем `.env`, просроченных/неверных сертификатах, «плохом» `.so` в `artifacts/` (entrypoint кладёт его поверх плагина образа — pair/engine может не загрузиться), ручной правке runtime-конфигов. При этом README/док обещают «recreate ... from scratch».
- Доказательство: код; в живом стенде `runtime/tls/*` и `runtime` существуют и переживают down/up (данные в томах, конфиги — на хосте).
- Как исправить: добавить `reset.sh --hard` (удалить `runtime/`, `artifacts/*.so`, перегенерировать TLS; `.env` — только по явному `--rotate`) или переименовать в `recreate` и описать точный охват; в `--volumes` печатать, что именно удаляется, и требовать подтверждения; добавить проверку `local/artifacts/*.so` при старте (сейчас только warning).

**D4. Настройки Ansible живут в слое контейнера и теряются при пересоздании; источник молча остаётся без binlog.**

- Где: `local/compose.yaml:29,54` (монтируются только `99-local-*.cnf`), `local/up.sh:273-306` (`compose build` + `compose up -d`; в pair-режиме `--force-recreate replica`), роли `ansible/roles/mariadb/templates/99-cdc-source.cnf.j2`, `97-replica-base.cnf.j2`, `ansible/roles/cdc_plugin/templates/z90-duckdb-cdc.cnf.j2`, `ansible/roles/cdc_plugin/tasks/snapshot.yml:169-175` (`/srv/cdc-bench/cdc-snapshot.done`).
- Что не так: Ansible пишет `99-cdc-source.cnf` (server-id, log-bin, ROW/FULL/CRC32, ssl-*), `97-replica-base.cnf`, `z90-duckdb-cdc.cnf`, `99-duckdb-tuning.cnf`, маркер snapshot и spool CDC **внутрь контейнера**. Любой перезапуск, пересоздавший контейнер (изменился image id после `compose build`/`up -d`, или pair-режим `up.sh --pair` делает force-recreate), оставляет данные в томе, но стирает всё это. Источник стартует с `log_bin=0` и без TLS, CDC выключен/ошибка; `up.sh` при этом печатает «local stand is up» и не проверяет `log_bin`/`have_ssl`/`DUCKDB_CDC`.
- Доказательство: в живом контейнере `cdc-bench-source` есть `/etc/mysql/mariadb.conf.d/99-cdc-source.cnf` (я его прочитал; файла нет на хосте — `docker inspect` показывает только mount `99-local.cnf` и `runtime/tls`). `status.sh` выводит `log_bin=1`/`have_ssl=YES` именно из этого файла. `docs/local-stand.md:501` само признаёт потерю настроек после down/up, но защиты нет.
- Как исправить: складывать ansible-конфиги в `runtime/mariadb.conf.d/` на хосте и монтировать каталог целиком (`/etc/mysql/mariadb.conf.d/`), либо в named volume; в up.sh после старта проверять `SELECT @@log_bin, @@have_ssl` и статус `DUCKDB%` и падать при несоответствии ожидаемому режиму; warning, что после пересоздания нужно прогнать `local.yml`, недостаточно.

**D5. Один стенд на все worktree: фиксированные имена и лок на каталог.**

- Где: `local/compose.yaml:1` (`name: cdc-bench`), `:22,47,65,74` (`container_name: cdc-bench-*`), `:99` (`name: cdc-bench-net`), `local/up.sh:159` (`LOCKFILE="$DIR/.up.lock"`).
- Что не так: project name, имена контейнеров и сеть глобальны для демона, а flock лежит в каталоге конкретного клона. Два worktree/клона на одном homelab получают один и тот же проект: контейнеры и тома общие, локи не пересекаются. Второй `up.sh` либо упадёт на конфликте имён, либо пересоздаст контейнеры первого (у них другой `com.docker.compose.project.config_files`), а `down --volumes` из любого клона удалит **общие** тома. Это особенно вероятно при параллельной работе нескольких клонов/агентов (worktree) на одном демоне.
- Доказательство: `docker compose config` (project `cdc-bench`, container names, network `cdc-bench-net`); `flock`/lockdir создаётся в `$DIR` (up.sh:159-169); `docker network inspect cdc-bench-net` показывает общий bridge.
- Как исправить: параметризовать проект (`name: cdc-bench-${COMPOSE_PROJECT_NAME:-local}` или `-p` в скриптах), убрать `container_name`, генерировать уникальные имена томов; лок держать по ключу проекта вне каталога клона (например `/tmp/cdc-bench-<project>.lock`) или на демоне; явно документировать «один стенд на демон» и запрещать параллельные клоны.

**D6-D8 (minor).** `down.sh --purge` (`down.sh:5-10`) неявно ставит `VOLUMES=1` и удаляет тома, хотя README (`local/README.md:49-51`) про `--purge` не говорит, а help — это первые строки скрипта; пользователь, желающий почистить образы, теряет bench-данные. `down.sh:21-25` удаляет тома по одному, без подтверждения и бэкапа: прерывание оставляет часть томов (source свежий, replica старый) — стенд несогласован. В `compose.yaml` нет `stop_grace_period`; `docker inspect` показывает `StopTimeout=None` (дефолт 10 с) — для 512M InnoDB + DuckDB checkpoint + CDC spool это мало, SIGKILL может потребовать crash recovery (и, для DuckDB-файлов, риск повреждения). Исправить: `--purge` = только образы (или `--nuke` + подтверждение), `--yes`, `stop_grace_period: 60s` (и `docker compose stop -t 60`), по возможности дампить/чекпоинтить перед удалением.

## 3. Секреты и права

**S1. Нет `.dockerignore`: секреты и приватные ключи уходят в build-контекст.**

- Где: `local/compose.yaml:16-19,35-41,61-63` (`context: .`), `local/up.sh:273-292` (сборка при каждом запуске без `--no-build`), `.env`, `secrets.yml`, `runtime/`.
- Что не так: контекст — весь `local/`. В нём лежат: `.env` (4 пароля), `secrets.yml` (те же пароли), `runtime/init/source.sql` и `replica.sql` (пароли в `IDENTIFIED BY`), `runtime/proxysql/proxysql.cnf` (admin/monitor/app), `runtime/tls/ca-key.pem` и `server-key.pem`, `runtime/client-work/bench/source.cnf` и `replica.cnf` (пароли, mode 600), `artifacts/*.so`, результаты bench. В слои они не попадают (Dockerfile не COPY'ит их), но при каждом `build` уходят демону целиком; с `--context` — по сети на homelab и в его временные каталоги/кэш; доступ к демону уже означает доступ к этим данным. Плюс копирование сотен мегабайт pair-артефактов и bench-результатов на каждый `up.sh`. Это L2 из pre-bench review — не исправлено.
- Доказательство: `find . -name .dockerignore` пусто; `docker compose config` показывает `context: /Users/.../local`; в `runtime/client-work/bench/source.cnf` и `replica.cnf` есть `password=` (значения не печатаю), они существуют одновременно с `.env`; `runtime` содержит 22 файла.
- Как исправить: `local/.dockerignore` с allowlist (`*`, `!images/`, `!images/mariadb/entrypoint.sh`, `!images/mariadb/duckdb-pair/`) или denylist (`.env`, `secrets.yml`, `runtime/`, `artifacts/`, `config/*.cnf`, `.up.lock*`, `*.md`); для клиента контекст `images/client` (там нет файлов), для pair — контекст `images/mariadb` (entrypoint + pair), чтобы не тащить весь `local/`; добавить CI-проверку отсутствия `.env` в контексте (например, тест, что `.dockerignore` содержит `.env` и `secrets.yml`).

**S2. `.env` неатомарен и не мигрируется; `CREATE USER IF NOT EXISTS` не меняет пароли; `secrets.yml` пишется после гейта → ротация пароля клинит стенд.**

- Где: `local/up.sh:172-185` (`{ ... } > .env` при отсутствии), `:192` (`set -a; . ./.env`), `:261-264` (sed), `:325-327` (init SQL), `:344-346` (apply.sql), `:350` (`check-routing.sh`), `:429-436` (`secrets.yml` в самом конце); `local/config/source-init.sql.tmpl:2-10`, `local/config/replica-init.sql.tmpl:2-10`; для сравнения `ansible/roles/mariadb/tasks/users.yml:22` (`update_password: always`).
- Что не так:
  - `.env` пишется in-place (`> .env`) без temp+mv и trap; при сбое (диск, Ctrl-C) остаётся усечённый файл, а guard `[ ! -f .env ]` больше никогда его не перегенерирует. Нет проверки, что все 4 ключа есть и непустые; `set -u` упадёт на рендере, пустое значение даст пустой пароль.
  - init SQL создаёт пользователей только `CREATE USER IF NOT EXISTS ... IDENTIFIED BY` и нигде не делает `ALTER USER`; если `.env` изменился (вручную, при переносе с другой машины, после удаления), БД сохраняет старый пароль, а ProxySQL (`apply.sql:9-13`) получает новый из `.env`.
  - `secrets.yml` — производная копия `.env`, но пишется **после** `check-routing.sh`. При ротации `BENCH_PASSWORD`/`MONITOR_PASSWORD`/`CDC_PASSWORD` up.sh перерендерит SQL (no-op для БД), обновит ProxySQL, затем упадёт на аутентификации бэкенда → `secrets.yml` останется старым; `local.yml` потом вернёт БД к старым паролям из `secrets.yml` — согласованного пути нет. Для `MONITOR_PASSWORD` мониторинг ProxySQL может увести бэкенды в OFFLINE; для `CDC_PASSWORD` z90 вообще рендерит только `local.yml`.
  - Удаление `.env` (единственный способ перегенерации) запускает ту же спираль: новые пароли в ProxySQL и init SQL (no-op), старые в БД; лечится только `down --volumes` (потеря данных) или ручным `ALTER USER`. Документация при этом называет init SQL идемпотентным (`docs/local-stand.md:107`).
- Доказательство: код; в живом стенде `.env` и `secrets.yml` согласованы (обе 600, значения не печатал). Ротацию на живом стенде **не проверял** — не менял пароли; вывод из кода и из порядка операций. `ansible`-путь уже умеет `ALTER USER` (`users.sql.j2:6-7`, `mysql_user`), локальный — нет.
- Как исправить: (1) писать `.env` через `mktemp`+`mv` с trap и проверкой; (2) проверять наличие/длину/непустоту всех ключей при каждом старте и падать с внятным сообщением; (3) после `CREATE USER IF NOT EXISTS` добавлять `ALTER USER ... IDENTIFIED BY` для всех аккаунтов (и включить `REQUIRE SSL` для cdc); (4) писать `secrets.yml` до гейта, атомарно; (5) сделать `--rotate` (обновить БД, ProxySQL, дождаться `SELECT 1` под каждым пользователем, только потом secrets.yml); (6) документировать, что `rm .env` — не путь сброса, и добавить проверку соответствия (попытка логина под app/loader).

**S3-S5 (minor).** S3: `compose.yaml:30,55` монтирует весь `runtime/tls` в оба контейнера, `entrypoint.sh:18-24` копирует всё в `/etc/mysql/tls`; live-подтверждение — в source и replica лежат `ca-key.pem`, `ca.srl`, `server.csr`, `san.ext`. Ключ CA в контейнерах БД не нужен: монтировать только `ca.pem`/`server-cert.pem`/`server-key.pem`, копировать только их, CA-key держать на хосте 600 и не класть в контекст (S1). S4: `up.sh:332-333,345-346`, `status.sh:199-204`, `check-routing.sh:26-32` передают `-e MYSQL_PWD="$..."` в argv `docker compose exec`; pre-bench review L3 считал это закрытым, но секрет ушёл из argv mariadb в argv docker CLI (видно в `ps` на control-хосте). Лечится `--defaults-extra-file` (как в `ansible/roles/proxysql/tasks/apply.yml:34`) или файлом 600 в контейнере. S5: `up.sh:86-94` создаёт `mktemp "$DIR/.env.XXXXXX"`; при сбое/прерывании между sed и mv файл с секретами остаётся в `local/`, а `.gitignore` покрывает только `.env` ( `.env.abc` не матчится), поэтому `git add -A` может его закоммитить. Нужен trap `rm -f "$tmp"` и `local/.env.*` в ignore.

Права проверены и в порядке: `.env` 600, `secrets.yml` 600, `runtime/` 700, `runtime/tls` 700, `ca-key.pem`/`server-key.pem` 600, `ca.pem`/`server-cert.pem` 644; `git check-ignore` подтверждает игнор; `git ls-files` не содержит `.env`/`secrets.yml`/`*.pem`/`runtime`. Это не отменяет S1 (файлы уходят в контекст, а не в git).

## 4. Порты и сеть

**P1. Все порты опубликованы на все интерфейсы, включая admin ProxySQL.**

- Где: `local/compose.yaml:25-26` (`13306:3306`), `:50-51` (`13307:3306`), `:79-81` (`16032:6032`, `16033:6033`); `local/README.md:7-12` утверждает `127.0.0.1:13306`; `docs/local-stand.md:38-41` это признаёт, но порты не исправлены.
- Что не так: live `docker port` показывает `0.0.0.0:...` и `[::]:...` для всех четырёх. На homelab это LAN-доступ к MariaDB напрямую (в обход ProxySQL), к реплике и к **admin-интерфейсу ProxySQL** (полный контроль над маршрутизацией и пользователями). TLS на этих портах не обязателен: ProxySQL `have_ssl=false` (`proxysql.cnf.tmpl:16`), проверки ходят с `--skip-ssl`, `app` не требует SSL, у `bench` — `BINLOG ADMIN`. Пароли лежат в `.env`, который теперь ещё и в build-контексте (S1). В общей сети/на хосте с другими контейнерами это лишняя поверхность.
- Доказательство: live `docker port` (вывод в §14); `docker compose config` не задаёт `host_ip`; `README` и реальность расходятся.
- Как исправить: убрать `ports` совсем — весь документированный доступ идёт через контейнеры (`ansible` — docker connection, bench — client, проверки — `compose exec`); если нужен отладочный доступ с хоста, только `127.0.0.1:...:...`, и никогда не публиковать 16032; admin внутри контейнера перевести на `127.0.0.1:6032` (exec работает и так); добавить `internal: true` для `cdc-bench-net` (исходящая сеть в рантайме не нужна).

**P2 (minor).** `local/config/proxysql.cnf.tmpl:6` ставит `mysql_ifaces="0.0.0.0:6032"` — admin доступен любому контейнеру в общей сети, включая `client` (и чужие контейнеры, если сеть общая); сеть `cdc-bench-net` фиксированная и не `internal` (`compose.yaml:97-99`). Достаточно `127.0.0.1:6032` внутри + `docker exec` снаружи. P3 (minor): `status.sh` печатает `@@have_ssl` как индикатор TLS, но live-реплика отдаёт `have_ssl=YES` при `@@ssl_cert IS NULL` (сертификаты не сконфигурированы) — это флаг сборки/поддержки, а не готовности TLS; проверять `@@ssl_cert`/`@@ssl_key` и реальное TLS-соединение (`Ssl_cipher` непустой).

## 5. Гонки и блокировки

**R1. Лок есть только в up.sh, и он не защищает сам стенд.**

- Где: `local/up.sh:158-170`; `local/down.sh` (нет лока), `local/reset.sh:5-6` (down вне лока, up внутри), `local/status.sh`, `local/check-routing.sh`.
- Что не так: up-vs-up сериализуется (flock; на macOS fallback-каталог) — это сделано правильно. Но `down.sh --volumes`/`reset.sh`/`check-routing.sh` могут работать одновременно с `up.sh` или с замером: down во время init/бенча удаляет тома и контейнеры; reset делает down без лока и только потом берёт его в up; два reset'а могут чередоваться; check-routing удаляет digest-статистику. Плюс лок не совпадает с ресурсом (D5), поэтому не защищает от второго клона.
- Доказательство: код; для reset — симуляция §14; живой стенд я не трогал.
- Как исправить: общий helper лока, брать его в down/reset/status/check (или хотя бы в down/reset); `reset.sh` держать лок на обе операции; перед `down --volumes` проверять активные соединения/процессы sysbench и требовать `--yes`; ключ лока — project name (D5).

**R3. Повторный up.sh посреди замера рвёт соединения и обнуляет статистику ProxySQL.**

- Где: `local/up.sh:323` (`compose restart proxysql` безусловно), `:345-346` (apply.sql), `:350` (`check-routing.sh`), `local/config/proxysql-apply.sql.tmpl:1` (`DELETE FROM stats_mysql_query_digest`), `:2`/`:9`/`:21` (`DELETE FROM mysql_servers/users/query_rules`), `local/check-routing.sh:40` (ещё один `DELETE FROM stats_mysql_query_digest`).
- Что не так: `up.sh --no-build` (документирован как «только перезапустить/переконфигурировать», `local/up.sh:26`) делает restart ProxySQL — все клиентские соединения рвутся, включая sysbench/query-stream; затем удаляются и заново заливаются серверы/пользователи/правила и очищается статистика. Если это случилось во время прогона, числа замера недействительны (клиенты могли умереть, счётчики обнулены). Никакой проверки «стенд занят» нет, хотя `local/README.md:71` обещает защиту от параллельного запуска, а `docs/measurements-local.md` строит на этом выводы. Pre-bench review L6 это отмечал; не исправлено.
- Доказательство: код и порядок вызовов; live-стенд я не перезапускал, чтобы не испортить возможный прогон.
- Как исправить: разделить `up.sh` на `--start` (идемпотентный старт) и `--reconfigure` (осознанно рвёт соединения); не рестартовать proxysql, если бэкенды не пересоздавались (`docker inspect` id/created); применять SQL только при изменении шаблона (hash); `DELETE FROM stats_mysql_query_digest` оставить только в `check-routing --reset`; перед restart проверять `SHOW PROCESSLIST`/процессы sysbench и отказываться без `--force`; в README явно написать, что up.sh не безопасен во время замера.

**R2 (minor).** На macOS fallback `mkdir .up.lock.d` (`up.sh:163-169`) удаляется trap'ом на EXIT (включая INT/TERM), но после SIGKILL/краша остаётся навсегда, без PID и stale-детекта; все последующие up.sh отказываются. На этой машине `flock` есть (Homebrew), но на чистом macOS — нет. Добавить PID-файл, проверку живости PID и `--force-unlock`.

## 6. Здоровье

**H1. Healthcheck — liveness, а не readiness; proxysql зависит от него.**

- Где: `local/compose.yaml:3-8` (`mariadb-admin ping --silent`), `:31`/`:57` (healthcheck), `:85-89` (`depends_on: condition: service_healthy`), `local/up.sh:308-321` (`wait_for` тем же ping).
- Что не так: `mariadb-admin ping` — проверка «процесс отвечает», а не готовности. Live-доказательство: `mariadb-admin ping` с несуществующим пользователем/паролем возвращает **rc=0** (печатает `Access denied`, но статус 0). Значит healthcheck (и `wait_for`) скажет «здоров», даже если root-доступ/пользователи/init SQL/SSL/binlog/плагин DuckDB/CDC сломаны. `proxysql` стартует по `service_healthy` бэкендов, то есть **до** того, как init SQL создаст `app`/`monitor`; up.sh это маскирует безусловным restart'ом ProxySQL (`up.sh:323`), а обычный `docker compose up -d` оставит ProxySQL с ошибками мониторинга/аутентификации. У `proxysql` своего healthcheck нет (live `docker inspect` → `none`), так что после краха proxy compose не знает о его состоянии.
- Доказательство: live `docker inspect` показывает тест `['CMD-SHELL','mariadb-admin ping --silent >/dev/null 2>&1 || exit 1']` и `rc=0` у проб; мой `mariadb-admin ... -unosuch -pwrong ping` → `rc=0` с `Access denied`; `cdc-bench-proxysql` healthcheck отсутствует; source/replica при этом «healthy» 2 часа, у proxysql healthcheck нет.
- Как исправить: readiness-пробы по роли: source — `SELECT @@log_bin, @@binlog_format, @@binlog_row_image, @@binlog_checksum` и `@@ssl_cert IS NOT NULL` (а не `have_ssl`), replica — `information_schema.ENGINES` DuckDB=YES и, в pair-режиме, `DUCKDB_CDC` ACTIVE, proxysql — `SELECT 1` через admin и оба бэкенда ONLINE; отдельный health-пользователь с паролем из файла 600 (не root через socket), `--connect-timeout`; `proxysql` healthcheck и `depends_on` на readiness, а не ping; `up.sh wait_for` — те же проверки, а не ping.

## 7. Идемпотентность up.sh

**I1. Неудачный `--pair` навсегда «залипает» в `.env`.**

- Где: `local/up.sh:204-220` (режим пишется в `.env` на `:212`), `:222-233` (`require_pair_files` на `:231`).
- Что не так: `--pair` сначала сохраняет `REPLICA_TARGET=analytics-pair` в `.env`, и только потом проверяет наличие четырёх артефактов в `local/images/mariadb/duckdb-pair/`. Если их нет (сейчас каталога нет вообще), скрипт выходит с кодом 1, но `.env` уже изменён. Любой следующий `up.sh` без флагов читает `REPLICA_TARGET` из `.env`, снова идёт в pair-ветку и снова падает на `require_pair_files` — до тех пор, пока вручную не передать `--analytics`. Для оператора это выглядит как «стенд сломался после попытки pair».
- Доказательство: репродукция в `/tmp` из `git archive HEAD` (§14): `bash up.sh --pair` → exit 1 (артефактов нет), в `.env` появился `REPLICA_TARGET=analytics-pair`; следующий `bash up.sh` → exit 1 с тем же сообщением.
- Как исправить: валидировать артефакты **до** записи режима в `.env` (сначала `require_pair_files`, потом `set_env_value`), либо откатывать `.env` при ошибке; при старте без флагов, если режим из `.env` невалиден, предлагать `--analytics` и не падать молча; добавить тест на эту последовательность.

**I2-I3 (minor).** `up.sh:239-240` каждый запуск перезаписывает `runtime/config/99-local-*.cnf`, `:268-271` перерендеривает init SQL и proxysql-конфиги, `:429-436` перезаписывает `secrets.yml` — ручные правки/тюнинг теряются без предупреждения. `up.sh:189-192` берёт `MARIADB_VERSION`/`MARIADB_PACKAGE_VERSION` из `.env` без проверки согласованности; после старта версия не сверяется (`status.sh` только печатает). Если в `.env` остался старый пин, тег образа и содержимое разъедутся. Добавить проверку `SELECT @@version` после старта и согласованность тега/пакета.

**Порядок `secrets.yml`** — см. S2 (пишется после `check-routing.sh`).

## 8. Расхождения с ansible-ролями

**X4. Правило ProxySQL существует в четырёх видах; локальное применённое — чувствительно к пробелам, а ansible-вариант в SQL теряет `\s`.**

- Где: `local/config/proxysql.cnf.tmpl:32` (паттерн с `\s`), `local/config/proxysql-apply.sql.tmpl:23` (паттерн с литеральными пробелами), `ansible/roles/proxysql/defaults/main.yml:37` (`\s`), `ansible/roles/proxysql/templates/apply.sql.j2:25` (вставка этого паттерна в SQL), `ansible/roles/proxysql/templates/proxysql.cnf.j2:34`; документация: `local/README.md:281-289`, `docs/local-stand.md:498,535-555`; `bench/queries/03_order_by_k.sql:3-5` (там написано правильно: «ProxySQL matches the raw statement text»).
- Что не так:
  - Локальный стенд **не запускает роль `proxysql`** (в `ansible/inventories/local/hosts.yml` нет хоста proxysql, в `local.yml` нет плея), поэтому AWS-роль и её правило локально не тестируются; у стенда свои шаблоны.
  - `up.sh` применяет `proxysql-apply.sql` последним, и в runtime остаётся правило с **литеральными пробелами** (live `runtime_mysql_query_rules`: `^SELECT (k % 100 AS bucket|k % 1000 AS b,|id,k FROM sbtest[0-9]+ ORDER BY k)`). Это `match_pattern` — regex по **сырому** тексту запроса, а не по digest. Live-проба: запрос с теми же digest_text, но с лишними пробелами (`SELECT    id,k     FROM   sbtest3   ORDER BY k LIMIT 1`) ушёл в hostgroup **10** (source) и вернул строку источника, а точный (`SELECT id,k FROM ...`, один пробел) — в **30** (replica). В `stats_mysql_query_digest` при этом две строки с одинаковым `digest_text` и разными hostgroup — это и есть доказательство, что матчинг идёт по raw, а документация/README врут про digest.
  - В ansible `proxysql_report_pattern` содержит `\s`; он вставляется в SQL как строковый литерал (`apply.sql.j2:25`), а MariaDB в строковых литералах **съедает неизвестный escape**: live `SELECT '^SELECT\s+(a)'` → `^SELECTs+(a)`. То есть роль при первом применении запишет мёртвое правило `^SELECTs+...`; её `verify.yml` должен упасть (и это лучше, чем тихо), но `site.yml` для AWS не пройдёт, а если verify отключить — отчёты уйдут в hostgroup 10. Локальный стенд этой ловушки избежал литеральными пробелами — и именно поэтому локальная проверка не поймала бы ansible-баг.
  - Локальный `proxysql.cnf` с `\s` (tolerant) перекрывается `apply.sql` (intolerant) при каждом up.sh, поэтому «правило терпит любой whitespace» (коммит/README) неверно для фактического состояния.
- Доказательство: live `docker exec ... SELECT '^SELECT\s+(a)'` → `^SELECTs+(a)`; live routing-проба с лишними пробелами → hostgroup 10; `status.sh` показывает применённое правило; `docker exec ... runtime_mysql_query_rules`; `docker compose config`; код ролей.
- Как исправить: один источник правила (общий шаблон/файл), а не четыре копии; в SQL либо экранировать (`\\s`), либо использовать `[[:space:]]+`, либо `match_digest` + digest-regex (и тогда не обещать raw); проверять правило на живом ProxySQL (2-3 варианта пробелов и многострочный запрос); исправить README/доки (`match_pattern` — raw, `match_digest` — digest); добавить в `check-routing.sh` пробу с `SELECT\n id,k ...` и с лишними пробелами — сейчас она проверяет ровно один формат и потому зелёная; локально прогнать роль proxysql на стенде (или отдельном контейнере) в CI.

**X6. Pair-режим: `local.yml` без `-e local_cdc_available=true` не включает CDC, хотя up.sh обещает обратное.**

- Где: `ansible/playbooks/local.yml:72-75` (`cdc_plugin` на реплике под `when: hostvars['localhost'].local_cdc_available`), `:97-104` (snapshot/enable под теми же условиями), `:24-34` (факт = существование `local/artifacts/duckdb_cdc.so`); `local/up.sh:459` («local.yml renders z90-duckdb-cdc.cnf») и `:469` («CDC is OFF until the cdc_plugin role enables it»).
- Что не так: в pair-режиме модуль уже в образе, а `local/artifacts/` пуст, поэтому `local_cdc_available=false`: роль `cdc_plugin` не рендерит `z90` (нет пароля/позиции) и не включает CDC. Документированная последовательность (`local/README.md:74-97`, `docs/local-stand.md:267-283`) этого не говорит; чтобы pair реально заработал, нужен неочевидный `-e local_cdc_available=true`. При этом up.sh печатает, что local.yml отрендерит z90, — это неправда для pair без extra var.
- Доказательство: код `local.yml` и `up.sh`; в живом стенде pair не собирался (артефактов нет), проверено статически; docs §2.5 сам упоминает extra var, но не включает его в основной сценарий.
- Как исправить: гейт должен учитывать режим: `local_cdc_available = artifact exists or REPLICA_TARGET == analytics-pair or файл есть в образе`; либо выставлять его в `local.yml` из `docker inspect`/sha256; в up.sh печатать точную команду с `-e local_cdc_available=true` при pair; добавить тест/CI, что pair-образ + local.yml доводят `Duckdb_cdc_state` до RUNNING.

**X1-X3, X5 (minor/средние).**
- X1 (major по последствиям, но пересекается с S2): список аккаунтов локально и в роли совпадает (bench/app/monitor/duckdb_cdc/loader, REQUIRE SSL для cdc), но локальный init SQL не делает `ALTER USER`, а роль — `update_password: always` (`users.yml:22`) и `ALTER USER` в `users.sql.j2:6-7`; поэтому на AWS ротация работает, локально — нет (S2).
- X2: локальный TLS (CN=source, SAN source/replica/cdc-src/localhost/127.0.0.1) генерируется up.sh и живёт в `runtime/tls`; роль `common` с `common_tls_mode: provided` (`group_vars/local.yml:21`) и `cdc_node_role: local` (`:10`) имеет `common_stage_tls=false` (`common/defaults/main.yml:71`), поэтому проверка «provided TLS files» (`common/tasks/tls.yml:200-222`) локально **не выполняется**; источник получает ssl-* только из ansible-файла в контейнере, реплика — вообще без ssl-* (live `@@ssl_cert NULL`). Это не ошибка сама по себе (TLS нужен источнику для CDC), но «одинаковые роли» локально проверяют TLS иначе, а сертификаты не воспроизводятся из ролей.
- X3: `replica-init.sql.tmpl:8-10` создаёт `cdc_bench.sbtest3 (id INT PRIMARY KEY, k INT) ENGINE=DuckDB`, а sysbench-таблица — `(id,k,c,pad + KEY k_3)` (live `SHOW CREATE TABLE` на source и replica). Snapshot позже пересоздаёт таблицу из DDL источника (`snapshot_create.sh:6-8`), но маршрутный гейт проходит на 1 строке placeholder'а; при существующем маркере snapshot повторный init SQL может вставить `(1,1)` в реальную таблицу. Лучше отдельная `routing_probe`-таблица или DDL, идентичный sysbench, и проверка `COUNT(*) > 1`/наличия маркера в check-routing.
- X5: `99-local-source.cnf`/`99-local-replica.cnf` дублируют bind-address/charset/skip-name-resolve из ansible-шаблонов (совпадают сейчас, но это два источника истины); ansible `99-cdc-source.cnf`/`97-replica-base.cnf` не персистентны (D4).

## 9. Мелочи и операционка

- M1: `down.sh:12` `-h` печатает `sed -n '2,8p'` — строки кода, не usage; `up.sh:440-442` печатает `127.0.0.1:13306...` и `(admin/admin from local/.env)` — реально порты на 0.0.0.0, а пароль случайный; `local/README.md:7-12` — те же 127.0.0.1; `local/README.md:281-289` и `docs/local-stand.md:498,535-555` — неверное «digest_text» (см. X4); `up.sh:465` «provider the containers»; `local/.env.example` не содержит `REPLICA_TARGET` (режим пишется позже).
- M2: `down.sh:27` в `--purge` удаляет `cdc-bench/mariadb-analytics:13.2.1` (такого тега нет; live образ есть, но это старый мусор) и не удаляет `cdc-bench/mariadb:<ver>-pair` (README:264 говорит «вручную»); `local/.gitignore` не игнорирует `images/mariadb/duckdb-pair/` (pre-bench L11), а `scripts/check-secrets.sh:27` пропускает файлы >2 МБ — pair-`.so` легко закоммитить. Добавить ignore и проверку размера/расширения.
- M3: CI шеллчекает только `scripts/*.sh` (`.github/workflows/ci.yml:60-73`), `local/*.sh` — нет; `tests/compose.sh` проверяет только `docker compose config -q`; smoke не запускает up/down/reset/status и не проверяет, что копируемые up.sh файлы есть в git (B1) и что `.env` не в контексте (S1). Добавить `shellcheck local/*.sh`, тест «все `cp config/...` существуют в `git ls-files`», тест режима `--pair` на копии без артефактов (I1) и `.dockerignore`-проверку.

## 10. Сверка с pre-bench review (`docs/reviews/2026-12-13-pre-bench-review.md`)

| ID | Статус сейчас | Комментарий |
|---|---|---|
| L1 | **открыт (blocker)** | config/99-local-*.cnf не в git; репродукция §14 |
| L2 | **открыт (major)** | `.dockerignore` нет; добавлен live-пример `runtime/client-work/bench/*.cnf` |
| L3 | частично | пароли ушли из argv `mariadb`, но остались в argv docker CLI (`-e MYSQL_PWD`), S4 |
| L4 | **открыт (major)** | live `0.0.0.0`/`[::]`, README всё ещё 127.0.0.1 |
| L5 | **открыт (major)** | `reset.sh --context`; лок в down/reset отсутствует; репродукция §14 |
| L6 | **открыт (major)** | restart proxysql + DELETE stats/users/rules на каждом up.sh (R3) |
| L7 | **открыт (major)** | `.env` `> .env`, не мигрируется; теперь виден и сценарий ротации (S2) |
| L8 | открыт (minor) | `artifacts/` не создаётся up.sh; на этой машине его создал Docker Desktop от пользователя, на Linux будет root |
| L9 | **открыт (minor)** | live `/etc/mysql/tls/ca-key.pem` в обоих контейнерах (S3) |
| L10 | открыт (minor) | purge чистит несуществующий тег и не чистит `-pair`; плюс purge удаляет тома (D6) |
| L11 | открыт (minor) | `duckdb-pair/` не в ignore; check-secrets >2MB |
| L12 | открыт (minor) | `entrypoint.sh:26` `chown -R /var/lib/mysql` на каждом старте |
| L13 | открыт (minor) | `render()` sed без экранирования `&` и вертикальной черты; hex-пароли безопасны, но `.env` можно отредактировать |
| L14 | открыт (minor) | admin 0.0.0.0 внутри сети (P2) |

## 11. Что проверено и подтвердилось

- Все заявленные файлы существуют; `docker compose config -q` проходит; compose синтаксически валиден (проверено на live-конфиге).
- Живой локальный стенд (Docker Desktop, не homelab): source 13.2.1, `log_bin=1`, `ROW/FULL/CRC32`, `have_ssl=YES`, `ssl_cert=/etc/mysql/tls/server-cert.pem`; replica 13.2.1, `DUCKDB YES`, плагин `ACTIVE 2.0`, CDC отсутствует (analytics-режим); ProxySQL 3.0.13, оба бэкенда ONLINE, правило 1 с destination 30 в config и runtime; точный отчётный запрос ушёл в hostgroup 30 (replica), лишние пробелы — в 10 (source).
- Права/секреты: `.env` 600, `secrets.yml` 600, `runtime` 700, `runtime/tls` 700, ключи 600, `ca.pem`/`server-cert.pem` 644; `git check-ignore` подтверждает `.env`/`secrets.yml`/`runtime`; `git ls-files` не содержит секретов; рабочее дерево не изменено мной (кроме этого отчёта).
- flock-логика up-vs-up корректна (на этой машине flock есть; fallback на mkdir с trap — в коде); shellcheck `local/*.sh` даёт только SC2128 за `$BASH_SOURCE` (безвредно).
- `down.sh` без флагов сохраняет тома, `--volumes` удаляет — по коду; `up.sh` проверяет sha256 модулей и режим pair/analytics — по коду и live (analytics = release engine 2.0).
- `analytics-pair` fail-fast: `require_pair_files` до сборки и `COPY` в Dockerfile — при отсутствии артефактов сборка/старт падают громко (но с побочкой I1).
- Сертификат: `CN=source`, SAN `DNS:source,DNS:replica,DNS:cdc-src,DNS:localhost,IP:127.0.0.1` — совпадает с документацией; `/etc/mysql/tls` права `root:mysql`, `0640` на `server-key.pem` — корректно (это же рекомендуемое исправление для ansible A2 в pre-bench).
- `create user`/grants локально и в роли совпадают по составу (bench BINLOG ADMIN/BINLOG MONITOR, duckdb_cdc REPLICATION SLAVE+REQUIRE SSL, monitor USAGE/REPLICATION CLIENT); расхождение только в отсутствии ALTER USER (S2/X1).

## 12. Что не проверено (ограничения)

- Homelab не трогал: ни `up.sh`, ни `down/reset`, ни контейнеров; удалённый Docker context не проверял (на машине нет контекста `homelab`).
- Живой стенд не перезапускал и не менял: ротацию паролей, `--pair`, `reset`, `--purge`, поведение `compose up` при смене image id и restart ProxySQL проверял только по коду.
- Не запускал `local.yml` и не воспроизводил ansible-баг X4 через роль (проверен только SQL-эффект `\s` на MariaDB 13.2.1 и локальный routing-эксперимент).
- Не проверял поведение ProxySQL при рестарте с существующим `proxysql.db` (config vs disk) — для этого нужен restart, который я не делал.
- `have_ssl` семантика MariaDB 13.2.1 (YES при отсутствии сертификатов) зафиксирована live, но точная причина (сборка/поддержка) не исследовалась.

## 13. Порядок исправлений

1. **B1** — вернуть `local/config/99-local-*.cnf` в git (иначе стенд не воспроизводится).
2. **S2 + H1** — атомарный `.env`, `ALTER USER`, `secrets.yml` до гейта, readiness-проверки вместо ping: без этого стенд клинит при ротации и «здоров» при сломанных бэкендах.
3. **D1/D2/D5 + R1** — контекст и project name в состояние, общий лок, запрет параллельных клонов; иначе `reset --context`/второй worktree теряет чужие данные.
4. **D4 + X6** — персистентные ansible-конфиги (mount/volume) и корректный pair-гейт: иначе пересоздание контейнера молча выключает CDC.
5. **S1 + S3 + P1** — `.dockerignore`, не монтировать CA-key, убрать публикацию портов/сделать internal.
6. **X4** — одно правило, экранирование/`match_digest`, живые пробы; это же чинит AWS-роль.
7. **I1, R3, D3/D6, M1-M3** — валидация режима до записи, разделение start/reconfigure, честный reset/--purge, документация и CI.

## 14. Репродукции (без homelab)

Все команды выполнялись в `/tmp`-копиях из `git archive HEAD local` или read-only на локальном Docker Desktop; реальные секреты не печатались.

```text
# 1. свежий клон: B1
$ git archive HEAD local | tar -x -C /tmp/rev; cd /tmp/rev/local; bash up.sh
generated .../local/.env
cp: config/99-local-source.cnf: No such file or directory   (exit 1)

# 2. --pair залипает: I1
$ bash up.sh --pair          # exit 1: missing pair artifact
$ grep -E '^REPLICA_TARGET=' .env
REPLICA_TARGET=analytics-pair
$ bash up.sh                 # exit 1 тем же сообщением

# 3. reset --context (симуляция с заглушками docker/up.sh)
$ bash reset.sh --context homelab
down.sh -> docker compose -f compose.yaml down --volumes --remove-orphans  # без --context
up.sh   -> --context homelab

# 4. ping — liveness, не readiness: H1
$ docker exec cdc-bench-source mariadb-admin -h127.0.0.1 -unosuch -pwrong ping; echo rc=$?
Access denied ...   rc=0

# 5. MariaDB съедает \s в строковом литерале: X4
$ docker exec -i cdc-bench-source mariadb -N -B <<'SQL'
SELECT '^SELECT\s+(a)' AS pattern;
SQL
^SELECTs+(a)

# 6. правило матчит raw и чувствительно к пробелам: X4
точный запрос  SELECT id,k FROM sbtest3 ORDER BY k LIMIT 1  -> replica (hostgroup 30), вернул (1,1)
с пробелами     SELECT    id,k     FROM sbtest3 ORDER BY k LIMIT 1 -> source (hostgroup 10), вернул строку источника
stats_mysql_query_digest: одинаковый digest_text, две строки: hostgroup 10 и hostgroup 30

# 7. live-стенд (read-only)
$ docker port cdc-bench-source
3306/tcp -> 0.0.0.0:13306
3306/tcp -> [::]:13306
$ docker exec cdc-bench-source ls /etc/mysql/mariadb.conf.d/   # 99-cdc-source.cnf есть в контейнере
$ docker exec cdc-bench-source ls /etc/mysql/tls             # ca-key.pem тоже
$ docker exec cdc-bench-replica mariadb -N -B -e "SELECT @@ssl_cert, @@ssl_key, @@ssl_ca"
NULL  NULL  NULL      # при этом status.sh показывает have_ssl=YES
```

---

Итог: локальный стенд хорошо защищён от случайного параллельного up-vs-up и умеет проверять режим pair/analytics по sha256, но в текущем виде он (а) не воспроизводится с чистого клона, (б) может потерять данные при `reset --context`/втором worktree/`--purge`, (в) не переживает ротацию паролей и пересоздание контейнера без потери CDC-конфигурации, (г) публикует админ-порт и секреты в build-контексте, (д) имеет healthcheck-liveness и правило маршрутизации, которое молча уводит отчёты на OLTP-источник. Наиболее опасное для замеров — R3/X4: повторный up.sh и смена форматирования SQL ломают прогон тихо.

## Ревью: код измерения после правок по ревью статистики

> Источник: `docs/reviews/measure-code-review.md`

| | |
|---|---|
| Дата | 2026-12-14 |
| Ревизия | `main` @ `85c4d1c` на момент ревью (после правок — только docs). `bench/paired_ab.py` — 242 строки, sha256 `fae558cf…`; `bench/analyze_stages.py` — 107 строк, sha256 `ed579deb…`; `tests/bench_stats_test.py` — 531 строка, sha256 `058aa41b…`. Правки по ревью — коммит `a6fa5e5`; `git diff 225b949..HEAD -- bench/` пуст, то есть код с тех пор не менялся |
| Объём | новый код (`usable`, `run_status`, `--artifacts`, чтение `run-1/samples.csv`, guard в `analyze_stages.profile`, `summarise`) и то, как он теперь себя ведёт; сверка с `bench/lib/common.sh`, `bench/run_cdc_apply.sh`, `bench/summarize.py`, `bench/remote/sample_metrics.py`; `docs/bench.md`, раздел «Статистика» |
| Условия | Стенд не поднимался, docker не вызывался, нагрузка не гонялась. Всё проверено чтением и прогонами чистых функций и `main()` на синтетике: скрипты `/tmp/rev-measure-code/*.py`; `python3 tests/bench_stats_test.py` — 33 из 33 PASS. В репозиторий ничего не добавлялось, кроме этого файла |

Формат находки: **severity**, **где**, **что не так**, **доказательство**, **фикс**.

---

## 0. Итог

Правки `a6fa5e5` — реальный шаг вперёд: все три блокера прошлого ревью (`TRAP-1`, `TRAP-2`, `TRAP-3`) закрыты, правило дисквалификации прогона (`TRAP-4`) — частично.

| Прошлая находка | Статус после `a6fa5e5` |
|---|---|
| `TRAP-1` (сбой прогона → `0.0` → «эффект») | **закрыт** для TPS: пара с непригодной рукой не попадает в статистику (`paired_ab.py:190-194`), причина пишется в `paired.json`; но см. `MC-2` для стадий и `MC-4` для отчётности |
| `TRAP-2` (стадии читаются не оттуда) | **закрыт**: `run_dir/run-1/samples.csv` (`paired_ab.py:83`); но окно и валидация значений — см. `MC-2`, `MC-3` |
| `TRAP-3` (`--artifacts` не доходит до харнесса) | **закрыт**: флаг передаётся (`paired_ab.py:35`, проверено на композиции команды) |
| `TRAP-4` (нет правила дисквалификации) | **частично**: проверяются `status` и `hold_effective`; не проверяются состояние тоггла (`MC-1`), `fixture_consistent`, «backlog не устоялся» |
| `TRAP-5` (base мог идти с ON) | **открыт** — `MC-1` |
| `TRAP-6` (сброс счётчика маскируется) | **открыт** — `MC-2` |
| `TRAP-7` (пропуск метрики ломает пары) | **открыт** — `MC-6` |
| `TRAP-8` (коды 75/1 не различаются) | **частично**: пара не входит в статистику, но причина теряется (`MC-7`), кампания продолжается, код возврата 0 (`MC-4`) |
| `TRAP-9` (TPS из русского markdown, колонка run-1) | **открыт** (в объём не входил): `read_tps` по-прежнему парсит `summary.md` |
| `CI-5` (`if b`), `REP-2` (округление до статистики) | **открыты**, более того — стали достижимы через новый код (`MC-8`) |
| `MULT-1` (нет поправки на множественность) | **открыт** — `MC-5` |
| `RNG-4` (`--seed` не передаётся) | **открыт** — `MC-12` |
| `CI-1`, `CI-2`, `PERM-1`, `PERM-3` (оценка/интервал/тест на разных функционалах) | **открыты** — `MC-9`; в объём этого ревью входили только как контекст |

Шесть находок ниже — **HIGH**: они либо портят числа (стадии), либо позволяют отчёту выглядеть лучше, чем измерено. Ни одна из них не отменяет того, что драйвер стал заметно честнее: падение прогона больше не превращается в «эффект».

| # | Severity | Где | Суть |
|---|---|---|---|
| `MC-1` | HIGH | `paired_ab.py:56-65` | `usable()` не проверяет, что base шёл с OFF, а ON — с ON: A/A под видом A/B |
| `MC-2` | HIGH | `paired_ab.py:88-110` | пустая/нечитаемая ячейка счётчика читается как 0.0 → стадия фабрикуется; сброс счётчика маскируется |
| `MC-3` | HIGH | `paired_ab.py:82-111` | стадии считаются по всему `samples.csv`, включая fill: `spool_read_us` завышен в 6-25 раз |
| `MC-4` | HIGH | `paired_ab.py:180-238` | пропуски пар не видны в `paired.md`; при нуле пар отчёт пустой, код возврата 0; отбор неслучаен |
| `MC-5` | HIGH | `paired_ab.py:137-153, 227-236`; `docs/bench.md:454` | Holm нет, хотя методика его требует: 96 сравнений → FWER 99,3 % |
| `MC-6` | MEDIUM | `paired_ab.py:208-216` | стадии собираются списками: стадия молча исчезает или пары сдвигаются |
| `MC-7` | MEDIUM | `paired_ab.py:190-194, 203-204` | причина пропуска не пишется (rc/status/partial_reasons) |
| `MC-8` | MEDIUM | `paired_ab.py:107-110, 140-143, 152` | округление до 4 знаков до статистики + `if b`: CI по меньшему числу пар |
| `MC-9` | MEDIUM | `paired_ab.py:125-134, 151` | p по средним разностям, CI по медиане отношений; при n=3 «effect» с p=0,25 |
| `MC-10` | HIGH | `analyze_stages.py:28-32, 51-60` | отсутствующая/пустая метрика → 0.0: 17 из 19 стадий нулевые на файле без этих колонок |
| `MC-11` | MEDIUM | `analyze_stages.py:92-93` | `and p[stage]` выбрасывает легитимные нули (`keys_create_us = 0`) |
| `MC-12` | MEDIUM | `paired_ab.py:32-41, 164` | `--seed` не передаётся в харнесс, порядок пар не записан |
| `MC-13` | MEDIUM | `tests/bench_stats_test.py` | нет тестов на `usable`, main loop, пустую ячейку, отрицательную дельту |
| `MC-14` | LOW | `analyze_stages.py:50, 61, 85-86` | `seconds` = число строк; `cpu_per_tx_us` — дубль; `series()` молча теряет префикс |
| `MC-15` | LOW | `paired_ab.py:44-53, 61-64` | docstring `run_status` неверен; hold-проверка недостижима отдельно; meta.json-список → AttributeError |
| `MC-16` | LOW | `paired_ab.py:83-91` | fallback на `label/samples.csv` и порог «3 строки» маскируют потерю стадий |
| `MC-17` | LOW | `docs/bench.md:449,456` против `paired_ab.py:159` | документация обещает 8 пар и Holm; код — 6 пар и без Holm |

---

## 1. `usable()` и `run_status()` (вопрос 1)

### Что реально лежит в `meta.json`

`meta.json` — это плоский словарь `str -> str`, собранный `bench/tools/write_meta.py:19-29` из `meta.env`, который пишет `bench_meta_set` (`bench/lib/common.sh:326-331`). Поля, нужные для отбраковки, и места, где они появляются в drain-прогоне:

| Поле | Где пишется | Значение |
|---|---|---|
| `status` | `run_cdc_apply.sh:638`, `:668` | `ok` / `partial` / `failed` (`bench_status_from_rc`, `common.sh:187-193`) |
| `partial_reasons` | `common.sh:184` через `bench_partial` | склейка причин через `; `, есть только у partial |
| `hold_effective` | `run_cdc_apply.sh:505/508`, `:546/549` | `0`/`1`, только drain/paced |
| `fill_applied_delta` | `run_cdc_apply.sh:502`, `:543` | целое, счётчик applied за заливку |
| `backlog_at_release` | `:511`, `:552` | целое, бэклог на момент release |
| `cleared` | `:520`, `:568` | `1`/`0` |
| `fixture_consistent` | `common.sh:1021-1033` | `1` / `0` / `unknown` |
| `table_size_measured`, `tables` | `common.sh:995-998` | размер фикстуры |
| `set_overrides` | `run_cdc_apply.sh:595` | строка `name=value(was old)`, есть только у ON-руки |
| `seed` | `run_cdc_apply.sh:431`, `:482` | seed sysbench (время + RUN_INDEX) |

`usable()` (`paired_ab.py:56-65`) читает ровно два из них — `status` и `hold_effective` — и не читает `partial_reasons`. Этого достаточно, чтобы отбросить failed/partial прогоны, но недостаточно, чтобы отбросить «формально ok» прогоны, которые харнесс сам считает сомнительными.

### MC-1 · HIGH · не проверяется, какая рука что мерила (TRAP-5)

**Где:** `paired_ab.py:56-65`; данные для проверки харнесс уже пишет — `run_cdc_apply.sh:424` (`record_settings` → `run-1/settings-replica.txt`, `SHOW VARIABLES LIKE 'duckdb%'` через `mariadb -N -B`, то есть `name<TAB>value`).

**Что не так:** `usable()` проверяет только, что прогон *завершился*. Но `run_once` для base не передаёт `--set` вообще (`paired_ab.py:37-38`), а `--set` харнесс ставит перед первым прогоном и восстанавливает старое значение на выходе (`run_cdc_apply.sh:687-700`, `:650-658`). Если на стенде тоггл уже был `ON`, все base-прогоны идут с `ON` — это A/A, отчёт скажет «эффекта нет» и будет правдой про A/A, а не про тоггл. Проверка `set_overrides` тоже ничего не докажет: у base этого поля просто нет.

**Доказательство (по коду):** в `meta.json` base-прогона `set_overrides` отсутствует; `pacing_before_*` пишутся до `bench_cdc_reset_pacing` и к тогглам отношения не имеют. Единственный след — `settings-replica.txt` в `run-1/`, который никто не читает: `grep -rn 'settings-replica' bench/paired_ab.py` пуст.

**Фикс:** проверять состояние руки по `settings-replica.txt` и браковать пару при расхождении:

```python
def arm_state(run_dir, name):
    path = run_dir / 'run-1' / 'settings-replica.txt'
    if not path.exists():
        return None
    for line in path.read_text(encoding='utf-8').splitlines():
        parts = line.split(chr(9))
        if len(parts) == 2 and parts[0].strip().lower() == name.lower():
            return parts[1].strip().upper()
    return None
```

и в `main()`: для `arm == 'base'` требовать `OFF`, для `'on'` — `ON`, иначе `skipped.append(..., 'arm state is ...')` и `break` (пара не идёт в статистику).

### MC-2 · HIGH · пустая ячейка счётчика превращается в 0.0

**Где:** `paired_ab.py:93-97` (`val`), `:99-110`; ср. `analyze_stages.py:28-32`.

**Что не так:** `val()` — `float(row.get(key) or 0)`, а `except ValueError: return 0.0`. Сэмплер пишет пустую строку, когда серверная переменная в строке отсутствует или `NULL` (`bench/remote/sample_metrics.py:86`, `:141`: `values.get(name, '')`). Пустая ячейка — не ноль, а «не прочитано»; `common.sh:12-13` прямо фиксирует это правило для харнесса, но не для анализаторов. Дальше `delta = 0 - first < 0` → срабатывает fallback `delta = val(rows[-1]) = 0.0` — и стадия попадает в отчёт как измеренный ноль. `analyze_stages` в этом же коммите получил guard от нечислового счётчика, но `paired_ab` — нет, хотя именно он кормит решение.

**Доказательство (`/tmp/rev-measure-code/probe.py`):**

```text
normal run-1/samples.csv           -> {'apply_us': 5.0, 'spool_read_us': 0.0667}
last row spool_read_us=''          -> {'apply_us': 5.0, 'spool_read_us': 0.0}
last row spool_read_us='n/a'       -> {'apply_us': 5.0, 'spool_read_us': 0.0}
apply_us counter reset mid-run     -> {'apply_us': 0.2, ...}   (вместо «прогон недействителен»)
```

Ноль в базе затем выпадает из отношений (`if b`, `:140`), а ноль в ON даёт отношение 0,0 и «эффект»; см. также `MC-8`.

**Фикс:** различать «нет данных» и «ноль» (три состояния) и не подставлять fallback:

```python
def val(row, key):
    raw = (row.get(key) or '').strip()
    if not raw:
        return None
    try:
        return float(raw)
    except ValueError:
        return None
```

В `read_stages`: если `val` первой или последней строки — `None`, стадию пропустить; если `last < first` хотя бы по одному счётчику — вернуть `None` (прогон недействителен), а не «последнее значение». Монотонность проверять по всем строкам окна (см. `MC-3`), как это уже делает `summarize.py:250-259` (`delta < 0 -> {}`).

### MC-3 · HIGH · окно стадий включает заливку, а не только разбор

**Где:** `paired_ab.py:82-111` (весь файл), `analyze_stages.py:35-62` (то же); эталон — `summarize.py:323-343` (`build_windows`) и `:250-272` (`counter_metrics`).

**Что не так:** сэмплер стартует *до* заливки (`run_cdc_apply.sh:497`) и останавливается после разбора (`:526`), поэтому `samples.csv` содержит и fill, и drain. Во время fill apply заморожен (`duckdb_cdc_apply_hold=ON`), но reader продолжает читать binlog в spool — это написано в самом харнессе (`run_cdc_apply.sh:534-537`). Знаменатель (`applied`) на заливке не растёт, а числитель `spool_read_us` растёт: per-tx значение получается завышенным в (fill+drain)/drain раз. `spool_read_us` — reader-стадия, и в отчёте она будет доминировать заливкой, а не эффектом тоггла (apply-path стадии при работающем hold от заливки не страдают). `summarize.py` для тех же счётчиков окно `release..cleared` строит и отрицательную дельту отбрасывает.

**Доказательство (`probe.py`, синтетика: 3 с заливки и 2 с разбора):**

```text
строки: applied 1000 (fill, 3 сэмпла), затем 1200..2000 (drain, 3 сэмпла)
read_stages -> {'apply_us': 70.0, 'spool_read_us': 3150.0}
только окно drain: spool_read_us = (3 150 000 - 3 050 000) / 800 = 125 us/tx
завышение: в 25 раз
```

При дефолтах `paired_ab` (`--fill-seconds 30`) и разборе в несколько секунд завышение — примерно 6-25×; оно одинаково для обеих рук и потому *разбавляет* отношение к 1,0, то есть прячет эффект, а не создаёт его. Для остальных (apply-path) стадий при работающем hold числитель не растёт, но в окно попадают строки prepare/release, где возможны хвосты.

**Фикс:** читать `run-1/events.jsonl` (`release`/`cleared`), брать последний сэмпл до release и первый после cleared с допуском 1,5 с, как `summarize.py:232-243`, и считать дельты только по ним. Проще — переиспользовать `summarize.build_windows`/`counter_metrics` (импорт из соседнего модуля), чтобы окно и правило `delta < 0` не расходились между анализаторами и summarizer-ом:

```python
rows = [r for r in rows if start - 1.5 <= float(r['epoch']) <= end + 1.5]
```

Если `release`/`cleared` в events нет — пара недействительна (сейчас такой прогон молча даёт стадии по всему файлу).

### MC-15 · LOW · мелочи, которые вводят в заблуждение

**Где:** `paired_ab.py:45` (docstring `run_status`), `:61-64` (hold), `:50-53` (тип JSON).

* `run_status` обещает «None when the run is missing or not ok», но всегда возвращает dict; читатель кода ищет `if meta is None`. Фикс: поправить docstring.
* Проверка `hold_effective == '0'` (`:63`) в текущем харнессе недостижима как единственная причина: та же ветка вызывает `bench_partial` (`run_cdc_apply.sh:503-506`, `:544-547`), и `status` уже `partial`. Как defense-in-depth она безвредна, но создаёт впечатление, что состояние hold проверяется отдельно; в отчёте это никак не отражено. Фикс: оставить, но добавить в `skipped` причину `hold_effective=0`, чтобы она не сливалась с «failed».
* `json.loads` может вернуть не-dict (битый/подменённый `meta.json`), и `meta.get` упадёт `AttributeError` посреди кампании. Фикс: `if not isinstance(data, dict): return {'status': 'unparsable'}`.

**Что при `status=partial`:** пара отбрасывается — сначала по `rc != 0` (`run_cdc_apply.sh:647` ставит `FINAL_RC=3`, `:727` выходит с ним), затем по `status`. Это соответствует прошлой рекомендации (`TRAP-1`: частичные не включать). Но у `rc=3` есть второй источник — сбой `summarize.py` на уровне label (`run_cdc_apply.sh:711-713`); причина в `skipped` не различается (`MC-7`).

### Прочие «формально ok» прогоны, которые `usable()` пропускает

Это не отдельные находки, а дыры в правиле дисквалификации; все видны по коду харнесса:

* **Backlog не устоялся после заливки** — `settle_backlog` не смог, но это только `bench_warn` (`run_cdc_apply.sh:489-491`, `:472`), `status` остаётся `ok`. Разбор тогда начинается на растущем бэклоге.
* **`fixture_consistent=unknown`** — размер фикстуры не проверен (`common.sh:1032-1034`), `status` остаётся `ok`; short/long дают failed/partial соответственно.
* **`hold_effective` отсутствует** (не drain) — `usable` читает `'1'` по умолчанию (`:63`). Для drain это нормально, но при добавлении сценария проверка молча выключится.

Фикс: в `usable()` читать `partial_reasons` и `fixture_consistent` (`== '1'` или явное `unknown` с записью в отчёт), `backlog_at_release > 0`; «backlog не устоялся» придётся поднимать в харнессе до `bench_partial` (правка вне этого файла).

---

## 2. `read_stages()` (вопрос 2)

Путь теперь правильный: `<artifacts>/<label>/run-1/samples.csv` — ровно там сэмплер пишет файл (`common.sh:1143`, `:1151`; `run_cdc_apply.sh:578`), а `run_once` возвращает каталог label. Проверено на макете реальной раскладки и на настоящем `summarize.py`: `read_tps` = 333.3, `read_stages` = `{'apply_us': 70.0, 'spool_read_us': 2300.0}`.

Ответы на подвопросы:

* **Пустой файл (только заголовок)** → `{}` (`len(rows) < 3`, `:90-91`) — безопасно, но молча.
* **Файл из 2 строк** → `{}`: короткий, но валидный разбор теряет стадии целиком (см. `MC-16`).
* **Сброс счётчика** → `delta = last` (`:108-109`), то есть занижение на долю работы до сброса; надо недействительность прогона (`MC-2`).
* **Отрицательная дельта** трактуется как сброс всегда — даже если сбросился только один счётчик, а `applied` нет.
* **Окно** — весь файл, включая fill (`MC-3`).
* **Округление** до 4 знаков происходит *до* статистики (`:110`) — см. `MC-8`.

### MC-16 · LOW · fallback и порог строк маскируют потерю стадий

**Где:** `paired_ab.py:84-86`, `:90-91`.

**Что не так:** `if not samples.exists(): samples = run_dir / 'samples.csv'` — это ровно та раскладка, из-за которой был `TRAP-2`. Пока fallback есть, старая ошибка не воспроизведётся, но и не будет замечена; кроме того, `len(rows) < 3` отбрасывает 2-строчный файл без причины в отчёте (drain короче 2 с).

**Фикс:** убрать fallback (или логировать, какой путь прочитан), требовать ровно один `run-*/samples.csv` (как рекомендовало прошлое ревью), при `len(rows) < 3` писать причину в `skipped`, а не возвращать `{}` молча. Для 2 строк достаточно first/last — это валидная пара счётчиков.

---

## 3. Главный цикл `paired_ab` (вопрос 3)

Короткий ответ: **пара пропускается целиком, сопоставление base/on не сдвигается** — для TPS. Механизм: при непригодной руке `arms = {}` и `break` (`:190-194`), затем `if not arms: continue` (`:196-199`); значения в `base_tps`/`on_tps` добавляются только вместе (`:206-207`). Сброс `arms = {}` перед `break` — важная деталь: без него `arms['base']`/`arms['on']` на неполном словаре дал бы `KeyError`. Хрупкость в том, что `if not arms` держится именно на этой строке; фикс — проверять `if set(arms) != {'base', 'on'}`.

Но у этого поведения есть три последствия, которые в отчёте не видны.

### MC-4 · HIGH · отчёт не показывает, сколько пар реально измерено, и молчит при полном провале

**Где:** `paired_ab.py:170-171` (report), `:213-220`, `:222-238` (md), конец `main()` (нет `sys.exit`).

**Что не так:** (1) `paired.md` печатает «%d pairs per toggle» из *запрошенного* `a.pairs` (`:223`), а не из фактического; список `skipped` в markdown не выводится вообще. Читатель отчёта не может узнать, что половина пар выброшена, и оценивает точность по неверному n. (2) Если не осталось ни одной пары, `summarise` возвращает `{'error': ...}`, строка в таблицу не попадает (`:230-231`), файл `paired.md` всё равно пишется с пустой таблицей, а процесс завершается с кодом 0. Для CI/скрипта это неотличимо от успешного пустого результата. (3) Отбор неслучаен: если ON-рука чаще падает/частична (например, тоггл замедляет разбор и упирается в `--drain-timeout`), выживают пары, где ON не сломался, — оценка смещается в сторону «нет вреда». Это не лечится увеличением `--pairs`, только отчётностью и отдельным учётом отказов по рукам.

**Доказательство (`/tmp/rev-measure-code/probe_main*.py`, `run_once` подменён, структура каталогов как у харнесса):**

```text
=== B: одна рука пары 2 упала (rc=1)
runs started: [... 't-tg-on-2', 't-tg-base-2' ...]   (вторая рука пары не запускается)
skipped: [{'toggle': 'tg', 'pair': 2, 'arm': 'base', 'reason': 'run failed or not ok'}]
base tps: [101.0, 103.0, 104.0]  on tps: [131.0, 133.0, 134.0]   (пары 1,3,4 — выравнены)
paired.md: 'Randomised order inside one window, 4 pairs per toggle, seed 7.'  <- реально 3

=== C: ON-рука пары 2 partial (rc=3), --pairs 3
skipped: [{'pair': 2, 'arm': 'on', 'reason': 'run failed or not ok'}]
tps block: {'error': 'not enough pairs'}
md table data rows: []
stdout: 'tg: tps ratio None ci None'   (код возврата 0)

=== E: упали все пары
skipped: 3 записи, tps block: {'error': 'not enough pairs'}, md: пустая таблица, exit 0
```

**Фикс:** (а) в шапку md: `Пар: запрошено %d, в статистике %d, пропущено %d (по рукам: base %d / on %d)`; (б) в каждую строку метрики `n_pairs`; (в) выходить с кодом 3, если ни для одной метрики нет `>= 3` пар, и с 4, если пропущено больше половины; (г) при `rc in (1, 2, 75)` — это отказ стенда/аргументов, а не «пара не удалась»: останавливать кампанию с внятным сообщением (сейчас на 8 тогглах будет 48 мгновенных падений и пустой отчёт).

### MC-7 · MEDIUM · причина пропуска одна на все случаи

**Где:** `paired_ab.py:190-194`, `:202-205`.

**Что не так:** в `skipped` попадает константа `'run failed or not ok'`; `rc` (который уже есть в `run_once`) и `meta.json` (`status`, `partial_reasons`) выбрасываются. Нельзя отличить «lock занят» (75), «`--set` с опечаткой» (1), «hold не сработал» (3 + `partial_reasons`) и «нет tps в summary» (третий случай имеет свой текст, но без причины).

**Фикс:** писать в `skipped` `rc`, `status`, `partial_reasons`, путь к `run-1` и время; тогда `paired.json` станет самодостаточным, а `MC-4` можно закрыть без догадок.

### MC-6 · MEDIUM · стадии: стадия молча исчезает или пары сдвигаются

**Где:** `paired_ab.py:208-211` (два независимых словаря списков), `:214-216` (сверка длин), `:137-143` (`zip`).

**Что не так:** списки `base_stage[k]` и `on_stage[k]` набираются раздельно, поэтому:

* если стадии нет в одной базовой руке, длины не совпадут и стадия **исчезает из отчёта целиком** — даже если остальные пары полные;
* если стадия отсутствует в base пары 1 и в on пары 2, длины совпадут (n-1), и `zip` сопоставит значения **из разных пар** — в `paired.json` в полях `base`/`on` будут числа, которые никогда не сравнивались.

**Доказательство (`probe_main3.py`):**

```text
=== D1: нет стадии в base пары 1 из 4
stages block: {}                      <- apply_us был в 3/4 базовых прогонов, но пропал весь

=== D2: нет в base пары 1 и в on пары 2 (длины равны)
{'base': [1.0, 10.0, 10.0, 10.0], 'on': [100.0, 10.0, 10.0, 10.0], 'ratio_ci95': [1.0, 100.0], ...}
base — из пар 2,3,4,5; on — из пар 1,3,4,5; полные пары только 3,4,5
```

**Фикс:** хранить пары, а не два списка: `stage_pairs.append((bstages, ostages))`, затем по стадии брать только пары, где она есть в обеих руках:

```python
for stage in sorted({s for b, o in stage_pairs for s in b} & {s for b, o in stage_pairs for s in o}):
    usable = [(b[stage], o[stage]) for b, o in stage_pairs if stage in b and stage in o]
    if len(usable) >= 3:
        entry['stages'][stage] = summarise([x for x, _ in usable], [y for _, y in usable])
```

и печатать `n_pairs` рядом со стадией + список стадий, которых не хватило.

---

## 4. `summarise()` (вопрос 4)

### MC-5 · HIGH · поправки на множественность нет, а методика её требует

**Где:** `paired_ab.py:152` (`significant` только по CI), `:227-236` (вердикт `effect` на каждую строку); методика — `docs/bench.md:454` (там сказано, что применяется Holm; при 8 тогглах и 11 стадиях без поправки ожидаемо 4 ложных эффекта), `:1493` («Holm на все сравнения серии»).

**Что не так:** каждая строка таблицы проверяется на α=0,05 независимо. Семейство — все метрики всех тогглов: при 8 тогглах и 11 стадиях это 96 строк, FWER = 1-0,95^96 = 99,3 %, ожидаемое число ложных «effect» — 4,8 (при фактическом покрытии CI 0,93, см. `CI-2` прошлого ревью, — ещё больше). Документ обещает Holm, код его не делает; `docs/bench.md:1485` даже считает порог Holm вручную для одного примера.

**Насколько критично:** это не косметика. `paired.md` — единственный артефакт, по которому принимают решение; при 96 строках в нём почти наверняка будут ложные «эффекты», и отличить их от настоящих по файлу нельзя. Но добавить Holm «в лоб» тоже нельзя: точный знаковый тест при n=6 даёт p_min = 2^(1-6) = 0,03125, а порог Holm для первой гипотезы при m=96 равен 0,05/96 = 0,00052. То есть при `--pairs 6` **ни один** эффект не может быть подтверждён, даже если тоггл ускоряет вдвое (это же противоречие зафиксировано в `MULT-2` прошлого ревью). Нужны оба изменения: поправка и достижимое n/семейство.

**Доказательство (арифметика, `/tmp/rev-measure-code/probe.py`):**

```text
m=8   alpha_1=0.006250  FWER=0.3366  expected false effects=0.40
m=96  alpha_1=0.000521  FWER=0.9927  expected false effects=4.80
n=3   exact p_min=0.25000 -> Holm m=96 reachable: False
n=6   exact p_min=0.03125 -> Holm m=96 reachable: False
n=9   exact p_min=0.00391 -> Holm m=96 reachable: False
n=12  exact p_min=0.00049 -> Holm m=96 reachable: True
```

**Фикс (минимальный, чтобы код перестал противоречить документу):**

1. Собрать все `(toggle, metric, p)` в один список, посчитать Holm step-down и добавить в `paired.json`/`paired.md` колонки `p_holm` и `significant_holm`;
2. объявить семейство в шапке отчёта: `m` фактически показанных строк и `alpha_1 = 0,05/m`;
3. печатать предупреждение, если при текущем n поправка недостижима: `n_min = ceil(1 + log2(m/0.05))` (для m=8 — 9, для m=96 — 12), и/или требовать `--pairs >= n_min`;
4. иерархия по `docs/bench.md`: одно заранее объявленное сравнение на тоггл (m = число тогглов) — подтверждающее, остальное — `exploratory` (BH, FDR 0,05) и не называется «эффект».

```python
def holm(items):  # [(key, p)] -> {key: p_adj}
    ordered = sorted(items, key=lambda kv: kv[1])
    m, out, prev = len(ordered), {}, 0.0
    for i, (key, p) in enumerate(ordered):
        prev = min(1.0, max(prev, (m - i) * p))
        out[key] = prev
    return out
```

и вердикт: `effect_holm = ci_excludes_1 and p_holm <= 0.05`. Без этого шага добавление Holm бессмысленно: при m≥2 и n=6 он гарантированно ничего не подтвердит, а таблица останется такой же недостоверной.

### MC-8 · MEDIUM · `if b` и округление до статистики

**Где:** `paired_ab.py:110` (`round(..., 4)`), `:140-143` (`ratios = [... if b]`), `:152`.

**Что не так:** округление до 4 знаков *до* статистики превращает малые стадии в точный 0,0 (для `keys_create_us` в пилоте — 0,03; для значения 0,00002 — в 0). После этого `if b` выбрасывает такие пары из отношений, но `base_median`/`on_median` и `permutation_p` считаются по полному списку: CI строится по меньшему числу пар, чем медианы, и об этом нигде не сказано (это `CI-5` прошлого ревью, теперь достижимый и через новый `read_stages`).

**Доказательство (`probe_stages.py`):**

```text
read_stages для keys_create_us: 4/200000 = 0.00002 -> {'keys_create_us': 0.0}
summarise([0.0,0.0,0.0],[...]) -> {'error': 'all baseline values are zero'}   (стадия исчезает)
summarise([0.0,10.0,20.0],[1.0,11.0,21.0]) -> ratio_median=1.075 ci=[1.05,1.1] n_base=3
   (CI по 2 парам, медианы по 3; в отчёте это не видно)
```

**Фикс:** хранить полную точность, округлять только при печати (`REP-2`); в `summarise` считать пары кортежами, отбрасывать неполные до статистики и печатать `n_pairs` (сколько пар реально вошло в CI) и `n_skipped_zero_base`.

### MC-9 · MEDIUM · CI и p проверяют разные гипотезы; вердикт игнорирует p

**Где:** `paired_ab.py:127` (`diffs = o - b`, среднее разностей), `:140` (медиана отношений), `:151-152`.

**Что не так:** `ratio_ci95` — интервал для медианы отношений, `p_permutation` — для среднего разностей в исходной шкале; это разные функционалы (и разные гипотезы). Вердикт `significant` считается только по CI, поэтому в таблице спокойно стоят «effect» и p=0,25 рядом. При n=3 иначе и быть не может: p_min = 0,25, а CI уже может не содержать 1,0.

**Доказательство (`probe.py`):**

```text
n=3, base [100,101,99], on [130,128,131] ->
  ratio=1.3  ci=[1.267, 1.323]  p=0.2536  significant=True  (p_min=0.2500)
n=3, шум -> ratio=1.01 ci=[0.98,1.01] p=1.0 significant=False
```

**Фикс (согласовано с §8 прошлого ревью):** один функционал на метрику — `d_i = ln(on_i/base_i)`, оценка `exp(median d)`, интервал бутстрэпом по парам, тест — знаковый перестановочный на `d`; либо `exp(mean d)` + t-интервал + тот же тест. Пока не переделано — либо не печатать p рядом с вердиктом, либо печатать его как справочный и явно писать в шапке, что решение принимается по CI.

Пустые массивы обработаны: `summarise` требует `n >= 3` и равенства длин (`:138-139`), новый guard `all baseline values are zero` (`:141-142`) закрывает падение `statistics.median` на пустом списке. Сам `bootstrap_ci([])` по-прежнему падает `StatisticsError` (`probe.py`), но через `summarise` недостижим — это нормально для внутренней функции, тест на это не нужен.

---

## 5. `analyze_stages.py` (вопрос 5)

### MC-10 · HIGH · отсутствующая метрика читается как ноль

**Где:** `analyze_stages.py:28-32` (`number`), `:51-60` (цикл стадий).

**Что не так:** `float(row.get(name) or 0)` — если колонки нет в CSV (`row.get` → `None`), получается 0.0; если ячейка пустая — тоже 0.0. Guard, добавленный в этом коммите, ловит только `'n/a'`/`'x'` (`None`), а сэмплер пишет именно пустые строки (`sample_metrics.py:86`, `:141`), а не `'n/a'`. В результате `profile()` выдаёт полный список из 19 стадий, большинство — нули: «стадия не измерялась» превращается в «стадия стоит 0 мкс/транзакцию».

**Доказательство (`probe_absent.py`; samples.csv только с `Duckdb_cdc_applied` и `Duckdb_cdc_apply_us`):**

```text
stage keys emitted: 19
stage keys with 0.0: 17
sample: ['decode_us_per_tx_us', 'injection_us_per_tx_us', 'merge_us_per_tx_us', ...]
```

Плюс `probe.py`: последняя строка `apply_us=''` → `profile` возвращает `apply_us_per_tx_us: 0.0` (и все остальные 0.0), а не «нет профиля»/«стадия пропущена». Причём тест `analyze_stages:number` (`tests/bench_stats_test.py:114`) прямо закрепляет `'' -> 0.0` («an empty value reads as zero»), то есть фиксирует поведение, противоположное правилу харнесса (`common.sh:12-13`).

**Фикс:** `number()` должен возвращать `None` для отсутствующего ключа и пустой строки:

```python
def number(row, name):
    raw = (row.get(name) or '').strip()
    if not raw:
        return None
    try:
        return float(raw)
    except ValueError:
        return None
```

и в `profile()` для `applied`: `None` в первой/последней строке → `None` целиком; для стадии: `None` → `continue` (как сейчас для `'n/a'`). Тогда `profile` на файле без колонок вернёт только реально измеренные стадии (или пустой словарь).

### MC-11 · MEDIUM · `and p[stage]` выбрасывает легитимные нули

**Где:** `analyze_stages.py:92-93`.

**Что не так:** `b = [p[stage] for p in picks['base'] if stage in p and p[stage]]` — значение `0.0` ложно, поэтому прогоны с нулевой стадией выпадают из списков. Для `keys_create_us` ноль — это и есть измеряемый механический эффект (`key_table_reuse`: таблица переиспользуется, создания нет); если ON-рука даёт 0 во всех прогонах, `o` пуст, `if not b or not o: continue` (`:94`) — и главная строка отчёта исчезает.

**Доказательство (`probe_stages.py`):**

```text
base keys_create_us = 5.0 us/tx (delta 1500 на 300 транзакций); on = [0,0,0]
report keys: ['apply_us_per_tx_us', 'cpu_per_tx_us']
keys_create_us present: False
```

**Фикс:** `if stage in p and p[stage] is not None`; нули оставлять. Заодно `ratio` при `mb == 0` печатать как `None`/`inf` с пометкой, а не терять строку.

### MC-14 · LOW · `seconds`, дубль `cpu_per_tx_us`, `series()` без предупреждений

**Где:** `analyze_stages.py:50`, `:61`, `:65-76`, `:85-86`.

* `out['seconds'] = len(rows)` — это число строк сэмплера, а не секунды окна; при пропущенных сэмплах врёт. Фикс: `last_epoch - first_epoch` (колонка `epoch` есть) или переименовать в `samples`.
* `out['cpu_per_tx_us'] = apply_us_per_tx_us` (`:61`) — дубль, который затем попадает в отчёт как отдельная строка (в тесте `analyze_stages:main_report` это закреплено). Либо убрать, либо документировать как алиас и не выводить в `main()`.
* `series()` молча пропускает префикс, у которого нет одной из рук (`main():85-86`): если все ON-прогоны упали, отчёт просто не содержит тоггла — та же selection bias, что `MC-4`, без следа. Фикс: писать в отчёт `{'missing_arm': 'on', 'runs_seen': N}` и предупреждение в stderr.
* `series()` ищет строго `run-1`; при `--runs > 1` остальные прогоны игнорируются без сообщения. Для текущего драйвера (`--runs 1`) это нормально, но анализатор общий.

---

## 6. Тесты (вопрос 6)

### MC-13 · MEDIUM · новое поведение не покрыто

**Где:** `tests/bench_stats_test.py` (531 строка, 33 кейса, все PASS).

**Что не так:** ровно тот код, который закрывал блокеры, тестов не имеет: `grep -c` по файлу — `usable` 0, `run_status` 0, `P.main` 0, про `--artifacts` только в списке флагов `cli_help`, `seed` — только про bootstrap/permutation. Путь `run-1` покрыт косвенно (`make_run` создаёт `<label>/run-1/samples.csv`, `:92-96`), но fallback на `label/samples.csv`, отрицательная дельта в `read_stages`, пустая/нечисловая ячейка и главный цикл — нет. `analyze_stages` покрыт лучше (14 кейсов), но `profile_skips_bad_stage` проверяет только `'n/a'`, не `''`, и никто не проверяет, что отсутствующая колонка не даёт 0.0 (`MC-10`) и что нулевая стадия не исчезает (`MC-11`).

**Фикс — добавить кейсы (в стиле файла, stdlib only):**

1. `paired_ab:usable` — матрица: `ok`+rc0 → True; `ok`+rc3/75/1 → False; `partial` → False; нет `meta.json` → False; битый JSON → False; `ok`+`hold_effective=0` → False. `tempfile`, как в существующих кейсах.
2. `paired_ab:read_stages_empty_cell` — последняя ячейка пустая → стадии нет (после фикса `MC-2`); сейчас `0.0` — тест должен фиксировать новое поведение.
3. `paired_ab:read_stages_counter_reset` — `last < first` по стадии → `None`/`{}`, а не последнее значение (симметрично `analyze_stages:profile_counter_reset`, который закрепляет обратное — его тоже надо переписать).
4. `paired_ab:read_stages_legacy_path` — `samples.csv` только в label → `{}` (если fallback убрать) или явно зафиксировать fallback.
5. `paired_ab:main_skips_failed_pair` — подменить `P.run_once`, `P.read_tps`, `P.read_stages` (как в `/tmp/rev-measure-code/probe_main*.py`), 4 пары, падение одной руки → в `paired.json` 1 `skipped`, списки `base`/`on` длины 3 и выровнены; `paired.md` содержит фактическое число пар (после `MC-4`).
6. `paired_ab:main_all_failed` — код возврата не 0 и/или `status: failed` в `paired.json` (после `MC-4`).
7. `paired_ab:run_once_passes_artifacts` — подменить `subprocess.run`, проверить `--artifacts` и (после `MC-12`) `--seed` в argv.
8. `analyze_stages:number_missing` — `number({}, 'x')` → `None` (после `MC-10`); `analyze_stages:zero_stage_kept` — ON `[0,0,0]` не исчезает (после `MC-11`).

Пункты 1, 2, 5 — самые важные: они фиксируют именно те свойства, ради которых делались правки. Без них следующая правка может молча вернуть `TRAP-1`.

---

## 7. Воспроизводимость (вопрос 7)

### MC-12 · MEDIUM · seed рандомизирует порядок, но не данные, и порядок не записан

**Где:** `paired_ab.py:32-41` (команда), `:164` (`--seed`), `:182` (`gen.shuffle`), `:170-171` (report), `:223` (md).

**Что не так:** `--seed` в драйвере — только seed перемешивания порядка (`random.Random(a.seed)`), и он честно печатается в md/JSON. Но в `run_cdc_apply.sh` seed *данных* по умолчанию `date +%s + RUN_INDEX` (`run_cdc_apply.sh:430`, `:481`), при `--runs 1` это просто текущая секунда: у base и ON одной пары гарантированно разные строки, а при повторном запуске кампании — другие. То есть «seed 7» в отчёте не означает, что кампанию можно повторить: повторятся только порядок пар и статистические ресэмплы (у них константы 1 и 2, `:114`, `:125`). Порядок каждой пары (`order`) тоже не пишется — восстановить его можно только по `started_at` из `meta.json` каждого прогона, которого в `paired.json` нет. `artifacts`, commit харнесса и `started_at`/`finished_at` в отчёте отсутствуют.

**Доказательство (`probe_cmd.py`):**

```text
bash .../run_cdc_apply.sh --scenario drain --runs 1 --fill-seconds 30 --table-size 1000001 \
  --artifacts local/artifacts/bench --label L-base-1
bash .../run_cdc_apply.sh ... --label L-on-1 --set duckdb_cdc_exp_sort_keys=ON
harness --seed passed: False | --artifacts passed: True
```

**Фикс:** (а) `--seed` в харнесс, одинаковый для обеих рук пары: `seed = a.seed * 1000 + pair` (sysbench seed — uint, ограничение проверить), и писать его в `paired.json`; (б) писать в `pairs` массив `{pair, order, seed, base_dir, on_dir, started_at, finished_at}` (время уже есть в `meta.json`); (в) писать в шапку md/JSON `artifacts`, `git_commit` (`git -C REPO rev-parse --short HEAD`), `seed_stats = [1, 2]`. Это ~15 строк и закрывает половину `REP-1` прошлого ревью.

### MC-17 · LOW · документация расходится с кодом

**Где:** `docs/bench.md:449` («5–10 пар»), `:456` и `:1478` (`--pairs 8 --seed 7`), `:454` (Holm); код — `paired_ab.py:159` (`--pairs 6`), Holm отсутствует (`MC-5`).

**Что не так:** читатель документа считает, что драйвер по умолчанию делает 8 пар и поправку Holm; на деле — 6 пар и 96 несокорректированных сравнений. После `MC-4`/`MC-5` документацию надо обновить вместе с кодом: указать фактический минимум пар, правило `n_min = ceil(1 + log2(m/0.05))` и судьбу Holm.

**Фикс:** обновить `docs/bench.md` одновременно с исправлениями; в `--help` печатать, что `--pairs` — запрошенное число, а фактическое будет в отчёте.

---

## 8. Что проверено и что осталось

**Проверено.**

* Прочитаны: `bench/paired_ab.py`, `bench/analyze_stages.py`, `tests/bench_stats_test.py`, `bench/lib/common.sh` (статус, meta, сэмплер, фикстура), `bench/run_cdc_apply.sh` (drain/hold/exit-коды/cleanup/сборка артефактов), `bench/summarize.py` (windows, `rows_in_window`, `counter_metrics`, label rollup), `bench/remote/sample_metrics.py` (формат CSV, пустые значения), `bench/tools/write_meta.py`, `tests/bench_python.sh`, `docs/bench.md` (§ «Статистика», § 9c), `docs/reviews/paired-design-review.md`.
* Прогнаны 33 юнит-теста (`python3 tests/bench_stats_test.py`) — все PASS; проверено, что CI и Makefile их запускают (`Makefile:67`, `.github/workflows/ci.yml:128`).
* Проверено на синтетике (скрипты в `/tmp/rev-measure-code/`, в репозиторий не добавлялись):
  * `usable()` — матрица из 11 случаев, включая `partial`, `hold_effective=0`, rc=3/75/1, отсутствующий и битый `meta.json`;
  * `read_stages` — путь, fallback, пустой файл, 2 строки, пустая ячейка, `'n/a'`, сброс счётчика, пустой `applied`;
  * главный цикл с подменённым `run_once`: благополучные пары, падение одной руки, partial, отсутствие tps, пропуск стадии в разных парах, полный провал, композиция команды;
  * `summarise` — нулевые базы, один нулевой base, n=3 с «effect» и p=0,25, пустые списки;
  * `analyze_stages` — `number('')`/`number('n/a')`, профиль без колонок стадий, легитимные нули, `series()` с одной рукой;
  * интеграция: синтетический label с `run-1/{meta.json,samples.csv,events.jsonl}` прогнан через настоящий `bench/summarize.py`; `read_tps` вернул 333.3, `read_stages` — стадии из `run-1`.
* Арифметика Holm/FWER и p_min — численно (`probe.py`).

**Не проверено.**

* Реальные прогоны на стенде: docker не вызывался, нагрузка не гонялась, поэтому фактическая раскладка `run-1/*`, реальные `meta.json`, поведение сэмплера на живом сервере и реальный CV не измерялись. Всё, что касается `settings-replica.txt`, `events.jsonl`, `settle_backlog`, проверено по коду.
* Не проверено, как ведёт себя `summarize.py` на label с несколькими прогонами (в драйвере всегда `--runs 1`).
* Не проверялись `live`/`paced` сценарии: драйвер всегда `--scenario drain`, а `usable`/`read_stages` заточены под drain (`hold_effective`, `release..cleared`).

**Осталось (по приоритету).**

1. `MC-1` и `MC-5` — без них выводы по-прежнему могут быть A/A и содержать ~5 ложных «эффектов» на кампанию из 8 тогглов.
2. `MC-2` и `MC-3` — числа стадий; `MC-10`/`MC-11` — таблица `analyze_stages`.
3. `MC-4`, `MC-6`, `MC-7` — отчётность и сопоставление пар (это же закроет `TRAP-7`).
4. `MC-8`, `MC-9` — перейти на один функционал (`ln(on/base)`), убрать округление до статистики.
5. `MC-12` — seed/порядок/пути в отчёте.
6. `MC-13` — тесты 1, 2, 5 из списка.
7. Мелочи `MC-14`–`MC-17`.

После этого — A/A-калибровка в том же окне и только потом кампания; заодно проверить, что `spool_read_us` в окне `release..cleared` действительно стабильнее, чем в старом «по всему файлу» (прогноз: в 6-25 раз меньше и с меньшим CV).

## Ревью: парный A/B-драйвер и методика `bench/paired_ab.py`

> Источник: `docs/reviews/paired-design-review.md`

| | |
|---|---|
| Дата | 2026-12-14 |
| Ревизия | `bench/paired_ab.py` — версия из коммита `00523a8` (на момент чтения файл был ещё untracked), sha256 `389ad166…`, 195 строк. **Рабочее дерево менялось во время ревью**: `docs/bench-methodology.md` и `docs/features-local-bench.md` правятся параллельно, поэтому номера строк в них — по состоянию на 02:27 (`6e0e3bb…` и `3906f07…`) и могут сдвинуться; названия разделов стабильны |
| Объём ревью | `bench/paired_ab.py` (195 строк); методика — `docs/bench-methodology.md`, раздел «Статистика»; `docs/features-local-bench.md:556-615` (§9b), `docs/pre-run-gate.md:40-42`; исполнитель — `bench/run_cdc_apply.sh`, `bench/lib/common.sh`, `bench/summarize.py`, `bench/analyze_stages.py` |
| Условия | Стенд на этом хосте не поднят, тяжёлые прогоны не запускались. Код проверен чтением и прогоном чистых функций на синтетике; мощность и свойства оценок — аналитически и симуляцией (скрипты в `/tmp/rev-stats`, в репозиторий не добавлялись) |

Формат находки: **severity**, **файл:строка**, **доказательство**, **фикс**.

---

## 0. Итог

Драйвер реализует заявленную схему (пара, случайный порядок, отношение, bootstrap, перестановочный тест), но **два дефекта делают результат недостоверным при любом числе прогонов**: стадии не читаются вообще, а любой сбой прогона превращается в отношение 0,0 и в «эффект» с CI `[0,0]`. Кроме того, реализованное правило принятия решения (`CI вне 1,0`, α=0,05 на каждое из 88-96 сравнений) **не может сработать так, как записано в методике**: при 6 парах минимально достижимый точный p равен 0,031, а порог Holm для 88 сравнений — 0,00057, то есть документированная схема «5-10 пар + Holm» внутренне противоречива.

| # | Severity | Файл:строка | Суть | Вопрос |
|---|---|---|---|---|
| `TRAP-2` | **BLOCKER** | `bench/paired_ab.py:58` | Стадии читаются из `<label>/samples.csv`, харнесс пишет `<label>/run-1/samples.csv`; все 11 стадий молча пропадают — остаётся только TPS | 6 |
| `TRAP-1` | **BLOCKER** | `bench/paired_ab.py:38,158,163` | Упавший/частичный прогон → `0.0` → отношение 0,0, CI `[0,0]`, `significant: true` | 6 |
| `CI-1` | HIGH | `bench/paired_ab.py:113,118-121,186-189` | `ratio_median` — медиана отношений, а не `on/base`; колонки не сходятся между собой (медиана расхождения 4,7 %, p90 12,5 %) | 2 |
| `CI-5` | HIGH | `bench/paired_ab.py:113` | `if b` выбрасывает пары с нулём, но проверка длин этого не видит → CI на другом числе пар | 2 |
| `PERM-1` | HIGH | `bench/paired_ab.py:98-107` | Тест — среднее **разностей** в исходной шкале; один выброс переворачивает вывод (5 пар ×0,90 + 1 пара ×1,60 → 0,991) | 3 |
| `MULT-1` | HIGH | `bench/paired_ab.py:123,185` | Поправки на множественность нет вовсе (88-96 сравнений): FWER 98,9-99,3 %, ожидаемо 4,4-6,2 ложных «эффекта» | 4 |
| `MULT-2` | HIGH | `bench/paired_ab.py:130` vs `docs/bench-methodology.md` («Статистика», п. 3 и 8) | При `--pairs 6` и Holm по 88 сравнениям значимый результат математически невозможен (p_min 0,031 > 0,00057); при m=8 нужно n≥9 | 4 |
| `POW-1` | HIGH | `bench/paired_ab.py:130` | `--pairs 6` даёт MDE 52 % по TPS и 6,3 % по стадиям (α=0,05); 10 % по TPS требуют 77 пар | 5 |
| `TRAP-3` | HIGH | `bench/paired_ab.py:33-40` | `--artifacts` не передаётся в `run_cdc_apply.sh` → при не-дефолтном корне прогоны пишутся в дефолт, читаются из указанного, весь отчёт — нули | 6 |
| `TRAP-4` | HIGH | `bench/paired_ab.py:32-40` | Статус прогона, `partial_reasons`, `hold_effective`, `backlog_at_release`, `applied`, размер фикстуры не проверяются | 6 |
| `TRAP-5` | HIGH | `bench/paired_ab.py:32-40` | Не проверяется, что base-прогон действительно с тогглом OFF (`settings-replica.txt` пишется, но не читается) → возможен A/A под видом A/B | 6 |
| `RNG-2` | HIGH | `bench/paired_ab.py:143-146` | Тогглы идут последовательными блоками: 1-й тоггл меряется в 02:00, 8-й — в 09:00; сравнение тогглов между собой недействительно | 1 |
| `RNG-1` | MEDIUM | `bench/paired_ab.py:150-151,141` | Порядок внутри пары случаен, но не сбалансирован (22 % шанс дисбаланса ≥2 при n=6) и нигде не записывается | 1 |
| `RNG-3` | MEDIUM | `bench/paired_ab.py:150-164` | Внутрипарный дрейф не устраняется, только усредняется; блок ABBA убирает линейный дрейф точно | 1 |
| `RNG-4` | MEDIUM | `bench/paired_ab.py:32-37` | `--seed` не передаётся: каждая рука заливает **другой** набор данных (по умолчанию seed = время + номер) | 1 |
| `CI-2` | MEDIUM | `bench/paired_ab.py:87-95` | Перцентильный bootstrap медианы при n=6 недопокрывает: 0,93 вместо 0,95 → фактический α ≈ 6-7 % | 2 |
| `CI-3` | MEDIUM | `bench/paired_ab.py:87` | BCa при n=6-10 не помогает (0,90-0,93 против 0,93-0,94 у перцентиля) — чинить надо не методом интервала | 2 |
| `PERM-2` | MEDIUM | `bench/paired_ab.py:103` | 10 000 раундов при n≤12 не нужны: точное перечисление 2^n; p_min = 2^(1-n), при n=6 это 0,03125 | 3 |
| `PERM-3` | MEDIUM | `bench/paired_ab.py:122-123` | CI по медиане отношений и p по среднему разностей проверяют разные гипотезы; расхождение 2,5 % под нулём и 6 % при эффекте 10 % | 3 |
| `POW-2` | MEDIUM | `bench/paired_ab.py` (нет A/A) | Нет A/A-калибровки и нет оценки σ_d/MDE в отчёте — разрешение кампании неизвестно | 5 |
| `TRAP-6` | MEDIUM | `bench/paired_ab.py:81-82` | Сброс счётчика посреди прогона маскируется `delta = last`; документация требует выбраковывать такой прогон | 6 |
| `TRAP-7` | MEDIUM | `bench/paired_ab.py:157-164,168` | Пропущенная метрика ломает сопоставление пар (списки вместо пар) или молча удаляет стадию | 6 |
| `TRAP-8` | MEDIUM | `bench/paired_ab.py:32-40` | Код возврата 75 (занят lock), 1 (ошибка `--set`) и занятый `--label` тоже дают 0,0 | 6 |
| `RNG-5` | LOW | `bench/paired_ab.py:149` | Нет прогревочного прогона и правила выброса первой пары (документация: первый прогон блока — прогревочный) | 1 |
| `CI-4` | LOW | `bench/paired_ab.py:95` | Квантили берутся как 2,51 %/97,49 % (асимметрично); 10 000 ресемплов при n=6 избыточны | 2 |
| `TRAP-9` | LOW | `bench/paired_ab.py:43-54` | TPS парсится из русского markdown и берётся колонка run-1, а не медиана; отсутствующая строка → `None` → 0,0 | 6 |
| `REP-1` | LOW | `bench/paired_ab.py:141,171,190` | В `paired.json` нет путей, времени, порядка, статусов; `paired.md` пишется только в конце; `--pairs < 3` гоняет прогоны и молча теряет результат | — |
| `REP-2` | LOW | `bench/paired_ab.py:83` | Стадии округляются до 4 знаков **до** статистики → нули и связи, пары выпадают | — |
| `REP-3` | LOW | `bench/paired_ab.py:25-29` | `STAGES` — 11 стадий из 18 в `analyze_stages.py:14-19`; выбор не обоснован, отсутствующие в отчёте не перечислены | 4 |

Счёт сравнений: 8 тогглов × (11 стадий + TPS) = **96**, а не 88. «88» — это только стадии; TPS добавляет ещё 8 сравнений, и именно TPS хуже всего обеспечен мощностью.
---

## 1. Вопрос 1: рандомизация порядка и дрейф

### RNG-1 · MEDIUM · порядок случаен, но не сбалансирован и не записан

**Где:** `bench/paired_ab.py:150-151` (`gen.shuffle(order)`), отчёт — `bench/paired_ab.py:141`.

**Доказательство.** На каждую пару берётся 50/50, это корректно. Но баланс не гарантируется: при n=6 вероятность дисбаланса 2 и более равна

```
P(|X-3| >= 2), X ~ Bin(6, 0.5) = 1 - (15+20+15)/64 = 0.219
P(|X-4| >= 2), X ~ Bin(8, 0.5) = 1 - 238/256        = 0.070
```

При 5:1 остаточный сдвиг от линейного дрейфа равен `(2b-n)/n * g = 0.67*g`, где `g` — дрейф за интервал между руками пары. При `g` около 0,5 %/прогон это 0,3 %, при `g` около 2 % — 1,3 %, то есть на уровне эффектов, которые ищутся по стадиям. Ни порядок, ни `g` в отчёте не появляются, поэтому проверить баланс задним числом нельзя.

**Фикс.** Сбалансированная рандомизация: сгенерировать знаковый вектор из ровно `n/2` «base-first» и `n/2` «on-first» (для нечётного n — ceil/floor), перемешать его и назначить парам. Записывать в `paired.json` порядок каждой пары, `started_at`/`finished_at` (они уже есть в `meta.json` каждого прогона) и номер блока.

### RNG-2 · HIGH · тогглы идут последовательными блоками

**Где:** `bench/paired_ab.py:143-146` — внешний цикл по `a.toggles` без перемешивания и без чередования.

**Доказательство.** При 8 тогглах и 6 парах каждый тоггл занимает ~12 прогонов по ~4 мин, это ~50 мин (оценка длительности прогона — `docs/features-local-bench.md:443`), вся кампания — 6-8 ч. Тоггл `key_table_reuse` измеряется в начале окна, `key_arena` — в конце. Внутри каждого тоггла сравнение честное, но таблица из 8 тогглов в отчёте провоцирует межтоггловое сравнение («эффект 0,21 против 0,71»), а оно смешано со временем: фоновая нагрузка, температура, заполнение диска и рост фикстуры к концу кампании другие. `docs/features-local-bench.md:189` прямо называет рост фикстуры источником дрейфа («каждая следующая пара идёт по более грязной таблице: delete дороже»).

**Фикс.** Чередовать тогглы по кругу: раунд = одна пара на каждый тоггл, порядок тогглов внутри раунда перемешивается. Раунд — единица блокировки (блок). Если кампания разбита на два временных окна (ночь/утро), это два блока, и эффект тоггла считается в каждом блоке отдельно; вывод — только при совпадении знака в обоих блоках (это уже требование `docs/features-local-bench.md:230-232`).

### RNG-3 · MEDIUM · остаточный дрейф внутри пары не устраняется

**Где:** `bench/paired_ab.py:150-164`.

**Доказательство.** Пара — это два соседних прогона, но между ними стоит полный `preflight` харнесса (`run_cdc_apply.sh` на каждый прогон), то есть разрыв в 1-2 мин. Если лог-метрика дрейфует со скоростью `g` за прогон, то `d_i = delta +- g*D`; случайный порядок даёт `E[d]=delta`, но `Var[d] = 2*s^2 + (g*D)^2`. Дрейф не исчезает, он превращается в шум. Блок ABBA (A B B A, две пары с противоположным порядком) убирает линейный дрейф точно: `d1 = delta + g*D`, `d2 = delta - g*D`, среднее по блоку `= delta`. По сравнению с двумя случайными парами (4 прогона) дисперсия среднего падает с `s^2 + (g*D)^2/2` до `s^2`.

**Фикс.** Заменить случайный порядок на ABBA/BAAB-четвёрки (2 пары), анализ — по блокам из 4 прогонов; при этом внутри блока сохраняется и рандомизация (случайно ABBA или BAAB). Пара как единица анализа остаётся, но `d` усредняется по четвёрке.

### RNG-4 · MEDIUM · у рук разные данные: `--seed` не передаётся

**Где:** `bench/paired_ab.py:32-37` (команда без `--seed`); `bench/run_cdc_apply.sh:84,430,481` — по умолчанию seed = `date +%s + RUN_INDEX`.

**Доказательство.** `RUN_INDEX` внутри одного вызова всегда 1, поэтому seed = текущая секунда: у базы и у ON он гарантированно разный. Значит, заливка генерирует разные строки, и состав бэклога (какие ключи удаляются/мержатся) отличается между руками. Для метрик стадий это дополнительный источник дисперсии, которого легко избежать.

**Фикс.** Передавать `--seed` в `run_cdc_apply.sh`, одинаковый для обеих рук пары (например, `1000 + pair`), и записывать его в `paired.json`.

### RNG-5 · LOW · нет прогревочного прогона

**Где:** `bench/paired_ab.py:149` — цикл начинается сразу с пары 1.

**Доказательство.** `docs/features-local-bench.md:191` требуют считать первый прогон блока прогревочным и не включать в решение: после `prepare` буферный пул и кэш страниц холодные. В драйвере такого правила нет.

**Фикс.** Один прогревочный прогон до кампании (вне пар) или явный выброс первой пары с записью в отчёт.

### Ответ на вопрос «надо ли блокировать по времени суток»

Да, но это не первое средство. Порядок по важности: (1) ABBA-блоки убирают медленный дрейф детерминированно; (2) чередование тогглов по кругу и блоки по 10 пар убирают смешение тогглов со временем; (3) ночное/утреннее окно — это два разных блока, и эффект должен подтвердиться в обоих; (4) записывать `started_at`, `loadavg`, размер фикстуры на прогон, чтобы отделить «машина была занята» от эффекта. Простое «мерить в одно и то же время суток» не помогает, если внутри окна идут чужие задачи (пилот это и показал: 21-28 % при GPU-задачах и пересборках, `docs/features-local-bench.md:600-603`).

---

## 2. Вопрос 2: bootstrap CI

### CI-1 · HIGH · оценка эффекта не соответствует показанным колонкам

**Где:** `bench/paired_ab.py:113` (`ratios = [o / b ...]`), `:118-121` (`base_median`, `on_median`, `ratio_median`), `:186-189` (строка таблицы).

**Доказательство.** В таблице печатаются `base_median`, `on_median` и `ratio_median`, но `ratio_median` — это медиана **отношений по парам**, а не `on_median / base_median`. Читатель пересчитает отношение по двум соседним колонкам и получит другое число. Симуляция (n=6, CV 21 %, 20 000 повторов):

```
|median(ratios) - med(on)/med(base)| / med(on)/med(base):
  медиана 4,7 %   p90 12,5 %   p99 21,2 %   max 45,6 %
```

То есть типичное расхождение между «отношением» и двумя медианами — 4,7 %, а это ровно масштаб эффектов по стадиям. Дополнительно медиана отношений смещена: при истинном отношении 1,00 медиана оценок = 1,0032, у `med(on)/med(base)` = 0,9990, у `exp(mean log)` = 1,0001. Смещение мало, но оно складывается с расхождением.

**Фикс.** Печатать согласованный набор и назвать оценку явно. Минимум — добавить колонку `rho = exp(median(ln(on/base)))` и колонку `med(on)/med(base)`, а `ratio_median` переименовать в `median_pair_ratio`, чтобы её нельзя было спутать с отношением медиан. Идеально — перейти на `rho = exp(median d_i)` как основную оценку (см. §8).

### CI-2 · MEDIUM · перцентильный bootstrap при n=6 недопокрывает

**Где:** `bench/paired_ab.py:87-95`.

**Доказательство.** Симуляция под нулём (истинное отношение 1,0), 700-800 повторов, B=1500-2000, статистика — ровно та, что в коде (медиана отношений):

```
CV 3 %  n=6  покрытие 0,930   n=10 0,941   n=16 0,934
CV 21 % n=6  покрытие 0,925-0,943  n=10 0,940   n=16 0,939
```

Вместо 0,95 интервал даёт 0,93-0,94. Это значит, что фактический alpha одного сравнения — 6-7 % вместо 5 %, а при 96 сравнениях ожидаемое число ложных «эффектов» растёт с 4,8 до 5,8-6,2. Причина не в «отношениях»: бутстрэп по отношениям как таковой корректен (пары независимы, ресемплинг i.i.d. по парам — законно). Причина в том, что при n=6 выборочное распределение медианы грубое, а перцентильный метод имеет ошибку покрытия O(n^-1/2).

**Фикс.** (1) поднять минимум до n≥10 — при n=10 покрытие уже 0,94; (2) предпочесть интервал Стьюдента по логарифмам (`exp(d_bar +- t*s/sqrt(n))`) — в симуляции он дал 0,941-0,961 и не требует ресемплинга; (3) бутстрэп оставить как проверку устойчивости. Ресемплировать надо **пары** (индексы), а статистику считать на логарифмах: `exp(median(ln r*))`.

### CI-3 · MEDIUM · BCa не нужен: при n=6-10 он хуже

**Где:** `bench/paired_ab.py:87`.

**Доказательство.** Симуляция того же дизайна, BCa по той же статистике (медиана отношений; z0 из бутстрэпа, ускорение из jackknife):

```
CV 3 %  n=6  percentile 0,930  BCa 0,901   n=10 0,941/0,927   n=16 0,934/0,939
CV 21 % n=6  percentile 0,943  BCa 0,910   n=10 0,940/0,917   n=16 0,939/0,933
```

BCa — метод второго порядка, его преимущество проявляется при n≥15-20 и на скошенных статистиках; при n=6 jackknife-ускорение оценивается по 6 точкам и только добавляет шум. Для среднего по нормальным данным BCa тоже не спасает: 0,868 против 0,865 у перцентиля при n=6 (номинал 0,95; t-интервал — 0,948). Поэтому ответ на «не нужен ли BCa»: **не нужен**, и он не является лекарством от малого n.

**Фикс.** Никакого BCa. Если нужен именно бутстрэп — studentized (bootstrap-t), он исправляет покрытие, а не BCa. Но дешевле t-интервал по логарифмам.

### CI-4 · LOW · индексация квантилей и избыточные ресемплы

**Где:** `bench/paired_ab.py:95`.

**Доказательство.** `medians[int(0.025*resamples)]` = `medians[250]` — это 251-й элемент из 10 000, то есть 2,51 %, а `medians[int(0.975*resamples)-1]` = 97,49 %. Асимметрия 0,01 п.п. — на результат не влияет, но код выглядит так, будто квантили считаются правильно. При n=6 число различных ресемплов `6^6 = 46 656`, и 10 000 ресемплов дают CI с ~50 атомами — точность выше 1 000 бессмысленна.

**Фикс.** `lo = medians[math.floor(0.025*B)]`, `hi = medians[math.ceil(0.975*B)-1]` или `statistics.quantiles`; `B=2000` достаточно; проверять, что `B` чётное.

### CI-5 · HIGH · `if b` рвёт пары и прячет нули

**Где:** `bench/paired_ab.py:113`.

**Доказательство.** `ratios = [o / b for b, o in zip(base, on) if b]` — если в базе оказался `0.0` (а драйвер сам его туда кладёт, см. `TRAP-1`), пара выпадает из CI, но `len(base) == len(on)` уже проверено раньше (`:111`), и никакого предупреждения нет. Проверено на реальной функции:

```
summarise([10.0, 0.0, 10.5, 11.0, 10.2, 10.8], [10.3, 10.7, 10.5, 11.2, 10.4, 10.9])
-> ratio_median = 1.018, CI = [1.0, 1.03], но медианы посчитаны по 6 парам, а отношение по 5
```

**Фикс.** Считать пары явными кортежами, отбрасывать неполные пары до статистики и печатать `n_pairs` рядом с каждой метрикой. Никогда не подставлять 0 вместо отсутствующего значения.

---

## 3. Вопрос 3: перестановочный тест

### PERM-1 · HIGH · тестируется среднее разностей в исходной шкале

**Где:** `bench/paired_ab.py:98-107`.

**Доказательство.** `diffs = [o - b ...]`, статистика — `abs(mean(diffs))`. Это аддитивная модель на данных, которые аддитивными не являются (шум мультипликативный, 21-28 % от уровня). Последствия: (1) тест доминируется самой шумной парой; (2) один выброс-чекпойнт переворачивает вывод. Пример на числах: 5 пар с отношением 0,90 (ускорение 10 %) и одна пара с отношением 1,60 (чекпойнт):

```
median(ratio) = 0.90                                -> эффект -10 %
mean(log ratio) = (5*ln0.9 + ln1.6)/6 = -0.0095    -> отношение 0.991, эффекта нет
mean(log ratio) без выброса = -0.105                -> -10 %
```

То есть тест на среднем разностей не устойчив, а тест на среднем логарифмов чувствителен к выбросу — оба плохи, пока нет правила выбраковки прогона (`TRAP-4`).

**Фикс.** Статистика — `d_i = ln(on_i) - ln(base_i)`: (а) знаковый перестановочный тест на среднем `d` (эквивалент парного t по логарифмам), либо (б) точный Wilcoxon signed-rank по `d`. Первый согласован с t-интервалом из §8, второй устойчив к выбросам. И то, и другое — совместно с правилом дисквалификации.

### PERM-2 · MEDIUM · 10 000 раундов не нужны, а p_min важнее раундов

**Где:** `bench/paired_ab.py:103` (`rounds=10000`), формула `(hits+1)/(rounds+1)` — `:107`.

**Доказательство.** Формула MC-значения p корректна, `rounds=10000` даёт SE около 0,0017 при p около 0,03 — достаточно. Но при n≤12 точное распределение знаковых перестановок содержит всего `2^n` исходов, и его можно перебрать целиком (при n=6 — 64 перестановки, мгновенно). Главное же — **минимально достижимый двусторонний p равен `2^(1-n)`**:

```
n      5       6       7       8       9      10      11      12
p_min 0.0625  0.03125 0.01563 0.00781 0.00391 0.00195 0.00098 0.00049
```

При n=6 тест физически не может дать p<0,031 — это не недостаток реализации, а свойство точного теста, и именно это ограничивает вывод (см. `MULT-2`).

**Фикс.** Для n≤12 — полное перечисление `2^n` (функция `itertools.product([1,-1], repeat=n)` или рекурсия), p = `#{|mean(s*d)| >= |mean(d)|} / 2^n`; MC оставить для n>12 с `rounds=100000`. В отчёт печатать `p_min` и пометку «тест не может быть значим при n<k».

### PERM-3 · MEDIUM · p и CI проверяют разные гипотезы

**Где:** `bench/paired_ab.py:122-123`.

**Доказательство.** Интервал строится для медианы отношений, тест — для среднего разностей. Симуляция (n=6, CV 21 %, 600 повторов):

```
истинное отношение 1,00: CI вне 1 в 6,2 %, p<0,05 в 3,7 %, расходятся в 2,5 %
истинное отношение 1,10: CI вне 1 в 12,3 %, p<0,05 в 6,3 %, расходятся в 6,0 %
```

Это значит, что в таблице могут стоять одновременно «CI [1,01; 1,06]» и «p=0,08» — и решение принимается по CI, а p выглядит как опровержение. Читатель не поймёт, какому числу верить.

**Фикс.** Один статистический функционал на метрику: либо `rho=exp(mean d)` + t-интервал + знаковый тест на `d`, либо `rho=exp(median d)` + бутстрэп-интервал + Wilcoxon. p печатать как согласованную проверку, а не как второй независимый критерий.

---

## 4. Вопрос 4: множественные сравнения

### MULT-1 · HIGH · поправки нет, а методика её требует

**Где:** `bench/paired_ab.py:123` (`significant = lo > 1.0 or hi < 1.0`), `:185` (вердикт `effect`); методика — `docs/bench-methodology.md`, раздел «Статистика», п. 8 («применяется поправка Holm; при 8 тогглах и 11 стадиях ... без поправки ожидаемо 4 ложных эффекта»).

**Доказательство.** Каждое из 96 сравнений тестируется на alpha=0,05. FWER при независимости: `1 - 0.95^88 = 98,9 %`, `1 - 0.95^96 = 99,3 %`; ожидаемое число ложных «эффектов» 4,4-4,8, а с фактическим покрытием CI 0,93 (см. `CI-2`) — 5,8-6,2. Иными словами, таблица почти гарантированно содержит несколько строк «effect», которых нет. Документ это знает, код — нет.

**Фикс.** Иерархия (см. §8): 8 первичных сравнений (по одному тогглу, заранее объявленная стадия-мишень) → Holm, alpha=0,05/8=0,00625; остальные 88-96 — исследовательские, BH с FDR 0,05, в отчёте помечены `exploratory` и не называются «эффект». Если вся матрица 88-96 объявляется подтверждающей — Holm, alpha_1=0,000568, и тогда TPS из неё исключается как недостижимый по мощности.

### MULT-2 · HIGH · при 6 парах документированная схема не может дать результат

**Где:** `bench/paired_ab.py:130` (`--pairs` default 6) против `docs/bench-methodology.md`, раздел «Статистика», п. 3 («5-10 пар») и п. 8 (Holm).

**Доказательство.** Порог Холма для первой (наименьшей) гипотезы: `0,05/88 = 0,000568`; `0,05/96 = 0,000521`; `0,05/8 = 0,00625`. Минимально достижимый точный p при n парах — `2^(1-n)` (см. `PERM-2`). Отсюда:

```
n=6:  p_min = 0,03125  > 0,00625  -> не проходит даже Holm по 8 сравнениям
n=8:  p_min = 0,00781  > 0,00625  -> не проходит m=8
n=9:  p_min = 0,00391  < 0,00625  -> первый n, проходящий m=8
n=11: p_min = 0,00098  > 0,000568 -> не проходит m=88
n=12: p_min = 0,00049  < 0,000568 -> первый n, проходящий m=88
```

То есть при `--pairs 6` и поправке Holm **ни один эффект не может быть объявлен, даже если тоггл ускоряет вдвое**. Если же поправку не применять, получаем 4-6 ложных эффектов (`MULT-1`). Это и есть противоречие между п.3 и п.8 методики.

**Фикс.** Явно задать семейство и минимальное n (таблица в §8): m=8 → n≥9 точным тестом (или n≥7 параметрическим t, если нормальность логарифмов приемлема); m=88 → n≥12 точным тестом (или n≥10 t-тестом при CV 3 % и эффекте 10 %). Убрать «5-10 пар» как универсальную рекомендацию: 5-6 пар годятся только для A/A-калибровки и пилота.

---

## 5. Вопрос 5: мощность

Модель: парный дизайн, две независимые руки на пару, лог-нормальный шум, `sigma_d = sqrt(2)*CV` в логарифмической шкале (`CV` — коэффициент вариации между одинаковыми прогонами, `s = sqrt(ln(1+CV^2))`). Двусторонний критерий, мощность 0,8, распределение — нецентральное t (не нормальное приближение, потому что n мало). Считалось численно; `CV=3 %` — медиана по стадиям, `CV=6 %` — верхняя граница диапазона 0,8-6,4 % (`docs/features-local-bench.md:561`), `CV=21 %` и `28 %` — пилотные TPS (`:600-601`).

### POW-1 · HIGH · 6 пар по умолчанию не решают задачу

**Где:** `bench/paired_ab.py:130`.

**Доказательство.** Минимально обнаружимый эффект (MDE, 80 % мощности) при `--pairs 6`:

```
стадии, CV 3 %: 6,3 % (alpha=0,05)   18,0 % (Holm m=88)
TPS,   CV 21 %: 52,4 % (alpha=0,05)  214 % (Holm m=88)
```

То есть 10-процентный эффект по стадиям при 6 парах виден только без поправки, а 20-процентный эффект по TPS не виден вообще. Документированная таблица (`docs/bench-methodology.md`, раздел «Сколько пар нужно») для TPS 21 % и эффекта 10 % даёт «~50-80 пар» — расчёт подтверждает нижнюю границу (77), но при 28 % нужно 133, а не 80; для стадий «~6-10 пар» соответствует alpha=0,05 при CV 3 % (4) и CV 6 % (9), но не соответствует Holm m=88 (10 и 21).

**Фикс.** `--pairs` по умолчанию 10; отказ запускать кампанию, если ожидаемый эффект меньше MDE при заданном n (или предупреждение в отчёт). Основная метрика — стадия-мишень (CV 3 %), TPS — описательная.

### Таблица 1. Пар на 80 % мощности, alpha=0,05 на сравнение

| CV | эффект 10 % | эффект 20 % | эффект 30 % |
|---|---:|---:|---:|
| 3 % (стадии, медиана) | 4 | 3 | 3 |
| 6 % (стадии, худший случай) | 9 | 4 | 4 |
| 21 % (TPS, пилот) | **77** | 23 | 12 |
| 28 % (TPS, загруженная машина) | **133** | 38 | 20 |

При n<6 значения 3-4 неприменимы: точный тест при n=3-5 не даёт p<0,05, а t-интервал опирается на 2-4 степени свободы. Практический минимум — 6 пар, рекомендуемый — 10.

### Таблица 2. Пар на 80 % мощности с поправкой Holm

| CV | m=8, 10 % | m=8, 20 % | m=88, 10 % | m=88, 20 % |
|---|---:|---:|---:|---:|
| 3 % | 7 | 5 | 10 | 6 |
| 6 % | 14 | 7 | 21 | 10 |
| 21 % | 126 | 37 | 181 | 54 |
| 28 % | 217 | 62 | 312 | 90 |

`m=8` — восемь первичных сравнений (по одному на тоггл). `m=88` — вся матрица стадий; видно, что подтверждать всю матрицу по TPS бессмысленно (181-312 пар на один эффект 10 %).

### Таблица 3. MDE (%) при разном n, мощность 80 %

| CV | n=6, alpha=0,05 | n=6, m=88 | n=8, alpha=0,05 | n=8, m=88 | n=10, alpha=0,05 | n=10, m=88 | n=12, m=88 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 3 % | 6,3 | 18,0 | 5,0 | 11,6 | 4,3 | 8,9 | 7,4 |
| 6 % | 12,9 | 39,1 | 10,3 | 24,4 | 8,8 | 18,6 | 15,4 |
| 21 % | 52,4 | 214 | 40,4 | 113 | 34,0 | 80,6 | 64,5 |
| 28 % | 74,6 | 354 | 56,7 | 172 | 47,3 | 119 | 93,1 |

### Таблица 4. Минимально достижимый точный двусторонний p

| n | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| p_min = 2^(1-n) | 0,0625 | 0,0313 | 0,0156 | 0,0078 | 0,0039 | 0,0020 | 0,0010 | 0,0005 |

Пороги: Holm m=8 → 0,00625; m=88 → 0,000568; m=96 → 0,000521.

**Ответ на вопрос:** при CV 3 % и эффекте 10 % достаточно 4 пар (без поправки) или 10 пар (Holm m=88); при CV 21 % и эффекте 10 % нужно 77 пар, при 20 % — 23 пары. Для 8 тогглов по 10 пар это 160 прогонов, около 10-11 ч машинного времени по оценке `docs/features-local-bench.md:443` (4 мин на прогон).

### POW-2 · MEDIUM · нет A/A и нет MDE в отчёте

**Где:** `bench/paired_ab.py` — режима A/A нет; `docs/pre-run-gate.md:40` требует A/A ≥5 прогонов в том же окне.

**Доказательство.** Драйвер не измеряет `sigma_d`: он печатает интервал, но не сообщает, какому эффекту этот интервал соответствует при данной мощности. Между тем именно `sigma_d` нужен для таблицы 1, и он зависит от окна (пилот: 21 % → 27,7 % между сериями). Без A/A невозможно отличить «эффекта нет» от «машина шумела сильнее обычного».

**Фикс.** Режим `--aa N`: пары base-vs-base, `sigma_d = sd(ln(A2/A1))`, затем `MDE = exp(t_{n-1,0.975}*sigma_d/sqrt(n)) - 1`; печатать `sigma_d`, `MDE` и `n_pairs` в шапке отчёта. A/A-пары вставлять в кампанию (например, каждая 5-я пара — A/A), чтобы шум мерился в том же окне.

---

## 6. Вопрос 6: ловушки

### TRAP-1 · **BLOCKER** · сбой прогона превращается в «эффект»

**Где:** `bench/paired_ab.py:38` (`subprocess.run(..., check=False)`), `:158` и `:163` (`base_tps.append(tps or 0.0)` / `on_tps.append(tps or 0.0)`).

**Доказательство.** Любая причина отсутствия `summary.md` — упавший прогон (код 1), частичный (код 3, строка исключена из роллапа), занятый lock (75), занятый `--label`, неверный `--set`, отсутствующий `samples.csv` — даёт `tps = None` и подставляется `0.0`. Прогон реальной функции:

```
summarise([10.0]*6, [0.0]*6) ->
  base_median=10.0, on_median=0.0, ratio_median=0.0,
  ratio_ci95=[0.0, 0.0], p_permutation=0.0324, significant=true
```

В отчёте это выглядит как «тоггл замедлил в 0 раз, p=0,03, эффект». Ошибка систематическая: если упали все ON-прогоны (например, `--set` с опечаткой падает на старте, `run_cdc_apply.sh:693-694`), итог — 100 % регрессия по всем 8 тогглам.

**Фикс.** (1) проверять код возврата: 0 — ок, 3 — частичный (в отчёт с причиной, в статистику не включать), 75 — фатально, 1/2 — фатально; (2) читать `run-1/meta.json` и требовать `status == ok`; (3) отсутствующее значение — ошибка пары, а не 0,0; (4) при первой же такой ошибке останавливать кампанию, а не продолжать.

### TRAP-2 · **BLOCKER** · стадии не читаются никогда

**Где:** `bench/paired_ab.py:58` — `samples = run_dir / samples.csv`, где `run_dir` — это `<artifacts>/<label>`.

**Доказательство.** Харнесс кладёт сэмплы в `<label>/run-1/samples.csv`: `bench/run_cdc_apply.sh:578` (переменная `RUN_DIR` = `$label_dir/run-$run_index`), `bench/lib/common.sh:1143-1151` (сэмплер пишет в `$BENCH_RUN_DIR/samples.csv`). `run_once` возвращает именно каталог label (`:40`). Проверено на макете реальной раскладки:

```
read_stages(<label>) с samples.csv в <label>/run-1/ -> {}
read_stages(<label>) с samples.csv в <label>/          -> стадии читаются
```

Следствие: **все 11 стадий всегда отсутствуют**, `entry['stages']` пуст, в отчёте остаются только TPS-строки. Это ровно та метрика, которую `docs/features-local-bench.md:556-561` и `docs/pre-run-gate.md:41` называют основной для тогглов. Отказ молчаливый: `read_stages` возвращает `{}` без предупреждения.

**Фикс.** `samples = run_dir / run-1 / samples.csv` (или искать `run-*/samples.csv` и требовать ровно один); при отсутствии — ошибка пары с сообщением. Заодно брать окно drain из `run-1/events.jsonl` (`release`…`cleared`), как это делает `summarize.py`, а не весь файл (см. `TRAP-6`).

### TRAP-3 · HIGH · `--artifacts` не доходит до харнесса

**Где:** `bench/paired_ab.py:33-40` — `--artifacts` используется только для чтения (`return REPO / args.artifacts / label`), в командную строку не передаётся; `bench/run_cdc_apply.sh:105,158` — у харнесса свой `--artifacts`.

**Доказательство.** `paired_ab.py --artifacts /data/bench` запускает прогоны без `--artifacts`, харнесс пишет в дефолт `local/artifacts/bench`, драйвер читает `/data/bench/<label>/summary.md` — файла нет, `tps = None` → 0,0 (см. `TRAP-1`). Ошибка проявляется только при не-дефолтном пути, то есть именно тогда, когда кампанию выносят на другой диск/стенд.

**Фикс.** Добавить `--artifacts` и `args.artifacts` в `cmd` и сверять, что каталог прогона существует после вызова.

### TRAP-4 · HIGH · нет правила дисквалификации прогона

**Где:** `bench/paired_ab.py:32-40` — после `run_once` читается только `summary.md`/`samples.csv`, `meta.json` не читается вообще.

**Доказательство.** Харнесс уже пишет всё нужное в `run-1/meta.json`: `status` (`bench/run_cdc_apply.sh:638`), `partial_reasons` (`bench/lib/common.sh:184`), `hold_effective`, `backlog_at_release`, `fill_applied_delta`, `table_size_requested`/`table_size_measured`, `set_overrides`, `seed`. Частичный прогон — это, например, `duckdb_cdc_apply_hold did not freeze the apply path` (`run_cdc_apply.sh:506`) или `no backlog was accumulated during the fill` (`:514`): в первом случае стадии считают работу, которой не должно быть, во втором окно drain пустое и TPS — шум. Документация (`docs/features-local-bench.md:588`; `docs/bench-methodology.md`, раздел «Чего не делать») прямо требует такие прогоны выбраковывать; драйвер их усредняет.

**Фикс.** Функция `validate_run(run_dir)` перед чтением метрик: `status == ok`, `partial_reasons` пусто, `hold_effective == 1`, `backlog_at_release > 0`, `fill_applied_delta == 0`, `fixture_consistent == 1`, файлы на месте; при провале — пара не идёт в статистику, причина пишется в отчёт. Правило выбраковки чекпойнт-прогона (всплеск `checkpoint` в `samples.csv`, `docs/features-local-bench.md:608`) тоже реализовать здесь.

### TRAP-5 · HIGH · не проверяется, что база действительно OFF

**Где:** `bench/paired_ab.py:32-40`; `bench/run_cdc_apply.sh:351-355` (`record_settings` пишет `settings-replica.txt` со всеми `duckdb%` переменными, включая `duckdb_cdc_exp_*`).

**Доказательство.** `--set` ставит значение на время одного вызова и возвращает старое на выходе. Если на стенде тоггл уже был ON, base-прогон идёт с ON, `--set toggle=ON` пишет «(was ON)», и сравнение фактически A/A — отчёт скажет «эффекта нет». Драйвер это не проверяет, хотя доказательство лежит в `run-1/settings-replica.txt` каждого прогона.

**Фикс.** Читать `settings-replica.txt`: для base — значение тоггла `OFF`, для ON — `ON`; при расхождении — брак пары. Дополнительно сверять `set_overrides` из `meta.json`.

### TRAP-6 · MEDIUM · сброс счётчика посреди прогона маскируется

**Где:** `bench/paired_ab.py:81-82` (`if delta < 0: delta = val(rows[-1])`), `:72-74` (`applied <= 0 -> {}`).

**Доказательство.** Логика скопирована из `analyze_stages.py:53-55`, но там она — эвристика для разового анализа, а здесь — основа решения. Если счётчик сбросился в середине окна, `last` содержит только работу после сброса, а `applied` — всю, то есть per-tx значение занижено на долю работы до сброса; если сбросился `applied`, стадия вообще исчезает (`{}`), и пара выпадает без причины. Документация (`docs/features-local-bench.md:588`) требует такой прогон отбраковать, а не «обработать».

**Фикс.** Проверять монотонность **всех** строк по каждому счётчику (`any(v[i+1] < v[i])`) и по `applied`; при нарушении — прогон недействителен (`TRAP-4`), без fallback. Окно — `release`…`cleared` из `events.jsonl`, а не весь файл (там fill и хвост после `cleared`, которые в знаменатель не входят).

### TRAP-7 · MEDIUM · пропущенная метрика ломает сопоставление пар

**Где:** `bench/paired_ab.py:159-164` (`setdefault(k, []).append(v)` только для присутствующих стадий), `:168` (сверка длин), `:78` (`if col not in rows[0]` — молчаливый пропуск).

**Доказательство.** Списки `base_stage[k]`/`on_stage[k]` — это значения по парам, но при пропуске в одной руке список короче, и `zip(base, on)` в `summarise` сопоставит значения из **разных** пар. Проверка `len(base) == len(on)` (`:168`) ловит только несовпадение длин; если стадия отсутствует в base пары 1 и в on пары 2, длины равны, а пары сдвинуты. Если стадия отсутствует в базе у всех пар, условие `stage in on_stage` ложно — стадия молча исчезает из отчёта, и никто не узнает, что 11 стадий превратились в 3.

**Фикс.** Собирать `pairs = [(b, o)]` и фильтровать неполные пары до статистики; печатать `n_pairs` и список отсутствующих стадий в шапке отчёта. Ориентир — `summarize.py:369-388` (`choose_metric_column` с предупреждениями): там пропуск метрики не молчит.

### TRAP-8 · MEDIUM · коды 75/1 и занятый label тоже дают 0,0

**Где:** `bench/paired_ab.py:32-40`; `bench/lib/common.sh:486` (`exit 75` при занятом lock), `bench/lib/common.sh:592-597` (`bench_die` при существующем непустом каталоге label).

**Доказательство.** 75 возвращается, если параллельно идёт другой прогон или остался живой lock-владелец; `bench_prepare_base_dir` убивает прогон, если каталог `<label>` уже непустой — то есть повтор кампании с тем же `--label` (после падения, для дозаписи) превращается в 0,0 у всех прогонов. `subprocess.run(check=False)` это скрывает.

**Фикс.** Различать коды (`TRAP-1`), при 75 — ждать/остановиться с внятным сообщением, при занятом label — добавить суффикс или `--force-label`. Проверять, что после вызова существует `<label>/run-1/meta.json`.

### TRAP-9 · LOW · TPS парсится из русского markdown и берётся run-1

**Где:** `bench/paired_ab.py:43-54` (поиск строки `разбор бэклога, tx/s`, затем `cells[1]`).

**Доказательство.** `read_tps` ищет локализованный заголовок в `summary.md` и берёт первую колонку данных. Проверено: при 3 прогонах в label (если кто-то поднимет `--runs`) возвращается 30 000 вместо медианы 40 000; строка `-` (частичный/упавший прогон) → `None` → 0,0. Любое изменение формулировки в `summarize.py` тихо обнуляет TPS.

**Фикс.** Читать `<label>/summary.csv` (колонки `scope, window, metric, stat, value`): строка `scope=cdc, window=drain, metric=applied_per_s, stat=mean` — машинный формат, который `summarize.py` уже пишет (`:954-960`). То же для стадий — по `samples.csv` в `run-1`.

---

## 7. Прочие дефекты отчётности

### REP-1 · LOW · отчёт не самодостаточен и теряется при сбое

**Где:** `bench/paired_ab.py:141` (`report`), `:171` (JSON пишется после тоггла), `:190` (`paired.md` — только в конце), `:110-112` (`--pairs < 3` → `error`, но прогоны уже сделаны), `:127-136` (нет `--dry-run`/`--resume`).

**Доказательство.** `paired.json` не содержит: путей к `run-*`, времени начала/конца пар, порядка, кода возврата, `status`, `sigma_d`/MDE, `p_min`, фактического `n_pairs`. При падении на 5-м тоггле JSON содержит 4 тоггла, а `paired.md` — ни одного. `--pairs 2` прогоняет 4 прогона, затем печатает «not enough pairs» и выходит с 0.

**Фикс.** Валидировать `pairs >= 3` (лучше `>= 6`) до первого прогона; писать JSON после каждой пары, markdown — тоже (пусть промежуточный); добавить `--dry-run` (печать плана) и `--resume <label>`; включить в JSON пути прогонов, `order`, `started_at`, `status`, `sigma_d`, `mde`, `n_pairs`.

### REP-2 · LOW · округление до статистики

**Где:** `bench/paired_ab.py:83` (`round(delta / applied, 4)`).

**Доказательство.** Для малых стадий (`keys_create_us` в пилоте — 0,03 на транзакцию) округление до 4 знаков даёт относительную точность 0,3 %, а для значений <0,00005 — ноль, после чего пара выпадает из `if b` (`CI-5`).

**Фикс.** Хранить полную точность, округлять только при печати.

### REP-3 · LOW · выбор 11 стадий не обоснован

**Где:** `bench/paired_ab.py:25-29`; полный список — `bench/analyze_stages.py:14-19` (18 стадий).

**Доказательство.** В драйвере нет `decode_us`, `insert_us`, `keys_drop_us`, `keys_fill_us`, `flush_us`, `materialize_us`, `reclaim_us`. Для `sort_keys` и `key_arena` часть целевых стадий может быть именно среди отсутствующих. Отчёт не сообщает, какие стадии не измерялись и почему.

**Фикс.** Либо измерять все стадии, которые отдаёт билд (и печатать отсутствующие), либо объявить в шапке отчёта список и обоснование.

---

## 8. Как правильно

### 8.1 Единица анализа и оценка эффекта

Пара `i` даёт `d_i = ln(y_i_ON) - ln(y_i_base)`. Это безразмерная величина, устойчивая к разной абсолютной скорости прогонов.

```
rho (основная оценка)  = exp(median d_i)          # робастно, = медиане отношений при нечётном n
rho (проверка)         = exp(mean d_i)            # эффективнее, чувствительнее к выбросу
rho (проверка)         = med(y_ON) / med(y_base)  # если нужна именно «разность медиан»
```

Все три считать и печатать; расхождение > 20 % между ними — сигнал выброса, а не повод выбрать удобное.

### 8.2 Доверительный интервал

Основной — t-интервал по логарифмам (не требует ресемплинга, покрытие 0,94-0,96 в симуляции при n=6-10):

```
d_bar = mean d_i,  s_d = sd(d_i),  df = n-1
CI = exp( d_bar +- t_{df, 1-alpha/2} * s_d / sqrt(n) )
```

Проверка — перцентильный bootstrap **по парам**: ресемплировать индексы пар, на каждом ресемпле считать `exp(median d*)`, B=2000-10000. Требования: `n >= 10` (при n=6 покрытие 0,93), квантили с корректной индексацией, никаких `if b`. BCa не использовать (при n≤10 хуже перцентиля).

### 8.3 Тест

Знаковый перестановочный тест на **логарифмах**, точное перечисление при n≤12:

```
p = #{ s in {+-1}^n : |mean(s_i * d_i)| >= |mean(d_i)| } / 2^n
p_min = 2^(1-n)
```

Для n>12 — MC с `rounds=100000` и формулой `(hits+1)/(rounds+1)`. Дополнительно — точный Wilcoxon signed-rank как устойчивая проверка. p и CI должны относиться к одному функционалу.

### 8.4 Множественные сравнения

| Семейство | Что входит | Поправка | Порог alpha_1 | Минимальное n (точный тест) |
|---|---|---|---|---|
| Первичное | 8 тогглов × 1 заранее объявленная стадия-мишень | Holm | 0,05/8 = 0,00625 | 9 |
| Вторичное (исследовательское) | остальные 88-96 сравнений | BH, FDR 0,05 | — | 12 при одном открытии (p_min = 2^(1-n) <= q/m) |
| Если вся матрица подтверждающая | 88 стадий (+8 TPS) | Holm | 0,05/88 = 0,000568 | 12 (точный) / 10 (t при CV 3 %, эффекте 10 %) |

Правило: «эффект» объявляется только из первичного семейства или после подтверждения вторым блоком; вторичные результаты помечаются `exploratory` и не попадают в выводы. TPS в подтверждающее семейство не включать — 181 пара на эффект 10 % нереализуемы.

### 8.5 Рандомизация, блоки, дрейф

- **ABBA/BAAB-четвёрки** вместо случайной пары: две пары с противоположным порядком, среднее по четвёрке убирает линейный дрейф точно. Внутри четвёрки — случайно ABBA или BAAB.
- **Чередование тогглов по кругу** (раунд = по одной паре на тоггл), порядок тогглов в раунде перемешивается. Блок = 5-10 раундов; блок фиксируется в отчёте.
- **Баланс порядка**: ровно `n/2` пар в каждом порядке; порядок и время каждой пары — в `paired.json`.
- **A/A-пары** каждые 5 пар (или отдельная A/A-сессия из ≥5 пар) для `sigma_d` и `MDE`.
- **Один seed на пару**: `--seed (1000+pair)`, одинаковый для обеих рук.
- **Прогрев**: первый прогон кампании — прогревочный, в статистику не входит.
- **Фикстура**: записывать `table_size_measured` на прогон; между блоками — сброс фикстуры, если рост заметен.
- **Время суток**: кампания = 1-2 ночных окна; окно = блок; эффект подтверждается совпадением знака в блоках.

### 8.6 Дисквалификация прогона (обязательный список)

```
status == ok                  (meta.json)
partial_reasons пусто         (meta.json)
hold_effective == 1           (drain: apply не двигался во время заливки)
backlog_at_release > 0        (было что разбирать)
fill_applied_delta == 0       (то же, что hold_effective, но числом)
applied > 0                   (знаменатель стадий)
счётчики монотонны на всём окне release..cleared
settings-replica.txt: base -> toggle OFF, on -> toggle ON
table_size_measured в допуске 5 % от --table-size
нет чекпойнт-всплеска в samples.csv (правило из features-local-bench.md:608)
```

Прогон, не прошедший список, не заменяется нулём и не усредняется — пара выбывает, причина в отчёт.

### 8.7 Правило решения

```
effect        : CI не содержит 1  И  |rho-1| >= d_min  И  знак d_i совпадает у >= n-1 пар
                И  p_adj <= alpha_семейства
no effect     : только если весь CI лежит внутри [1-d_min, 1+d_min]
inconclusive  : иначе; печатать MDE и «при n парах различим эффект от X %»
d_min          : 0,10 для стадий (CPU), 0,20 для TPS (по пилоту 21-28 % шума)
```

Порог `1 +- max(0,10; 2*IQR/медиана)` из `docs/pre-run-gate.md:42` и правило «CI не содержит 1,0» из `docs/bench-methodology.md`, раздел «Статистика», п. 7 — это два разных правила; оставить одно (верхнее) и сослаться на него в обоих документах.

### 8.8 Мощность: как считать для своего случая

```
s   = sqrt(ln(1 + CV^2))          # CV -> лог-шкала
sigma_d = sqrt(2) * s             # руки независимы; если дрейф общий с корреляцией rho:
sigma_d = sqrt(2 * s^2 * (1 - rho))  # rho измерить по A/A-парам
n   = ((z_{1-alpha/2} + z_{1-beta}) * sigma_d / ln(1+D))^2   # затем уточнить по t-квантилям
MDE(n) = exp(t_{n-1,1-alpha/2} * sigma_d / sqrt(n)) - 1
```

Для CV 3 %, эффекта 10 %, alpha=0,05: n = 4 (таблица 1), но точный тест требует n≥6; для Holm m=8 — n=7 (t) или 9 (точный). Для CV 21 %, эффекта 20 % — n=23; 10 % — n=77.

---

## 9. Что сделано / проверено / осталось

**Сделано.** Прочитаны `bench/paired_ab.py`, `bench/run_cdc_apply.sh`, `bench/lib/common.sh`, `bench/summarize.py`, `bench/analyze_stages.py`, `bench/toggle_series.sh`, `bench/prerun_gate.sh`, `docs/bench-methodology.md`, `docs/features-local-bench.md`, `docs/pre-run-gate.md`. Написано это ревью.

**Проверено (без стенда).**

- `read_stages` на макете реальной раскладки: возвращает `{}` (TRAP-2).
- `summarise` с нулями: `significant: true`, CI `[0,0]` (TRAP-1); с нулём в базе: CI по 5 парам из 6 (CI-5); при всех нулях в базе — `StatisticsError` и падение всего драйвера.
- `read_tps` на трёх макетах `summary.md`: 1 прогон — верно; 3 прогона — берёт run-1 вместо медианы; отсутствующая строка — `None` (TRAP-9).
- `permutation_p` при n=6 и одинаковом знаке: 0,0324 (пол `2^(1-6) = 0,03125`).
- Мощность: нецентральное t, численно (таблицы 1-3); минимальный p — точное перечисление (таблица 4).
- Покрытие CI: симуляция 700-800 повторов на ячейку, B=1500-2000 (CI-2, CI-3).
- Расхождение `ratio_median` и `med(on)/med(base)`: 20 000 повторов (CI-1).
- Несогласие p и CI: 600 повторов (PERM-3).
- FWER/Holm/BH: аналитически (MULT-1, MULT-2).

**Не проверено.** Реальные прогоны на стенде (запрет на тяжёлые прогоны; `docker inspect cdc-bench-replica` на этом хосте пуст). Поэтому не проверены: фактическая раскладка артефактов после `--runs 1` (проверена по коду), поведение `summary.md` при `--set` (проверено по коду и макету), реальный CV после исправлений.

**Осталось (в порядке работ).**

1. Починить `TRAP-2` (путь к `samples.csv`) и `TRAP-1` (статус/код возврата вместо 0,0) — без них кампанию запускать нельзя.
2. Починить `TRAP-3` (`--artifacts`), `TRAP-5` (проверка OFF), `TRAP-4` (дисквалификация), `TRAP-6` (счётчики), `TRAP-7` (пары).
3. Перевести оценку и CI на логарифмы (`CI-1`, `CI-2`, `PERM-1`, `PERM-3`), добавить `n_pairs`, `sigma_d`, `MDE`, `p_min` в отчёт.
4. Ввести иерархию сравнений (`MULT-1`, `MULT-2`) и переписать раздел «Статистика» в `docs/bench-methodology.md` под неё; убрать «5-10 пар» как универсальную цифру.
5. Ввести ABBA-блоки, чередование тогглов, баланс порядка, A/A-пары (`RNG-1..RNG-5`, `POW-2`).
6. После правок — A/A-калибровка ≥5 пар в том же окне, затем кампания 8 тогглов × 10 пар по стадии-мишени.

## Отчёт: скорость и точность локальных замеров (`bench/`, `local/`, настройки стека)

> Источник: `docs/reviews/perf-optimizations.md`

- **Дата:** 2026-12-14.
- **Объект:** харнесс `bench/` (раннеры, `lib/common.sh`, `summarize.py`, `remote/*`), стенд `local/` (compose, конфиги, образы, скрипты) и настройки MariaDB/DuckDB/ProxySQL, которые влияют на замер.
- **Снимок:** `git rev-parse HEAD` = `28503be`, рабочее дерево изменено. sha256: `bench/lib/common.sh` `acbbf246…` (правился дважды, 00:46→00:52; цитируемые функции не менялись), `bench/run_cdc_apply.sh` `50b8ed6d…` (00:47), `bench/run_proxysql.sh` `c68c0a53…` (00:48), `bench/run_queries.sh` `9fc3d06a…` (00:48), `bench/summarize.py` `03bca980…` (00:49), `bench/remote/sample_metrics.py` `e9ac36bc…` (00:49), `local/compose.yaml` `26de6b3d…`, `local/config/proxysql.cnf.tmpl` `4edd0ee6…`, `ansible/group_vars/local.yml` `a83078b0…`.
- **Режим:** только статический разбор кода, подсчёт вызовов по коду и локальные симуляции логики окон `summarize.py` (на этой машине, без обращения к стенду). На homelab ничего не запускалось, код не правился, чужие каталоги не трогались. Все «ожидаемые эффекты» — оценки и модели, а не измерения; где оценка, это сказано явно.
- **Важно:** `common.sh`, раннеры и `summarize.py` правятся другим агентом прямо сейчас. Снимок, на котором проверялись замечания, — хэши выше (00:46–00:52); после него файлы продолжили меняться (на 00:53: `common.sh` `276f342c`, `run_cdc_apply.sh` `e390125b`, `run_proxysql.sh` `82eee971`, `run_queries.sh` `9b2c9084`), поэтому номера строк — контрольные (±2–3), а ориентир — имя функции/секции. Часть замечаний уже закрыта по ходу ревью (имя бэклога, факт фикстуры, метка времени сэмплера) — это отмечено отдельно.

## 0. Коротко

1. **Главная ошибка — не docker, а границы окон.** Длительности `drain` и `catchup` берутся из управляющих опросов (`sleep` + требование «значение перестало меняться»), а не из ряда сэмплов. Для `drain` 4–20 с это систематически занижает скорость на **14–52 %**; для `live` завышает `catchup_s` минимум на **2,8 с** (при измеренных 4,8 с это ≥1,7 раза). Это модель по коду `summarize.py`, §2.2.
2. **Управляющая плоскость — вторая по величине помеха.** ≈75–80 вызовов docker CLI на один `live`-прогон; в окне `drain` — 4 вызова/с, и в этом окне харнесс создаёт **всю** SQL-нагрузку на реплику (4–5 запросов/с). Новый `bench_record_versions` добавляет 19 вызовов и два `sha256` файлов `.so` на **каждый** прогон, `bench_clock_offset` — ещё 2.
3. **Шум задаётся настройками, а не только железом.** В compose нет `cpuset`/лимитов, `duckdb_max_threads=0` («авто»), нет протокола холодного старта; размер фикстуры теперь частично снимается (`table_size_measured` — только `sbtest1`, `table_rows_estimate` — суммарная оценка), но не сверяется и не блокирует, поэтому 512M buffer pool и вывод «DuckDB в 18–64 раза быстрее» пока нельзя ни защитить, ни опровергнуть.
4. **Часть чисел «делают» настройки стенда:** `binlog-space-limit=2G`, `duckdb-memory-limit=1G`/`checkpoint-threshold=1G`, `checkpoint-wal-bytes=256M` + `vacuum-every=4`, ProxySQL `threads=4` + мониторы по умолчанию. Их надо либо зафиксировать и записать, либо вынести в отдельный фактор эксперимента.
5. **Метрик не хватает ровно там, где начинается атрибуция:** нет cgroup/PSI/iostat, stage-таймеров, очереди и её наклона, ProxySQL `stats_mysql_global`, «пола» клиента. При этом `status-*.txt` уже собираются и **не парсятся** — это бесплатная информация.
6. **Порядок:** P0 — H1/H2/H3 + N1/N4 + M2 (не требует железа, меняет числа сильнее всего); P1 — cpuset/N2, buffer pool/N5, S1–S4; P2 — остальное. Критерии приёмки — §6.

## 1. Как проверялось

| Проверка | Способ | Результат |
|---|---|---|
| Вызовы docker CLI | статический подсчёт по путям выполнения `run_cdc_apply.sh`, `run_proxysql.sh`, `lib/common.sh` | ≈75–80 на `live`, ≈50 на A, ≈60 на C; 4 вызова/с в окне `drain` |
| Ошибка окон | симуляция логики `summarize.py` (см. Приложение A) на модели линейного дренажа | −52…−14 % для T=4…20 с; см. §2.2 |
| Стоимость событий | `bench_event_time` (common.sh:265-272) + вызовы `bench_event` в раннерах | 2 вызова и ~50–150 мс на событие, 9 событий на `live` |
| Сэмплер | чтение `remote/sample_metrics.py`, `bench_start_sampler` | один долгоживущий процесс на прогон, 1 Гц, полный `SHOW GLOBAL STATUS` |
| Настройки | `local/compose.yaml`, `local/config/*`, `ansible/group_vars/local.yml`, шаблоны ролей | нет лимитов CPU/памяти; 512M pool, 2G binlog, 1G DuckDB, threads=4 |
| Метрики | grep по `bench/` на iostat/mpstat/PSI/cgroup/stats_mysql_global | ни одного вхождения в харнессе |
| Сверка с документами | `docs/bench-methodology.md`, `docs/features-local-bench.md`, `docs/measurements-local.md`, `docs/local-stand.md` | часть рекомендаций уже сформулирована; ниже — что именно и чем отличается |
| Внешние дефолты | документация ProxySQL и MariaDB | ping 8 с, read_only 1 с, connect 60/120 с; `performance_schema` по умолчанию 0 |

**Не проверялось:** живые прогоны (запрещено), фактические `iostat`/PSI/`COUNT(*)`, реальная латентность `docker exec` на homelab (локально CLI стартует за 10 мс; сетевой и ssh-контекст не измерялись). Всё, что зависит от этих величин, помечено как оценка.

## 2. Харнесс `bench/`: накладные расходы и границы окон

### 2.1 Сводка

Доказательство для каждой строки — цитируемые файл:строка; подробный разбор H1–H9 — в §2.2.

| ID | Sev | Где | Что не так | Что менять | Ожидаемый эффект | Риск | Как проверить |
|---|---|---|---|---|---|---|---|
| **H1** | critical | `summarize.py:232-272,323-342`; `run_cdc_apply.sh:501-509` | окно `drain` = `release..cleared`, счётчики считаются с допуском ±1,5 с, `cleared` пишется после «стабильного» опроса | границы — по ряду сэмплов; для счётчиков допуск 0 или интерполяция; снимки `applied` до/после окна | убирает −14…−52 % систематики; CV дренажа падает (см. §3.2) | меняет числа: старые прогоны несравнимы с новыми | 5 одинаковых `drain`: медиана и CV до/после; сверка с `Δapplied/Δt` по снимкам |
| **H2** | critical | `run_cdc_apply.sh:424-438`; `common.sh:741-775` | `catchup_s = caught_up − load_end`, а `caught_up` в общем случае — момент выхода из цикла с `sleep 2` и подтверждением (быстрый путь — только если очередь уже 0) | `caught_up` — первый сэмпл, где очередь 0 и `applied` не растёт; цикл выхода не влияет | убирает +2,8…+5 с; при измеренных 4,8 с истинный догон ≤2 с | та же: старые `catchup_s` нельзя сравнивать | 3 `live` с заведомо разным догоном + сверка с `samples.csv` |
| **H3** | major | `common.sh:265-272,283-293`; `run_cdc_apply.sh:424-426` | каждое событие — 2 вызова docker (inspect + exec python3); `load_end` — после выхода sysbench, `measure_start` — до его старта | писать метки времени внутри контейнера одним wrapper-скриптом вокруг sysbench; TPS считать по интервалам | −0,2…−1,3 с на границу; −0,3…2 % к `applied_per_s` на 60 с | ошибки синхронизации часов, если часы контейнера уедут | сравнить границы с `sysbench-intervals.csv` и `samples.csv` |
| **H4** | major | `common.sh:741-775,777-811,957-1000`; `run_cdc_apply.sh:330-336,560-618` | 4 вызова на итерацию ожидания, 2 на событие, 19 на версии + 2 на clock offset; батчинга нет | одно долгоживущее соединение-контроллер (или кэш сэмплера) + батч-чтение статусов + версии раз на метку | −3…−15 с на прогон; в окне `drain` вместо 4 вызовов/с — ≤1 | одно соединение — единая точка отказа; нужен таймаут и переподключение | счётчик вызовов и их длительности в `run-*/docker-calls.csv`; `Questions` на реплике в окне |
| **H5** | major | `common.sh:1143-1169`; `run_cdc_apply.sh:590`; `run_proxysql.sh:596`; `run_queries.sh:290` | версии/образы/`sha256` `.so` снимаются на **каждый** прогон: 19 вызовов + чтение файлов плагинов целиком | раз на метку (или на сессию), положить в `meta.json` метки | −19 вызовов и −0,3…2 с на прогон; перестаёт вытеснять page cache перед прогоном | если образ/`.so` меняются между прогонами, метка потеряет смысл — фиксировать на старте блока | `docker-calls.csv`; `meta.json` один раз на метку |
| **H6** | major | `common.sh:957-980`; `run_cdc_apply.sh:418,482,517`; `run_proxysql.sh` (нет вхождений) | сэмплер запускается только в CDC-сценариях и только на реплике; A/B/C/E не имеют серверных метрик | обобщить сэмплер (`--host/--port/--prefix/--extra-vars`) и запускать на источнике в A/B/C/E; добавить сэмплер ProxySQL | «стоимость прокси −20 %» раскладывается на CPU/очередь/бэкенд, а не остаётся одним числом | лишние 1–2 соединения; на источнике это 1 запрос/с | сравнить `summary.json` c и без сэмплера на одном прогоне |
| **H7** | minor | `common.sh:773,809,987-990`; `run_cdc_apply.sh:383,460`; `run_proxysql.sh:351` | фиксированные `sleep`: 2 с, 1 с, 1–2 с на остановку сэмплера, 3 с на enable CDC, 1 с на route probe, 1 с на settle | заменить опросом условия с малым шагом (0,1–0,25 с) или таймаутом; останов сэмплера — по SIGTERM/файлу с шагом 0,1 с | −4…−7 с на `live`, −2…−4 с на `drain`; H1/H2 перестают зависеть от sleep | чаще опрос — больше вызовов (лечится H4) | `run.log` с длительностями фаз |
| **H8** | minor | `common.sh:876-880,982-1000` | preflight проверяет только `sysbench`; забытый сэмплер от упавшего прогона живёт до 34 мин и добавляет 1 Гц | preflight: `pgrep -f sample_metrics.py` (и `run_queries.py`), показать и убить (или отказаться) | убирает «фоновый» 1 Гц на реплике в чужих прогонах | можно убить чужой процесс — только по PID-файлу прогона | `pgrep` до/после; `samples.csv` без «чужих» строк |
| **H9** | minor | `sample_metrics.py:102-141`; `common.sh:965` | заголовок CSV фиксируется по первому сэмплу; поздние переменные теперь предупреждаются в stderr, но в CSV не пишутся; `--extra-vars` — только 4 переменные | заголовок — объединение первых 2–3 сэмплов; добавить серверные счётчики (см. §5) | ноль дополнительной стоимости, больше атрибуции | при смене набора колонок старые парсеры — только по именам, не по позициям | smoke на фикстуре с «поздней» переменной |

### 2.2 Детали

**H1. Окно `drain` смещено в обе стороны.** `run_drain` пишет `release` до `SET GLOBAL duckdb_cdc_apply_hold=OFF` (`run_cdc_apply.sh:501-502`), а `cleared` — после `bench_wait_backlog_zero`, которому нужно (а) увидеть `backlog=0`, (б) дождаться, чтобы `applied` не менялся (`common.sh:793-799`), (в) проспать 1 с и опросить ещё раз. В сумме конец окна опаздывает на **1,5–2,5 с**. `summarize.counter_metrics` берёт сэмплы в `[release−1,5; cleared+1,5]` (`summarize.py:232-243,250-272`), то есть добавляет к знаменателю до 3 с, в которые применение стояло или уже закончилось.

Модель (Приложение A): линейный разбор T секунд, сэмплер 1 Гц со случайной фазой, опрос ожидания 1,25 с + подтверждение + метка события 0,15 с. Ошибка вычисленной скорости относительно истинной:

| T, с | сейчас (`release..cleared`, ±1,5 с) | убрать только допуск ±1,5 с | границы по сэмплам | снимки до/после + интерполяция* |
|---:|---:|---:|---:|---:|
| 4 | **−52 %** (−56…−50) | −35 % | −12 % | ±3–4 % |
| 8 | **−34 %** | −18 % | −6 % | ±1,5 % |
| 20 | **−14,5 %** | −4,4 % | −2,5 % | <1 % |

\* не симулировалось: остаток = 2 × погрешность метки времени (0,05–0,15 с) / T.

Именно поэтому измеренные в `docs/measurements-local.md` 74 139 tx/s — **нижняя оценка**: при 3,9 с и поправке на границы истинное значение выше на десятки процентов. И именно поэтому «5,5-кратный разброс» калибровки (там же, §4a) нельзя целиком списывать на машину: короткое окно усиливает и систематику, и шум.

Что менять:
- для `drain`/`paced` — окно и скорость считать по `samples.csv`: `t0` — первый сэмпл с ростом `applied`, `t1` — последний сэмпл с ростом; скорость — `Δapplied/Δt` c линейной интерполяцией на границах; `cleared` — первый сэмпл, где очередь 0, а не выход из цикла;
- дополнительно — точные снимки `applied`/`pending` до `release` и после `cleared` (идея уже есть в `docs/features-local-bench.md:556`, §9 п.2), скорость — по ним, а ряд сэмплов оставить для p95/пауз;
- счётчики в `summarize` считать с `tolerance=0` (или 0,25 с), допуск ±1,5 с оставить только gauge-метрикам;
- не запускать `drain` короче 20 с (это же рекомендует `docs/features-local-bench.md:320-327`), иначе 1 Гц-сэмплер физически не даёт нужного разрешения.

Проверка: один и тот же бэклог, 5 прогонов; сравнить «старую» и «новую» формулу на одних и тех же `samples.csv` — новая должна дать скорость выше и CV ниже; расхождение с независимым эталоном (снимки) ≤5 %.

**H2. `catchup_s` — это время выхода из цикла, а не догон.** `run_live` после остановки нагрузки делает 4 отдельных чтения статуса (`:427-430`); если очередь уже пуста, `caught_up` пишется сразу (`:431-432`). В общем случае вызывается `bench_cdc_wait_caught_up` (`:433`), который спит по 2 с (`common.sh:773`) и требует двух одинаковых `applied` (`:758-764`). Минимум в этой ветке: первый круг ~0,4 с, `sleep 2`, второй круг ~0,4 с, событие ~0,15 с ≈ **2,8–3,0 с** даже при мгновенном догоне; шаг — 2 с. При измеренных 4,8 с истинный догон ≈0–2 с, то есть число завышено минимум в 1,7–2,4 раза. Это же число попадает в `ROLLUP_KEYS` (`summarize.py:98-113`) и в отчёт.

Что менять: `caught_up` — первый сэмпл, где `pending=0` (и `buffered=0`, если есть) и `applied` не растёт на следующем сэмпле; цикл нужен только как страховка с таймаутом, его `sleep` не должен влиять на метрику. То же для `cleared` в H1.

**H3. Метки событий и границы sysbench.** `bench_event_time` делает `docker inspect` + `docker exec python3` (`common.sh:265-272`), поэтому каждая метка опаздывает на два round-trip (локально ~0,05–0,2 с, через `--context` — больше). `measure_start` пишется до запуска sysbench (то есть окно включает старт клиента: подключение потоков, подготовка запросов), `load_end` — после выхода sysbench (включая печать отчёта и закрытие соединений). Для 60-секундного окна это 0,3–2 %; для 10–20-секундных окон — уже 2–10 %. Лечится wrapper-скриптом: внутри контейнера `date +%s.%N` до/после sysbench, файл копируется наружу одним `docker cp`; TPS/латентность для отчёта — по `sysbench-intervals.csv` (см. M8).

**H4. Сколько именно вызовов.** Подсчёт по коду для `live` (снимок common.sh acbbf246; набор функций тот же):

| Фаза | Вызовов docker CLI |
|---|---:|
| `bench_record_versions` (2 SQL + 2 version-exec + 8 inspect + 2 sha256 + 5 прочих) | 19 |
| события: 9 × (inspect + exec) | 18 |
| `prepare`: проверка sysbench, сброс pacing (2 setting + 2 set), ожидание (2 итерации × 4), 2 снимка | 14–16 |
| `bench_remote_deploy` (mkdir + 2 cp) | 3 |
| sysbench warmup/measure: (test -f + run) × 2 | 4 |
| после нагрузки: 4 чтения статуса + ожидание догона (2 × 4) | 12 |
| сэмплер: удалить stop-файл + запуск + остановка | 3 |
| финальный снимок статуса | 1 |
| `bench_clock_offset` (2 вызова) | 2 |
| **итого на один `live`-прогон** | **≈76–78** |

В окне `drain` `bench_wait_backlog_zero` даёт 4 вызова на итерацию при `sleep 1` (`common.sh:783-810`) — это 3–4 вызова/с плюс 1 запрос/с сэмплера. В этом окне на реплике нет других SQL-запросов (нагрузка идёт в источник), то есть **вся** нагрузка на измеряемый сервер в момент измерения создаётся харнессом**. При 50 мс на вызов это ~4 с на прогон; при удалённом `--context` (каждый вызов — ещё и ssh-сессия) — десятки секунд.

Что менять: (а) один долгоживущий процесс-«контроллер» в клиентском контейнере, который и сэмплирует, и принимает команды (release/stop) — тогда ожидание читает его последнюю строку, а не ходит в базу; (б) как минимум — одно чтение на итерацию (`SHOW GLOBAL STATUS LIKE 'Duckdb_cdc%'` уже возвращает все нужные переменные; 4 вызова не нужны); (в) версии/образы — раз на метку; (г) события — внутри контейнера. Цель: ≤30 вызовов на прогон и ≤1 запрос/с в окне.

**H5. Версии на каждый прогон.** `bench_record_versions` (`common.sh:1143-1169`) вызывается из каждого `run_one` (`run_cdc_apply.sh:590`, `run_proxysql.sh:596`, `run_queries.sh:290`). Кроме 19 вызовов, он делает `sha256sum` для `ha_duckdb.so` и `duckdb_cdc.so` **внутри контейнера реплики**. Статическая сборка DuckDB — это сотни мегабайт; чтение файла целиком (0,1–2 с) перед прогоном вытесняет из page cache страницы файлов DuckDB/InnoDB. Это не только время: состояние кэша перед прогоном становится функцией от размера `.so` и момента запуска. Хэши и образы не меняются между прогонами одной метки — их место в `preflight`, а не в `run_one`.

**H6. Прокси-сценарии слепые.** `bench_start_sampler` вызывается только из `run_cdc_apply.sh:418,482,517`; в `run_proxysql.sh` — ни одного вхождения. Для A/B/C/E снимаются только текст sysbench, CSV запросов и digest **в конце**. Значит «цена прокси −20 %» (docs/measurements-local.md:49) не раскладывается на компоненты: неизвестны CPU прокси, время в query processor vs backend, ошибки/переподключения бэкенда, загрузка источника. Это чинится обобщением сэмплера (у него уже есть `--host/--port/--prefix/--extra-vars`) и запуском его на источнике, плюс отдельный сэмплер админки ProxySQL (M3).

**H7. Список sleep с ценой.**

| Где | Зачем | Цена | Замена |
|---|---|---|---|
| `common.sh:773` `sleep 2` | пауза между опросами догона | +2…+4 с к `catchup_s` | опрос 0,2–0,25 с по одному запросу |
| `common.sh:809` `sleep 1` | пауза между опросами дренажа | +1…+2,5 с к `drain_s` | то же |
| `common.sh:987-990` 15 × 1 с | дождаться выхода сэмплера | 1–2 с на прогон | шаг 0,1 с / SIGTERM по PID-файлу |
| `run_cdc_apply.sh:383` `sleep 3` | пауза после `enabled=ON` | 3 с на прогон; может быть мало на холодном стенде | опрос `Duckdb_cdc_state=RUNNING` до 30 с |
| `run_cdc_apply.sh:460` `sleep 1` | стабилизация бэклога | ≥1 с к `fill_s` | сравнение двух сэмплов подряд |
| `run_proxysql.sh:351` `sleep 1` | дать digest обновиться | 1 с на сценарий | опрос digest до 5 с |
| `common.sh:970-977` 50 × 0,1 с | дождаться первого сэмпла | обычно 0,2–0,5 с | оставить |

**H8/H9** — коротко: H8 — preflight не видит забытый сэмплер (`bench_require_no_sysbench` проверяет только sysbench, `common.sh:876-880`), а `max_seconds` у сэмплера — до 34 минут; H9 — заголовок `samples.csv` фиксируется по первому сэмплу (`sample_metrics.py:127-141`), «поздняя» переменная теперь предупреждается в stderr, но в CSV не пишется; заодно `--extra-vars` (`common.sh:965`) отбрасывает уже полученные серверные счётчики.

## 3. Точность: шум, изоляция и протокол

### 3.1 Сводка

Доказательство — цитируемые файл:строка; N1–N5 разобраны в §3.3, N6–N8 — там же и в §4.

| ID | Sev | Где | Что не так | Что менять | Эффект | Риск | Проверка |
|---|---|---|---|---|---|---|---|
| **N1** | critical | `ansible/playbooks/local.yml:86`; `docs/measurements-local.md:14`; `run_cdc_apply.sh:34,580-581`; `common.sh:833-854` | 100k в плейбуке, 1M в отчёте, 100k в дефолтах; факт снимается частично (`COUNT(*)` только `sbtest1`, остальное — `SUM(TABLE_ROWS)`, реплика не считается), расхождение не блокирует | досчитать `COUNT(*)`/`data_length` по всем таблицам на источнике и реплике, сверять с `--table-size` и падать при расхождении | снимает главную неопределённость для N5 и для «18–64×» | несовпадение заблокирует прогоны — это и нужно | `meta.json`/`summary.md` с фактическими строками и байтами по всем таблицам |
| **N2** | major | `local/compose.yaml` (нет `cpus`/`cpuset`/`mem_limit`); `group_vars/local.yml:36-37`; `duckdb_max_threads` не задан | 4 контейнера и соседи делят 16 vCPU; DuckDB берёт все ядра; нет изоляции | `cpuset` по сервисам (таблица §3.3), `duckdb_max_threads` числом, фиксация на серию | −30…−60 % к разбросу между прогонами (оценка); воспроизводимость | cpuset меняет абсолютные числа и топологию кэшей; серия несравнима со старой | 5 пар «пиннинг/без», CV и p95 |
| **N3** | major | `run_cdc_apply.sh:415,466`; `run_proxysql.sh:576` | seed = `date+RUN_INDEX`, то есть в каждой паре A/B разные строки и страницы | внутри пары один seed, между блоками — случайный; seed в meta | убирает часть разброса, которую сейчас приписывают фактору | фиксированный seed смещает выборку — не переносить на AWS без пометки | 5 пар A/A с одним seed vs с разным |
| **N4** | major | `docs/local-stand.md:570-580`; `local/up.sh:273-306`; `local/images/mariadb/entrypoint.sh:10-26` | нет протокола «холодный/тёплый»: `drop_caches` в контейнере не работает, `up.sh` по умолчанию собирает и пересоздаёт, entrypoint делает `chown -R` при каждом старте; харнесс не замечает рестарт | блок = одна жизнь контейнеров: рестарт, drop_caches на хосте, фиксированный прогрев, отбросить первый прогон; писать `StartedAt`/`RestartCount` | сравнимость прогонов; убирает часть 5,5× разброса | дольше блок; без прогрева первый прогон хуже | `meta.json` + 3 прогона после рестарта с прогревом и без |
| **N5** | major | `group_vars/local.yml:26-35`; `mariadb/defaults/main.yml:48-52` | 512M pool, 256M redo, `io_capacity=400` — «под ноутбук», а не под 8×1M на 16 vCPU; настройки источника нигде не записываются | pool ≥1,2 × (data+index), redo 1–2G, io_capacity под NVMe; писать фактические значения в meta | OLTP перестаёт упираться в диск; меньше разброса A/B/C | больше RAM; меняет базу сравнения | `Innodb_buffer_pool_reads/read_requests` <0,1 %, 3 прогона A |
| **N6** | minor | `local/compose.yaml:3-8`; `local/config/proxysql.cnf.tmpl:9-17` | healthcheck ping каждые 5 с на обе БД; ProxySQL по умолчанию мониторит `read_only` раз в 1 с и ping раз в 8 с | healthcheck 30 с на время блока; мониторы ProxySQL 30–60 с; записать в meta | убирает фоновые соединения в окне | медленнее детект падения (не важно для замера) | `Connections`/`Threads_created` в окне |
| **N7** | minor | нет нигде | governor/THP/`vm.dirty*`/ФС не фиксируются; на VM главный вклад даёт хост, а не гость | записать и проверить один блок с `performance`, `madvise`, `dirty_bytes` | на VM 0–10 %, на bare metal — до 20 % хвоста | power/thermal, числа не сравнимы с AWS | 5 пар до/после, CV p95 |
| **N8** | minor | `common.sh:17`; пути артефактов | если прогон идёт на хосте стенда, `samples.csv`/логи пишутся на тот же диск | артефакты в tmpfs (`/dev/shm`) на время прогона, копировать после | меньше выбросов iowait | потеря артефактов при падении — копировать сразу | iostat по устройству артефактов |

### 3.2 Что даст больше всего (ранжировано)

| Ранг | Действие | Ожидаемый эффект | Почему так |
|---:|---|---|---|
| 1 | H1+H2+H3: окна по сэмплам/снимкам, `drain` ≥20 с, фиксированный `--fill-rate` | убирает −14…−52 % систематики и +2,8…+5 с в `catchup`; CV дренажа может упасть с 5,5× до 1,3–2× | это не шум машины, а ошибка метода; лечится без железа |
| 2 | N1+N5: подтвердить фикстуру и подобрать pool/redo | OLTP перестаёт быть disk-bound; A/B/C становятся стабильнее и ближе к AWS | сейчас неизвестно, что именно греется — это блокирует выводы |
| 3 | N2: cpuset + убрать соседей; `duckdb_max_threads` числом | −30…−60 % к разбросу (оценка); p95 перестаёт зависеть от чужих задач | четыре роли конкурируют за ядра и диск |
| 4 | N4: протокол холодного старта и рестартов | сравнимость «до/после»; исчезает «счастливый» первый прогон | сейчас состояние кэшей — случайная величина |
| 5 | S1–S4: binlog limit, DuckDB memory/checkpoint, CDC checkpoint/vacuum, ProxySQL threads/мониторы | убирает ложные «эффекты настроек» и падения посреди серии | часть чисел объясняется конфигом, а не кодом |
| 6 | H4/H5/H7: меньше вызовов и sleep | −3…−15 с на прогон; в окне дренажа нет 4 запросов/с | управляющая плоскость перестаёт быть помехой |
| 7 | N7/N8: governor/THP/dirty/ФС, артефакты в tmpfs | 0–10 % на VM; на bare metal — хвост p95 | это последние проценты, но их нельзя не записать |

### 3.3 Детали

**N1. Фикстура — неизвестная величина (частично закрыта по ходу ревью).** `ansible/playbooks/local.yml:86` готовит `bench_table_size: 100000`, `docs/measurements-local.md:14` заявляет 8×1 000 000, харнесс по умолчанию тоже 100 000 (`run_cdc_apply.sh:34`). В снимке уже появились `bench_measure_source_fixture`/`bench_meta_fixture_facts` (`common.sh:833-854`): в `meta.json` пишутся `fixture_tables`, `table_size_measured` (точный `COUNT(*)` **только по `sbtest1`**) и `table_rows_estimate` (`SUM(TABLE_ROWS)`). Этого мало: остальные 7 таблиц — оценка, реплика не считается, расхождение с `--table-size` никого не останавливает. Пока это не разрешено:
- нельзя утверждать, что 512M pool меньше рабочего набора (при 100k строк он помещается с запасом, при 1M — нет);
- нельзя объяснять «18–64×» на сканах холодным InnoDB: если фикстура 1M, часть разницы — disk-bound InnoDB; если 100k, разница почти вся движковая;
- нельзя сравнивать абсолютные TPS с AWS, где 8×10M.

Что менять: досчитать `COUNT(*)` и `data_length+index_length` по **каждой** `sbtest*` на источнике и реплике (сейчас — только `sbtest1` и оценка), писать в `meta.json` (`table_size_requested` уже есть, `:580`), сверять с `--table-size` и **падать** при расхождении. Проверка: `meta.json`/`summary.md` содержат фактические строки и байты по всем таблицам и по реплике.

**N2. Раскладка cpuset (предложение для 16 vCPU).** Смысл — не «дать каждому больше», а сделать соседство постоянным и убрать конкуренцию клиента с БД.

| Сервис | cpuset | Комментарий |
|---|---|---|
| `source` | 0–3 | 4 vCPU хватает на 1–2k TPS; проверить, что sysbench не упирается |
| `replica` | 4–7 | apply + DuckDB + сэмплер |
| `client` | 8–11 | sysbench + раннер запросов; отдельно от БД |
| `proxysql` | 12–13 | 2 vCPU; при `threads=8` проверить, что не упирается |
| system/dockerd/ssh | 14–15 | не занимать целиком |

Оговорки: (1) cpuset меняет топологию кэшей и абсолютные числа — применять на всю серию и записать; (2) не использовать `cpus`/`NanoCpus` (квоты дают throttling-паузы — это худший вид шума); (3) проверить, что `sysbench` не насыщает свои 4 vCPU (`mpstat -P ALL`), иначе генератор станет узким местом; (4) на AWS раскладка другая — числа не переносить (`docs/bench-methodology.md:343-356`).

Проверка: 5 пар A/B с пиннингом и без, сравнить CV TPS и p95; отдельно — 5 дренажей.

**N4. Протокол блока (вместо «как получится»).**
1. `local/up.sh --no-build` (без сборки и без `--force-recreate`), записать `StartedAt`/`RestartCount`/`Image` всех контейнеров.
2. На хосте: `sync; echo 3 > /proc/sys/vm/drop_caches`; проверить, что `Dirty`/`Writeback` в `/proc/meminfo` нулевые. В контейнере это не работает — только на хосте.
3. Прогрев фиксированной длительности (например, 60 с sysbench + полный проход отчётных запросов); первый прогон блока — прогревочный и в результат не идёт (это уже есть в `docs/bench-methodology.md:295-300`).
4. Прогоны парами с чередованием; между блоками — сброс фикстуры (`local/reset.sh`) и новый snapshot.
5. Во время блока: никаких сборок, `up.sh`, чужих контейнеров и GPU-задач; `docker stats --no-stream` до/после.

**N5. Buffer pool — по факту, а не по названию.** Правило: `innodb_buffer_pool_size ≥ 1,2 × (data_length + index_length)` для всех таблиц фикстуры; при 8×1M это ~1,5–2 ГБ, при 8×100k — ~150–250 МБ. Если после увеличения `Innodb_buffer_pool_reads / Innodb_buffer_pool_read_requests` всё ещё >0,1 %, OLTP остаётся disk-bound и сравнивать A/B/C нельзя. Заодно `innodb_log_file_size` 256M → 1–2G: при `flush_log_at_trx_commit=2` маленький redo даёт частые checkpoint-всплески, которые видны как p95-выбросы.

**N6/N7/N8** — коротко: healthcheck `mariadb-admin ping` раз в 5 с — это новое соединение и процесс в контейнере БД (`compose.yaml:3-8`); у ProxySQL частый монитор — `read_only` раз в 1 с (`mysql-monitor_read_only_interval`), ping раз в 8 с, connect 60–120 с по документации. Governor/THP/`vm.dirty*` на VM часто недоступны из гостя — их надо хотя бы записать; `vm.dirty_ratio=20 %` от 62 ГБ разрешает 12 ГБ грязных страниц, то есть периодический writeback может попадать в окно. Артефакты на том же диске — риск выбросов iowait.

## 4. Стенд: настройки, которые мешают и которые надо зафиксировать

### 4.1 Сводка

Доказательство — цитируемые файл:строка; S1–S7 разобраны в §4.2.

| ID | Sev | Настройка (где) | Сейчас | Почему мешает | Что менять | Риск | Проверка |
|---|---|---|---|---|---|---|---|
| **S1** | major | `binlog-space-limit` (`group_vars/local.yml:31`, шаблон `99-cdc-source.cnf.j2:11`) | 2G (на AWS 150G) | длинная заливка/серия может выжечь 2G binlog; если позиция читателя попадёт под purge — CDC в ERROR посреди серии | 20–50G + алерт по `Binlog_space_limit`; отдельно проверять `SHOW BINARY LOGS` | место на диске | 10-минутная заливка: CDC остаётся RUNNING, binlog не пуржится |
| **S2** | major | `duckdb-memory-limit`, `duckdb-checkpoint-threshold` (`group_vars/local.yml:36-37`) | 1G / 1G | сканы 05/06/08 и apply делят 1G; спилл идёт в `duckdb_tmp` в datadir — на тот же диск, что WAL/спул | 8G/8G на 62 ГБ, записать в meta; проверить temp-каталог | больше page cache под DuckDB, меньше под InnoDB | размер `duckdb_tmp`, iostat, латентность запросов и паузы apply |
| **S3** | major | CDC: `checkpoint-wal-bytes=256M`, `vacuum-every=4`, `vacuum-online=ON`, `batch-timeout-ms=200`, `inject-workers=4` (`cdc_plugin/defaults/main.yml:39-50`) | как в дефолтах | checkpoint/vacuum/батч 200 мс попадают внутрь дренажа 4–11 с и не видны в отчёте — вероятная причина 5,5× разброса | снимать и печатать `compactions`/`background_checkpoints`/`*_max_*_us`; длинные окна; отдельная пара «vacuum/checkpoint on/off» | меняет поведение продукта; нельзя смешивать с «чистым» apply | статус-снимки и 5 дренажей с/без фактора |
| **S4** | major | ProxySQL: `threads=4`, мониторы по умолчанию, digest включён (`proxysql.cnf.tmpl:9-17`) | 4 воркера на 8 клиентов; read_only 1 с; digest on | «цена прокси −20 %» включает нехватку воркеров, мониторы и digest, а не только хоп | `threads=8` (startup, записать), мониторы 30–60 с, отдельный прогон B с `query_digests=0` | меняет базовую линию B/C; на AWS другой CPU | paired A/B: 4 vs 8 потоков, digest on/off; `stats_mysql_global` |
| **S5** | minor | durable-настройки источника (`mariadb/defaults/main.yml:48-52`) | `flush=2`, `sync_binlog=0`, `binlog_commit_wait 16/1000` | применяются только если роль отработала; в first-boot cnf их нет; если роль не гоняли — 1/1 и fsync-шум | читать фактические значения в `preflight` и писать в meta; не менять «на скорость» без пометки | числа станут несравнимы с AWS-профилем | `SELECT @@innodb_flush_log_at_trx_commit, @@sync_binlog` в meta |
| **S6** | minor | `performance_schema` | по умолчанию выключен (MariaDB) | если включён кем-то — это per-query overhead | проверить `@@performance_schema`, записать; не включать | нет | `SHOW VARIABLES LIKE 'performance_schema'` |
| **S7** | minor | lifecycle: `up.sh` (сборка по умолчанию, `--force-recreate` для пары), `entrypoint.sh:26` `chown -R`, `reset.sh` | каждый старт — работа с диском; харнесс рестарт не замечает | холодные кэши и лишний I/O прямо перед прогоном | `--no-build` для замеров; `chown` только если владелец неверный; писать `StartedAt` | дольше подготовка | meta + 3 прогона после `up.sh` |
| **S8** | minor | порты опубликованы на все интерфейсы (`compose.yaml:25-31,50-51,79-81`) | 0.0.0.0:13306/13307/16032/16033 | не влияет на замер (харнесс ходит по сети compose), но это docker-proxy и лишняя поверхность | привязать к 127.0.0.1 | внешние проверки перестанут видеть стенд | `ss -ltnp` |

### 4.2 Детали

**S1. 2G binlog — риск, а не настройка скорости.** В ROW/FULL одна транзакция `oltp_read_write` — это несколько КБ binlog; при 1–5k tx/s это единицы–десятки МБ/с, то есть 2G набираются за 2–15 минут. Если заливка/серия длиннее, `binlog_space_limit` пустит старые файлы под purge; читатель CDC, отставший от позиции, получит ошибку чтения binlog → `Duckdb_cdc_state=ERROR` и прогон в мусор. Это ровно тот класс сбоев, который в `docs/measurements-local.md:80` описан как «CDC поднялся не сразу» (там — устаревшая позиция). Проверка на живом стенде: 10-минутная заливка с `SHOW BINARY LOGS` раз в минуту; `Duckdb_cdc_error` пуст; `binlog_space_limit` не сработал.

**S2/S3. DuckDB и CDC: где живут паузы.** `duckdb-memory-limit=1G` при 8 таблицах по 1M строк — это спилл на диск для 05/06/08 и давление на apply; `checkpoint-threshold=1G` может совпасть с размером БД; `checkpoint-wal-bytes=256M` и `vacuum-every=4` дают периодические операции, которые в 4-секундном дренаже выглядят как «машина тормознула». В `status[]` плагина есть `compactions`, `background_checkpoints`, `*_max_*_us` — их надо снимать (M2) и либо исключать такие прогоны, либо делать окно ≥20 с, чтобы один checkpoint был ≤5 % окна. Отдельный эксперимент «vacuum/checkpoint on/off» даст ответ, сколько из 5,5× — это они.

**S4. ProxySQL: что именно мы называем «стоимостью прокси».** `threads=4` — дефолт ProxySQL, но при 8 клиентских потоках и ~20k q/s через прокси 4 воркера могут быть узким местом; монитор `read_only` раз в секунду открывает соединение к каждому бэкенду; digest включён по умолчанию и считается на каждом запросе. Чтобы отделить хоп от конфигурации: (а) `threads=8`, (б) мониторы 30–60 с на время прогона, (в) отдельный B с `mysql-query_digests=0`, (г) снимать `stats_mysql_global` (`Query_Processor_time_nsec` vs `Backend_query_time_nsec`) — тогда видно, ест ли время прокси или бэкенд. Все варианты — paired, иначе числа не сравнить.

**S5. Что именно стоит на источнике — неизвестно.** Роль пишет `flush_log_at_trx_commit=2` и `sync_binlog=0` (`ansible/roles/mariadb/templates/99-cdc-source.cnf.j2:14-15`), но локальный first-boot `local/config/99-local-source.cnf` этих строк не содержит; применяются они только если прогнали `ansible/playbooks/local.yml`. Если роль не гоняли — на источнике дефолты 1/1, то есть каждый коммит — fsync, и разброс A/B/C определяется диском. Это надо не «исправлять», а **прочитать и записать** в meta: `@@innodb_flush_log_at_trx_commit`, `@@sync_binlog`, `@@binlog_commit_wait_count/usec`, `@@innodb_buffer_pool_size`, `@@innodb_log_file_size`, `@@innodb_io_capacity`. Сейчас в meta нет ни одной из них.

**S7. Пересоздание и старт.** `local/up.sh` без `--no-build` собирает образы (`up.sh:273-292`), а в режиме `--pair` делает `--force-recreate` реплики (`:305`); `reset.sh` удаляет тома; `entrypoint.sh:26` делает `chown -R /var/lib/mysql` при **каждом** старте. Если оператор запускает `up.sh` между прогонами, каждый прогон начинается с холодного buffer pool и холодного файлового кэша DuckDB, а время старта зависит от размера datadir. Харнесс это не видит (в meta нет `StartedAt`). Лечение: режим `bench` в `up.sh` (только `--no-build`, без force-recreate), запись `StartedAt`/`RestartCount`, и правило «после рестарта — прогрев и отброшенный прогон».

## 5. Сбор метрик: чего не хватает

### 5.1 Сводка

Доказательство — отсутствие кода (grep по `bench/`) и цитируемые строки; M1–M8 разобраны в §5.2–§5.3.

| ID | Sev | Чего нет | Что добавить | Откуда | Цена | Что отвечает |
|---|---|---|---|---|---|---|
| **M1** | major | cgroup/PSI/IO/CPU по контейнерам | сэмплер в каждом контейнере: `cpu.stat`, `cpu.pressure`, `memory.current/peak/stat`, `io.stat`, `io.pressure`, `/proc/<pid>/io`, `/proc/<pid>/status`, счётчик D-состояний потоков | файлы cgroup v2 и proc внутри контейнера | один процесс на контейнер, 1 Гц, без `docker exec` | кто кого съел, throttling, iowait, спилл |
| **M2** | major | stage-таймеры и кумулятивные счётчики не парсятся | разобрать `status-*.txt` (уже собираются!): дельты всех `Duckdb_cdc_*`, stage-таймеры (apply/injection/flush/commit/merge…), дельта на flush; добавить `status-release.txt` перед снятием hold | `run_cdc_apply.sh:330-336,408-409,605` | ноль (файлы уже есть) | точные мкс/транзакцию без квантования 1 Гц; доказательство, что путь исполнялся |
| **M3** | major | ProxySQL глобалы | `stats_mysql_global` (Questions, Query_Processor_time_nsec, Backend_query_time_nsec, Client/Server_Connections, Active_Transactions), `stats_mysql_connection_pool` (ConnUsed/ConnFree/Latency_us) раз в секунду | админка ProxySQL, долгое соединение | 1 запрос/с на прокси | «−20 %» — это CPU прокси или бэкенд? |
| **M4** | major | окружение и лимиты | один раз на метку: `docker info` (StorageDriver, CgroupVersion, NCPU), `docker inspect` (HostConfig.NanoCpus/CpusetCpus/Memory, StartedAt, RestartCount, Image), `uname -r`, `lscpu`, `findmnt -T /var/lib/docker`, THP, governor, `sysctl vm.*`, `free`, `df -T`, `docker ps` | хост/докер | ноль в окне | воспроизводимость; сейчас часть этого есть в `record_versions`, но по одному разу на прогон и без лимитов/ФС |
| **M5** | minor | «пол» клиента и повторы | `SELECT 1` ×200 через тот же клиент → `client_floor_ms`; `--repeats` 10–20 для D/E; не печатать p95 при n<20 | `run_queries.py` | миллисекунды | 0,23 мс у InnoDB на 03 — это уже пол клиента, а не сервер |
| **M6** | minor | пропуски и стоимость харнесса | число интервалов >1,5× шага, максимальный разрыв; время самого сэмплера; счётчик и длительности docker-вызовов по фазам | `samples.csv`, обёртка docker | ноль | отличать «стан тормознул» от «сэмплер пропустил» |
| **M7** | minor | очередь и её наклон | `pending_bytes`, OLS-наклон `pending` по окну, first/last/max | `samples.csv` | ноль | главный ответ `live`: успевает или очередь растёт |
| **M8** | minor | steady-state TPS | TPS по интервалам без первого/последнего (и без первых 10 %), рядом с whole-run | `sysbench-intervals.csv` | ноль | убирает ramp-up/teardown из TPS (та же болезнь, что M1 в pre-bench review) |

### 5.2 Сэмплер контейнера: конкретный список (M1)

Один процесс на контейнер (python, без `docker exec` на сэмпл), 1 Гц, пишет CSV в stdout; поля:
- `/sys/fs/cgroup/cpu.stat`: `usage_usec`, `user_usec`, `system_usec`, `nr_periods`, `nr_throttled`, `throttled_usec`;
- `/sys/fs/cgroup/memory.current`, `memory.peak`, `memory.stat` (`anon`, `file`, `active_file`, `inactive_file`, `workingset_refault`);
- `/sys/fs/cgroup/io.stat` по устройствам: `rbytes`, `wbytes`, `rios`, `wios`, `dbytes`, `dios`;
- `/sys/fs/cgroup/cpu.pressure`, `io.pressure`, `memory.pressure`: `some/full avg10/avg60/avg300` и `total`;
- `/proc/<mariadbd>/io`: `read_bytes`, `write_bytes`, `cancelled_write_bytes`; `/proc/<pid>/status`: `VmRSS`, `Threads`;
- для реплики: `stat` файлов `__duckdb.db`, `__duckdb.db.wal`, размер `duckdb_tmp`;
- счётчик потоков в состоянии `D` (по `/proc/<pid>/task/*/stat`) — прямой индикатор I/O-стопора;
- `/proc/net/dev` — трафик (для оценки сетевого хопа).

Обоснование: Docker на cgroup v2 отдаёт эти файлы в каталоге cgroup контейнера (docs.docker.com/engine/containers/runmetrics), PSI — стандартный интерфейс ядра; всё это чтение файлов, без запросов к БД, и не создаёт нагрузки на измеряемый сервер, в отличие от текущих 4 вызовов `docker exec` в секунду.

### 5.3 Бесплатные улучшения (без нового времени прогона)
1. **Разобрать `status-*.txt`.** Уже пишутся в каждом CDC-прогоне, но `summarize.py` о них не знает (grep: только `bench/run_cdc_apply.sh` и README). Дельта `status-end − status-prepare` (и будущего `status-release`) даёт точные `apply_us`, `injection_us`, `flush_us`, `commit_us`, `merge_us`, `flushes`, `compactions`, `background_checkpoints` — без 1 Гц-квантования. Это ровно то, что `docs/features-local-bench.md:304-315` называет решающими метриками.
2. **Наклон очереди.** `pending` уже попадает в `samples.csv` (если переменная есть); добавить OLS-наклон за окно, first/last/max — и `live` начнёт отвечать «успевает/не успевает» без ожидания догона.
3. **Steady-state TPS.** `collect_sysbench` уже парсит интервалы (`summarize.py:545-571`), но в `ROLLUP_KEYS` идёт только финальный TPS (`:98-113`). Добавить `tps_steady` и `latency_p95_steady` (без первого и последнего интервала) — и `live`/A/B/C перестанут включать ramp-up.
4. **Пропуски и «пол» клиента** (M6/M5) — по одной колонке в summary.
5. **Счётчик вызовов харнесса.** Обёртка `bench_docker()` с длительностью и фазой в `docker-calls.csv`: отчёт сам покажет, сколько стоит управление (и не вернулось ли оно после оптимизаций).

## 6. План и критерии приёмки

| Приоритет | Что | Критерий готовности |
|---|---|---|
| P0 | Зафиксировать снимок харнесса и прогнать smoke (§8); H1/H2/H3 (окна по сэмплам и снимкам); N1 (факт фикстуры в meta); N4 (протокол блока) | 5 `drain`: abs(новая скорость − снимки) ≤5 %, CV ≤10 %; `catchup_s` отличается от «сэмплового» ≤0,5 с; в meta есть `COUNT(*)`/`data_length` |
| P0 | M2 (разбор `status-*.txt`), M7 (наклон очереди), M8 (steady-state) | summary содержит stage-метрики, `pending_slope_per_s`, `tps_steady`; smoke-тест на фикстуре |
| P1 | H4/H5/H7 (≤30 вызовов на прогон, версии раз на метку, без фиксированных sleep); N2 (cpuset), N5 (pool/redo), N3 (seed в паре) | `docker-calls.csv` ≤30; в окне `drain` ≤1 запрос/с; CV дренажа ≤10 %, OLTP CV ≤3 % |
| P1 | S1–S4 (binlog, DuckDB, CDC, ProxySQL), M1/M3/M4 (cgroup/PSI, ProxySQL global, env) | 10-минутная заливка без purge/ERROR; `summary.md` содержит лимиты, ФС, governor, PSI-метрики |
| P2 | N6/N7/N8, M5/M6, S5–S8 | шум-отчёт на каждый прогон; floor клиента в summary; healthcheck/порты задокументированы |

После P0-P1 повторить набор A–E и 5 дренажей: только тогда числа можно сравнивать с `docs/measurements-local.md` — старые и новые **несравнимы** (H1/H2 меняют методику).

## 7. Что проверено и подтвердилось

1. **Лимитов CPU/памяти нет.** `local/compose.yaml` не содержит `cpus`, `cpuset`, `mem_limit`, `deploy.resources`; `docs/local-stand.md:570-573` это подтверждает. Конкуренция четырёх ролей за 16 vCPU — реальность, а не гипотеза.
2. **В харнессе нет ни одной метрики хоста/контейнера.** grep по `bench/` на `iostat|mpstat|pidstat|vmstat|sar|pressure|cgroup|stats_mysql_global` — ноль. `sysstat` стоит в образе (`local/images/client/Dockerfile:9`), но не используется.
3. **Сэмплер — не «exec на сэмпл».** Он запускается один раз на прогон (`common.sh:957-969`) и живёт до остановки; 1 Гц. Настоящие «exec на сэмпл» — в управляющих циклах: 4 вызова на итерацию (`common.sh:747-756,783-792`).
4. **Полный `SHOW GLOBAL STATUS` — не узкое место сам по себе.** Это 1 запрос/с, сотни строк, единицы/десятки КБ/с; сервер всё равно собирает все переменные. Дороже — клиентский процесс на каждый управляющий опрос (4/с в дренаже), а не сам дамп. При этом дамп используется на ~10 %: 65 переменных `Duckdb_cdc` + 4 extra, остальное выбрасывается.
5. **События стоят двух вызовов docker.** `bench_event_time` — `inspect` + `exec python3` (`common.sh:265-272`); на `live` 9 событий; `load_end` пишется после выхода sysbench, `measure_start` — до его старта.
6. **Версии — 19 вызовов и два sha256 на каждый прогон** (`common.sh:1143-1169`), включая чтение файлов `.so` в контейнере реплики.
7. **Прокси-сценарии без серверных метрик.** `bench_start_sampler` — только в `run_cdc_apply.sh:418,482,517`; в `run_proxysql.sh` сэмплера нет; digest снимается один раз в конце (`run_proxysql.sh:452,491,523,560`).
8. **`status-*.txt` собираются и не парсятся.** `run_cdc_apply.sh:330-336,408-409,605` пишет, `summarize.py` не читает (grep: только упоминания в README).
9. **Окна и допуски.** `summarize.py:232-243,250-272` — счётчики с ±1,5 с; `:323-342` — окна только из событий; `:98-113` — в rollup финальный TPS, не steady-state.
10. **Настройки стенда.** 512M pool/256M redo/`io_capacity=400`, `binlog-space-limit=2G`, `duckdb 1G/1G` (`group_vars/local.yml:26-37`); ProxySQL `threads=4`, мониторы не заданы (`proxysql.cnf.tmpl:9-17`); healthcheck 5 с (`compose.yaml:3-8`); `chown -R` в entrypoint (`entrypoint.sh:26`); `up.sh` собирает по умолчанию и пересоздаёт пару (`up.sh:273-306`).
11. **Фикстура подтверждена частично.** 100k в `local.yml:86`, 1M в `measurements-local.md:14`, 100k в дефолтах; `table_size_measured` — только `sbtest1`, остальное `SUM(TABLE_ROWS)`, реплика не считается.
12. **Внешние дефолты.** ProxySQL: `mysql-monitor_read_only_interval=1000`, `ping=8000`, `connect=60000` (в разделе connect указано 120000), `mysql-threads=4` — proxysql.com/documentation/global-variables. MariaDB: `performance_schema` по умолчанию 0 — mariadb.com/docs (performance-schema-system-variables).

**Что не подтвердилось как значимая проблема:**
- «сэмплер делает docker exec на каждый сэмпл» — нет, он один на прогон;
- «парсинг `SHOW GLOBAL STATUS` целиком — главная стоимость» — нет, главная стоимость в клиентских процессах управляющих опросов;
- «харнесс пересоздаёт контейнеры» — нет, это делают `up.sh`/`reset.sh`; но харнесс этого не замечает (N4).

## 8. Пересечения с `bench-harness-review` и текущие риски

- **Не пере-открываю** корректностные дефекты: M1/M2/M5 (имена `backlog_records`/`src_transactions`, единицы `applied`), P1/P2 (ошибки в статистике латентности), H3/S2 (фикстура), R2 (метаданные). Они уже описаны в `docs/reviews/bench-harness-review.md`; здесь — только их влияние на скорость/точность (N1, H1/H2) и ссылки.
- **Рефакторинг частично закрыт по ходу ревью — снимок надо зафиксировать.** В текущем дереве `run_cdc_apply.sh` уже читает бэклог через `bench_cdc_backlog` (оба имени), пишет `table_size_measured` и вызывает `bench_measure_source_fixture`/`bench_meta_fixture_facts` (`:348,367,374,581`); `common.sh` умеет `bench_cdc_backlog_name` (`:627-636`) и `bench_cdc_require_metrics` (`:696-708`). Это снимает прежний блокер, но не все: `bench_record_versions` по-прежнему вызывается на каждый прогон (`:590`), `status-release.txt` не пишется, а сэмплера в A/B/C/E нет. Перед серией — зафиксировать коммит/хэши (шапка), прогнать `bench/tests/smoke.sh` и только потом мерить: иначе числа будут из разных версий харнесса.
- **`bench_record_versions` в текущем виде — регрессия по стоимости** (H5): в старом снимке было 4 вызова, стало 19 + sha256 `.so`. Если файл продолжат править, проверьте, что версии снимаются раз на метку, а не в `run_one`.
- **Как читать `docs/measurements-local.md`.** 4,8 с догона — в основном H2; 74k tx/s — нижняя оценка из-за H1; 5,5× разброс — это H1 + отсутствие протокола (N4) + checkpoint/vacuum (S3) + диск, а не только «шумная машина». Пересчитывать эти числа на новых прогонах только после P0.

## Приложение A. Модель окон (воспроизводимо)

Модель: истинный дренаж T секунд, `applied` растёт линейно; сэмплер 1 Гц со случайной фазой; `release` в 0; `cleared` — после сетки опроса 1,25 с, одного подтверждения и метки события 0,15 с; `summarize` берёт сэмплы в `[release−1,5; cleared+1,5]` и считает `Δapplied/Δt` по первому и последнему. Код (локально, без стенда):

```python
import random, statistics
def sim(T, phase, tol=1.5, sample_window=False):
    A1 = 1000.0
    applied = lambda t: 0.0 if t <= 0 else (A1 if t >= T else A1 * t / T)
    samples, t = [], phase - 30
    while t < T + 30:
        samples.append((t, applied(t))); t += 1.0
    n = 1
    while n * 1.25 < T: n += 1
    cleared = n * 1.25 + 1.25 + 0.15
    win = [(x, v) for x, v in samples if -tol <= x <= cleared + tol]
    if sample_window:
        start = next(x for x, v in samples if x >= 0)
        win = [(x, v) for x, v in samples if x >= start]
        end = max(x2 for (x1, v1), (x2, v2) in zip(win, win[1:]) if v2 > v1)
        win = [(x, v) for x, v in win if x <= end]
    (x0, v0), (x1, v1) = win[0], win[-1]
    return (v1 - v0) / (x1 - x0) / (A1 / T) - 1
vals = [sim(4.0, i / 100) for i in range(100)]
print(statistics.fmean(vals), min(vals), max(vals))  # -0.523 -0.556 -0.500
```

Ограничение модели: реальная кривая не линейна; но знак и порядок смещения определяются не кривой, а лишним временем на краях окна (до 1,5 с до `release` и до 1,5 с после `cleared`), поэтому вывод устойчив.

## План работ против фактического состояния

> Источник: `docs/reviews/plan-vs-reality.md`

**Снимок:** 2026-12-14 00:52 CET.
**План:** `/Users/aleksei/Desktop/transcription_output_2026-12-12/aleksei_tasks_2026-12-12.md` (далее «план»; ссылки `план:NN` — строки этого файла). В шапке плана стоит «Обновлён 14.12.2026, 01:00», фактический mtime файла — 00:37:48, то есть план написан до сегодняшних правок и ревью.
**Репозиторий:** `cdc-bench-infra`, `main`, HEAD `28503be` (2026-12-14 00:38).
**Рабочее дерево грязное:** на момент снимка другой агент правил `bench/*` (mtime 00:46–00:52) и добавил `bench/branching/run_raw_branch.sh`, `bench/tools/sql_digest.py` и пять новых `docs/reviews/*.md` (ansible, security, terraform, perf-optimizations, docs-consistency); к 00:53 к ним добавились `branching-harness-review.md` и `local-stand-review.md`. Всё, что ниже помечено «HEAD», относится к коммиту `28503be`; формулировка «в рабочем дереве» — к снимку 00:52. Эти правки не закоммичены и в замеры/план не входят.

## Короткий вывод

1. **Шаги 3–5 отмечены «готово» преждевременно.** Локальная пара `.so` отсутствует, реплика поднята в режиме analytics без CDC, `local/artifacts` пуст; числа из `measurements-local` не восстановимы, а условия «8×1M» противоречат текущему стенду (8×100k).
2. **Замер C недействителен для запроса 03:** старый `03_order_by_k.sql` не матчился правилом и уходил в OLTP; проверка маршрута на HEAD (`LIKE` по digest с литералами) не могла пройти. Правки появились только в незакоммиченном рабочем дереве (00:46–00:52), после замеров.
3. **Ansible для AWS не готов:** A2 (ключ TLS 0600 root:root при `mariadbd` под `mysql`) и три блокера `ansible-review` (R1 handler, R2 позиция binlog, R3 генератор инвентаря). «ansible-lint 0 failures» — верно, но он не ловит эти runtime-ошибки.
4. **Бранчинг и GPU — каркас, а не измерения:** XFS/reflink в коде нет (только Btrfs-плечо), у GPU нет `backends/sirius.sh`, B/C выходят с кодом 3.
5. **Шаг 8 («демо-стенд, не начато») — единственный, где статус плана совпадает с фактом.** Шаг 9 заблокирован не только оплатой, но и A2/R1–R3/TF-13/TF-16.

## 0. Метод и границы

| Проверка | Результат |
|---|---|
| `tests/smoke.sh` (репозиторный смоук) | **29 PASS, 0 FAIL, 1 SKIP** (пропущен только `envs/archive` без `.tf`); terraform fmt + validate для модуля и четырёх env, ansible syntax 7/7, yaml/compose/secrets — чисто |
| `scripts/check-repo.sh` | **OK, 0 пропущенных**: fmt, ansible syntax (6 плейбуков), yaml (81 файл), compose, markdown (28 файлов) |
| `bench/tests/smoke.sh` | OK: статические проверки харнесса проходят |
| `bench/branching/tests/smoke.sh` | **45 проверок OK** (сам скрипт предупреждает: зелёный смоук означает «код согласован», а не «сценарий работает на хосте») |
| Локальный docker-стенд | 4 контейнера up (source, replica, client, proxysql); ProxySQL 3.0.13-613-ge49994f |
| `bash local/check-routing.sh` | **проходит**: report -> hostgroup 30, OLTP -> 10; план §4 про версию и правило подтверждается |
| Живые пробы ProxySQL (read-only, только `stats_mysql_query_digest`) | одиночная строка `SELECT id,k ...` -> hostgroup 30; та же строка с переносами (старый файл `03`) -> hostgroup 10; `LIKE 'SELECT k % 100 AS bucket...'` по `digest_text` -> 0 строк |
| Проверка стенда по SQL | `SELECT COUNT(*) FROM cdc_bench.sbtest1` = **100000**; на реплике только `sbtest3` (3 строки), CDC-плагина нет |
| GPU-репозиторий | склонирован read-only в `/tmp`; план и каркас есть, GPU-бэкенда нет |
| `homelab_gpustack.gpu_status` | брокер idle, модель не загружена; при этом `external_bytes` ≈ 49 ГБ, `available_llm_bytes` = 0 |
| PR #24 | `gh`: **OPEN**, head `cdc-apply-speed`, API на голове PR = **10** |

**Не проверялось:** homelab (по правилу задачи ничего не запускалось), AWS, `terraform apply`, живые прогоны. Ничего не коммитилось, код не правился. Числа плана не перемерялись.

## 1. Таблица «пункт плана -> факт -> вердикт»

| # | Пункт плана | Факт | Вердикт |
|---|---|---|---|
| 1 | Ревизия `cdc-bench-infra` — готово (`план:10`, `план:24`) | `docs/infra-review.md` — это ревизия **коммита `28cbcee`**, то есть legacy-состояния до переписывания (`docs/infra-review.md:3-4`). После неё появились `docs/reviews/2026-12-13-pre-bench-review.md` (5 блокеров), `bench-harness-review.md` (2 блокера), а сегодня — `ansible-review.md` (3 блокера), `security-review.md`, `terraform-review.md`; план их не упоминает. | **устарело/неполно** |
| 2 | Terraform: модуль и формы — готово (`план:11`) | Модуль `bench-cluster` и env `arm-article`, `fast-x86`, `one-node`, `build` есть; `terraform fmt` и `validate` проходят (смоук: 6 PASS, 1 SKIP). Но `make inventory` ссылается на несуществующий путь (`Makefile:68`), в четырёх env побайтно одинаковы `main.tf`/`variables.tf`/`outputs.tf`, CI не запускает `terraform validate` (`ci.yml:75-79`). | **верно по validate, неполно** |
| 3 | Ansible: роли для локального и AWS-стендов — готово (`план:12`) | 7 ролей и 7 плейбуков есть, syntax-check 7/7; по `docs/reviews/ansible-review.md` ansible-lint production даёт 0 failures. Но там же **3 блокера**: handler без роли (`site.yml:48-56`), `site.yml` не снимает позицию binlog (`:52-55`), генератор инвентаря не читает собственный output (`from_terraform.py:211-217`); плюс старый блокер A2 (права TLS-ключа). | **неполно; для AWS не готово** |
| 4 | Сборка тройки (MariaDB 13.2.1 + движок + CDC, API 10) — готово (`план:13`) | Стенд поднят, но **в режиме analytics**: `local/status.sh` пишет «release DuckDB engine, no CDC module», `CDC absent`; каталог `local/images/mariadb/duckdb-pair/` отсутствует, `up.sh --pair` падает на `require_pair_files` (`up.sh:97-125,231-236`); `local/artifacts` пуст. API 10 относится к PR #24, но артефактов пары нет. | **неполно/устарело** |
| 5 | Локальный замер перфа и ProxySQL A–E — готово, числа в работе (`план:14`) | Числа в `docs/measurements-local.md` совпадают с планом, но **сырых артефактов нет** (`local/artifacts` пуст, а документ ссылается на `local/artifacts/bench/...`); условия «8×1M» противоречат `docs/bench-methodology.md:347` (локально 8×100k) и фактическому стенду (100 000 строк); в замерах C запрос 03 уходил в hostgroup 10, а проверка маршрута на HEAD не могла пройти. | **неполно/устарело; числа требуют перепрогона** |
| 6 | Бранчинг: харнесс — код готов, прогонов не было (`план:15`) | Харнесс есть, 45 статических проверок проходят, прогонов действительно нет. Но XFS-плеча через reflink в коде нет: `--fs xfs` — это внешняя ФС образа (`prepare_fs.sh:48`), внутри всё равно Btrfs (`bench/branching/README.md:370`); `docs/branching-bench-plan.md:1233-1266` перечисляет недостающие M1/M2/M3/M4. | **неполно (готов только Btrfs-путь)** |
| 7 | GPU-аналитика: план и код готовы, в отдельном репо (`план:16`) | Репозиторий есть, план и харнесс (A/A′/B/C, check_env, prepare_data, run, summarize) есть. Но GPU-бэкенд — заглушка: `backends/gpu_stub.sh` выходит с кодом 3, `README.md:55-58` прямо говорит, что `backends/sirius.sh` нет; B/C не могут дать числа. `sirius_status()` описан в плане, но автоматической проверки в коде нет. | **неполно: каркас готов, измерения B/C невозможны** |
| 8 | Ansible демо-стенда + контракт Александру — не начато (`план:17`, `план:87`) | Ролей `grafana`/`snapshot` нет, инвентаря `magento` нет, переменных `oltp_host`/`analytics_host`/`proxysql_host`/`mode` в репозитории нет. | **верно** |
| 9 | AWS: отложено в конец (`план:18`, `план:91`) | Отложено — верно. Но блокирует не только оплата: A2 (TLS), R1–R3 (Ansible), TF-13/TF-16 (Makefile/квоты), устаревший `docs/CDC_APPLY_SPEED_AWS_PLAN.md` (API 8, старые скрипты и tfvars). | **неполно (причина блокировки шире, чем в плане)** |

### 1a. Проверка чисел из `план:36-43`

| Строка плана | Что в плане | Что в репозитории | Вердикт |
|---|---|---|---|
| `план:38` | live 1391 tx/s, источник 1378, лаг p95 2 с, догон 4,8 с, 8×1M | Совпадает с `docs/measurements-local.md:31`; но артефактов нет, а размер фикстуры в документах противоречив (8×1M против 8×100k) | **числа совпадают с документом, но не подтверждены** |
| `план:39` | drain 49–74k на бэклоге ~250k | В `docs/measurements-local.md:32` только 74 139 на 276 389; 49k нигде нет, калибровка даёт 6,3–34,9k (`:88-90`), разброс 5,5× | **неполно: нижняя граница 49k не подтверждена** |
| `план:40` | ProxySQL на OLTP 1141 -> 909 TPS, p95 4,3 -> 5,9, 3 прогона | Совпадает с `docs/measurements-local.md:45-51`; артефактов нет | **совпадает, но не восстановимо** |
| `план:41` | ProxySQL + отчёты 796 TPS, p95 10,8 | Совпадает с документом; но в C запрос 03 уходил в OLTP, поэтому «отчёты на реплике» верно не для всего набора | **неполно/частично недействительно** |
| `план:42` | DuckDB быстрее InnoDB в 18–64 раза | Совпадает с таблицей `docs/measurements-local.md:57-68`; 03-я строка «через прокси» измеряла InnoDB под нагрузкой, а не DuckDB | **в основном верно, 03 требует оговорки** |
| `план:43` | `ORDER BY k LIMIT 20` медленнее в 14 раз | Совпадает с документом; конкретная пара «D через прокси» для 03 была не DuckDB, поэтому вывод держится на прямом D (2,96 мс) и E (0,23 мс), а не на 3,33 мс | **вывод правдоподобен, число-основание нужно уточнить** |

## 2. Замечания

### P1 — blocker — пара для CDC не воспроизводится, а шаг 4 помечен «готово»
- **Файлы/строки:** `local/images/mariadb/Dockerfile:68-76`; `local/up.sh:97-125,231-236`; `local/README.md:99-113`; `local/artifacts`; `docs/measurements-local.md:111`.
- **Что не так:** план (`план:13`) и §2 (`план:26`) говорят, что `up.sh --pair` поднимает пару из локально собранных `.so`, и что тройка уже собрана. В репозитории нет каталога `local/images/mariadb/duckdb-pair/` (и четырёх файлов, которые требует `require_pair_files`), в `local/artifacts` нет ни одного `.so`; текущая реплика — релизный движок без CDC.
- **Доказательство:** `ls local/images/mariadb/duckdb-pair` -> No such file; `bash local/status.sh` -> `analytics: release DuckDB engine, no CDC module in the container`, `engine ACTIVE 2.0`, `CDC absent`; `docker exec replica ... information_schema.PLUGINS` -> только `DUCKDB*`, без `DUCKDB_CDC`; на реплике одна таблица `sbtest3` (3 строки); `local/artifacts` пуст, хотя `docs/measurements-local.md:111` перечисляет `local/artifacts/bench/{live2k,...}`.
- **Как исправить:** либо пересобрать пару из PR #24 (`duckdb_engine`, API 10) и `raftedproc/dt-plugin@cdc-apply-speed` (VERSIONS 2.0.1-3), положить четыре файла в `duckdb-pair`, записать sha256 и поднять `up.sh --pair`; либо честно понизить статус шага 4 до «сборка описана, артефакты утрачены, воспроизведение не подтверждено».

### P2 — high — `local.yml` не включает CDC в pair-режиме без ручного флага
- **Файлы/строки:** `ansible/playbooks/local.yml:24-41,72-103`; `ansible/group_vars/local.yml:55`; `local/README.md:268-273`; `docs/local-stand.md:588-590`.
- **Что не так:** гейт ищет `local/artifacts/duckdb_cdc.so`; в pair-режиме README требует держать `local/artifacts` пустым (иначе entrypoint перекрывает модули образа). То есть документированная последовательность «`up.sh --pair`, затем `local.yml`» не включает CDC; нужен `-e local_cdc_available=true`, о котором план не знает.
- **Доказательство:** `ansible/playbooks/local.yml:24-41` (`stat` по `cdc_plugin_so_src` -> `local_cdc_available`), `:74,:103` (CDC-роль под этим флагом); `ansible/group_vars/local.yml:55`; `local/README.md:270-273`; `docs/local-stand.md` прямо перечисляет это в ограничениях.
- **Как исправить:** определять pair по `REPLICA_TARGET=analytics-pair`/метке образа или требовать явный флаг в документированной команде; в `README` и `local-stand` прописать один рабочий сценарий.

### P3 — blocker — условия замеров (8×1M) не совпадают ни с документами, ни со стендом
- **Файлы/строки:** `план:38`; `docs/measurements-local.md:14`; `docs/bench-methodology.md:347`; `ansible/playbooks/local.yml:86`; `bench/run_cdc_apply.sh:34`.
- **Что не так:** план и measurements говорят «8 таблиц × 1 000 000 строк», methodology — «8×100k локально», дефолт харнесса и `local.yml` — 100 000, фактический стенд — 100 000 на таблицу. Без артефактов нельзя доказать, что замер шёл на 1M; числа из `план:36-43` условны.
- **Доказательство:** `SELECT COUNT(*) FROM cdc_bench.sbtest1` -> 100000 (все восемь таблиц по 100k); `docs/bench-methodology.md:347`; `ansible/playbooks/local.yml:86` (`bench_table_size: 100000`); `bench/run_cdc_apply.sh:34` (`TABLE_SIZE=100000`); `local/artifacts` пуст.
- **Как исправить:** в плане и measurements указать фактический размер; добавить row counts в `meta.json`/`summary.md`; либо перемерить на заявленном 8×1M, либо исправить документы на 8×100k.

### P4 — high — в замерах C запрос 03 уходил в OLTP; число C недействительно для 03
- **Файлы/строки:** `git show 28503be:bench/queries/03_order_by_k.sql` (многострочный); `local/config/proxysql.cnf.tmpl:32`; `local/config/proxysql-apply.sql.tmpl:23`; `docs/measurements-local.md:77`; HEAD `bench/run_proxysql.sh:432`.
- **Что не так:** правило 1 — `match_pattern` с буквальными пробелами; старый текст 03 имел перенос перед `FROM`, поэтому не матчился. В `docs/measurements-local.md:77` написано «исправлено в `bench/queries/03_order_by_k.sql`», но на HEAD файл всё ещё был многострочным; правка появилась только в рабочем дереве в 00:46 и не закоммичена.
- **Доказательство:** живая проба: одиночная строка `SELECT id,k FROM sbtest2 ORDER BY k LIMIT 20` -> hostgroup 30 (ошибка 1146, таблицы нет на реплике); та же строка с переносами (форма старого файла) -> hostgroup 10 и успешное выполнение; в `stats_mysql_query_digest` для одного digest видны hostgroup 30 и 10.
- **Как исправить:** закоммитить однострочный 03; перезапустить C; в плане пометить числа C как «до исправления 03»; добавить в C обязательную проверку маршрута каждого запроса.

### P5 — high — проверка маршрутизации C на HEAD не могла пройти (литералы в `LIKE` по digest)
- **Файлы/строки:** HEAD `bench/run_proxysql.sh:320-355`; `docs/measurements-local.md:77`; рабочее дерево `bench/tools/sql_digest.py` и `bench/lib/common.sh:1023-1030`.
- **Что не так:** `proxy_verify_report_digests` искал `digest_text LIKE 'SELECT k % 100 AS bucket...'`, но ProxySQL нормализует литералы в `?`; совпадений не было, проверка только предупреждала и выставляла `route_ok=0`, прогон продолжался. На HEAD C не имел работающей проверки, что отчёты ушли на 30.
- **Доказательство:** живой `digest_text` — `SELECT k %? AS bucket,COUNT(*) ...`; `SELECT COUNT(*) ... LIKE 'SELECT k % 100 AS bucket%COUNT(*)%'` -> 0; код HEAD в ветке `proxy_verify_report_digests`; в рабочем дереве уже добавлен `sql_digest.py` (не закоммичен).
- **Как исправить:** закоммитить нормализованное сравнение; при несовпадении hostgroup завершать C кодом 3/1, а не `bench_warn`; перезапустить C и приложить digest-снимки.

### P6 — blocker — Ansible/AWS: три блокера + A2, шаг 3 «готово» неверен
- **Файлы/строки:** `ansible/roles/common/tasks/tls.yml:49-58,162-171`; `ansible/playbooks/site.yml:48-56,52-55`; `ansible/inventory/from_terraform.py:211-217`; `ansible/playbooks/_secrets.yml:14-30`; `ansible/playbooks/site.yml:14-18`.
- **Что не так:** ключ TLS ставится `0600 root:root`, а `mariadbd` работает под `mysql` (A2/S13) — SSL не поднимется; по `ansible-review` R1 (handler `mariadb restart` без роли), R2 (нет позиции binlog/`capture_position`), R3 (инвентарь из `terraform output` не генерируется); `_secrets.yml` спрашивает пароли и в `--check`; build-хост не входит ни в один плейбук.
- **Доказательство:** `docs/reviews/ansible-review.md:23-31` (3 блокера), `:164` (A2 подтверждён), `docs/reviews/security-review.md:372-390` (S13/A2), `docs/reviews/2026-12-13-pre-bench-review.md:21` (5 блокеров); `common/tasks/tls.yml:56-58` и `:162-171`.
- **Как исправить:** `owner: root, group: mysql, mode: 0640`; включить роль `mariadb` в CDC-плей или вынести handler; передать позицию binlog и `cdc_plugin_capture_position`; починить генератор инвентаря; убрать `vars_prompt` из check-режима; добавить build-хост.

### P7 — high — бранчинг: XFS-плечо и часть пяти метрик не реализованы
- **Файлы/строки:** `план:62-68`; `bench/branching/prepare_fs.sh:48`; `bench/branching/README.md:370`; `docs/branching-bench-plan.md:1233-1266`; untracked `bench/branching/run_raw_branch.sh`.
- **Что не так:** план обещает «то же на XFS (методика — reflink)» и пять метрик, но в харнессе `--fs xfs` означает внешнюю ФС образа, внутри всё равно Btrfs; `reflink` в коде не встречается. Appendix B плана перечисляет недостающие M1 split, M2 handshake, M3 фиксированные 1 ГиБ, M4 stall. Новый `run_raw_branch.sh` — Btrfs-путь без branchctl, не XFS/reflink; он не закоммичен и нигде не referenced.
- **Доказательство:** `grep -rn reflink bench/branching` -> пусто; `prepare_fs.sh:48` (`other filesystem of the lab image`); `README.md:370` («внутри образа всё равно Btrfs»); Appendix B; `git status` показывает `?? bench/branching/run_raw_branch.sh`, в файле 1451 строка и `main "$@"`, но ссылок на него нет.
- **Как исправить:** в плане оставить только Btrfs offline-плечо как готовое; XFS/reflink вынести в отдельную задачу с кодом `--branch-method reflink` и тестом; не запускать XFS-ячейку до этого.

### P8 — high — GPU: B/C нельзя измерить, бэкенд отсутствует
- **Файлы/строки:** `liqlos/duckdb-gpu-bench` `README.md:55-58`, `backends/gpu_stub.sh:44,72`, `docs/gpu-analytica-bench.md:1035`; `план:81-82`.
- **Что не так:** план говорит «код готов» и предлагает `run_gpu_bench --config b` -> `--config c`; в репозитории есть только контракт-заглушка, которая выходит с кодом 3 и прямо пишет, что B/C не могут дать числа. Реальный `backends/sirius.sh` — пункт чек-листа, не код; проверка `sirius_status()` не автоматизирована.
- **Доказательство:** `README.md:55-58`; `backends/gpu_stub.sh:44,72`; `docs/gpu-analytica-bench.md:1026,1035`; в `/tmp`-клоне нет `backends/sirius.sh`.
- **Как исправить:** в плане разделить «план + каркас готовы» и «GPU-бэкенд отсутствует»; шаги 4-5 считать заблокированными до появления `backends/sirius.sh`; `sirius_status()` проверять отдельным гейтом в раннере.

### P9 — medium — «пять метрик» названы неверно, BACKUP STAGE не входит в пять
- **Файлы/строки:** `план:67`; `docs/branching-bench-plan.md:44-52,68-70`; Appendix B.
- **Что не так:** план перечисляет «снапшот, старт ветки, прирост места, деградация, offline BACKUP STAGE». В плане бранчинга пять метрик — M1 снапшот, M2 старт, M3 место, M4 деградация, **M5 offline-простой**; BACKUP STAGE — отдельный необязательный опыт §5.10. Кроме того, M1/M2/M3/M4 в харнессе пока неполные (Appendix B).
- **Доказательство:** `docs/branching-bench-plan.md:44-52`; `:68-70`; `:1233-1266`.
- **Как исправить:** переписать пункт 3 плана под M1–M5; BACKUP STAGE вынести в «дополнительно»; указать, какие из M1–M4 уже снимаются, а какие нет.

### P10 — medium — размеры 20/40/100 ГБ посчитаны неверно
- **Файлы/строки:** `план:71`; `docs/branching-bench-plan.md:111-148`; `bench/branching/README.md:136-138`.
- **Что не так:** по арифметике плана бранчинга S=20 даёт пик ~44,5 ГиБ в парном режиме и помечается «впритык», S=40 в таблице нет (парный пик ~84,5 ГиБ), а правило gate требует free >= пик + 5 ГБ. План же говорит «20 реально, 40 впритык».
- **Доказательство:** `docs/branching-bench-plan.md:126-130`; `bench/branching/README.md:136-138` («20 — внешний образ 24 ГиБ; 40 — только при extra-gib 2 и запасе»).
- **Как исправить:** «20 — впритык в парном режиме; 40 — только последовательно и с запасом; 100 — нет»; указать режим (парный/последовательный) в пункте.

### P11 — medium — нижняя граница drain 49k не подтверждена
- **Файлы/строки:** `план:39`; `docs/measurements-local.md:32,88-90`.
- **Что не так:** в документе только 74 139 tx/s; 49k нет ни в документе, ни в калибровке (6 328 / 34 871 / 27 422). Похоже, число перенесено из другого прогона без ссылки.
- **Доказательство:** `grep -rn 49 docs` не даёт 49k; `docs/measurements-local.md:32,88-90`.
- **Как исправить:** оставить «74,1k (один прогон; разброс 5,5×)» и убрать 49k либо дать источник/артефакт.

### P12 — medium — план не знает о двух ревью с блокерами и о сегодняшних ревью
- **Файлы/строки:** `план:10,14,15`; `docs/infra-review.md:3-4`; `docs/reviews/2026-12-13-pre-bench-review.md:21`; `docs/reviews/bench-harness-review.md` (сводка); `docs/reviews/ansible-review.md:23-31`; `docs/reviews/security-review.md`; `docs/reviews/terraform-review.md`.
- **Что не так:** в плане нет колонки «открытые находки»; шаг 1 ссылается на ревизию legacy, а не на актуальное состояние; шаги 2-4 помечены «готово» при открытых блокерах A2/L1/R1-R3 и major-находках T/TF.
- **Доказательство:** перечисленные файлы; `docs/reviews/2026-12-13-pre-bench-review.md:21` (5 блокеров), `ansible-review.md:23-31` (3 блокера).
- **Как исправить:** к каждому шагу добавить ссылку на актуальное ревью и список открытых ID; «готово» заменить на «готово с открытыми блокерами» там, где они есть.

### P13 — medium — версия/API пары названы по-разному, провенанс не записан
- **Файлы/строки:** `план:13`; `docs/measurements-local.md:10-11`; `docs/CDC_APPLY_SPEED_AWS_PLAN.md:34`; `docs/local-stand.md:630-640`; `docs/reviews/docs-consistency-review.md:40`.
- **Что не так:** в документах одновременно 2.0.1, 2.0.1-3, 2.0.2 и API 8/10/15. Проверено: PR #24 на `liqlos/duckdb-engine` открыт, его голова `f32fc833` имеет API 10; `raftedproc/dt-plugin@cdc-apply-speed` имеет VERSIONS 2.0.1-3 и нужные status-переменные. Но в репозитории нет ни одного артефакта этой пары, а единственное локальное дерево движка (`~/Downloads/cdc-engine`) — API 15/2.0.2.
- **Доказательство:** `gh pr view 24` (OPEN, head `cdc-apply-speed`), raw `duckdb_plugin_api.h` на голове PR -> `#define DUCKDB_PLUGIN_API_VERSION 10U`; dt-plugin VERSIONS -> 2.0.1-3; `docs/local-stand.md:630-640` говорит, что число API не фиксируется; `docs/measurements-local.md:10-11` фиксирует 10; `docs/CDC_APPLY_SPEED_AWS_PLAN.md:34` — API 8.
- **Как исправить:** в плане и `meta.json` записать SHA PR/веток и sha256 обоих `.so`; одну формулировку версии (PLUGIN_VERSION) и API (фактическое N); «API 8» в AWS-плане пометить историческим.

### P14 — medium — артефактов замеров нет, а план подаёт числа как факты
- **Файлы/строки:** `docs/measurements-local.md:94,111`; `план:34-43`; `local/artifacts`.
- **Что не так:** `docs/measurements-local.md:111` перечисляет каталоги артефактов, которых нет; `:94` говорит «одиночные наблюдения» и «нельзя верить эффектам меньше 3–5 раз», а план переносит числа в статус без этой оговорки и без ссылки на сырые данные.
- **Доказательство:** `ls local/artifacts` пуст; `find` не находит `samples.csv`/`summary.json`; `docs/measurements-local.md:94`.
- **Как исправить:** либо восстановить/приложить артефакты и контрольные суммы, либо в плане явно писать «предварительные одиночные наблюдения, сырые данные утрачены, перепрогон обязателен».

### P15 — medium — целый workstream (экспериментальные переключатели) не попал в план
- **Файлы/строки:** `docs/features-local-bench.md:1-7,350-455`; `docs/measurements-local.md:108`; `план:58-92`.
- **Что не так:** есть отдельный план на 165 прогонов / ~12 ч машинного времени с калибровкой шума и парным дизайном, и `measurements-local` прямо ставит его следующим; в плане работ для него нет ни шага, ни оценки, ни зависимости перед AWS.
- **Доказательство:** `docs/features-local-bench.md:1-7` (статус «план»), `:438-455` (бюджет 165 прогонов, ~12 ч); `docs/measurements-local.md:108`.
- **Как исправить:** добавить шаг 5.0/5.5 «feature toggles» с бюджетом и гейтами; поставить его после перепрогона CDC и до AWS (как и написано в features-плане).

### P16 — medium — AWS-план устарел и противоречит новому репозиторию
- **Файлы/строки:** `docs/CDC_APPLY_SPEED_AWS_PLAN.md:9-14,34,81,91`; `docs/reviews/terraform-review.md` (TF-17); `план:91`.
- **Что не так:** AWS-план описывает `perf_comparsion_scrpts/`, старые `cdcas_*` и tfvars, API 8, workspace `htap-cdc4`; в репозитории уже модуль `bench-cluster`, env `arm-article` и Ansible-роли, а часть tfvars удалена. План §5.4 отправляет читателя именно в этот документ.
- **Доказательство:** `docs/CDC_APPLY_SPEED_AWS_PLAN.md:9-14` (старые скрипты), `:34` (API 8), `:81,91` (старые tfvars); TF-17 в `docs/reviews/terraform-review.md`.
- **Как исправить:** переписать AWS-план под `terraform/envs/arm-article` + `ansible/playbooks/site.yml` или явно пометить его «историческая разведка, не инструкция»; убрать API 8.

### P17 — low — утверждение «bash остался только в deploy/ и measure/» неверно
- **Файлы/строки:** `план:109`; `git ls-files '*.sh'`.
- **Что не так:** вне `deploy/` и `measure/` отслеживается 32 bash-скрипта: `local/up.sh`, `local/down.sh`, `local/status.sh`, `local/check-routing.sh`, `bench/run_cdc_apply.sh`, `bench/run_proxysql.sh`, `bench/run_queries.sh`, `bench/lib/common.sh`, `bench/branching/*.sh`, `tests/*.sh` и др. «Рабочий путь — Ansible» тоже неверно для локального стенда: его поднимает `local/up.sh`, а Ansible только донастраивает.
- **Доказательство:** `git ls-files '*.sh' | grep -v '^deploy/' | grep -v '^measure/' | wc -l` -> 32; `local/README.md:38-52` (запуск через `up.sh`).
- **Как исправить:** переформулировать: «legacy-скрипты без идемпотентности — только deploy/measure; рабочие обёртки — local/ и bench/, провижининг — Ansible».

### P18 — low — гигиена и CI: часть заявленных гейтов не покрывает то, что обещает
- **Файлы/строки:** `git ls-files` (3 `__pycache__/*.pyc`); `ansible/.gitignore:7`; `ansible/roles/bench/defaults/main.yml:12`; `local/.gitignore`; `Makefile:38`; `.github/workflows/ci.yml:75-79`; `README.md:17`.
- **Что не так:** в git лежат три `.pyc`; `results/` не в корневом `.gitignore` (там только `artifacts/`, `runs/`), хотя `bench_controller_results` пишет в `<repo>/results`; `local/images/mariadb/duckdb-pair/` не игнорируется; `make lint-md` вызывает отсутствующий `scripts/check-md.py` и молча печатает SKIP; CI не запускает `terraform validate` и ansible-lint; `README.md:17` ссылается на отсутствующий `docs/gpu-analytica-bench.md`.
- **Доказательство:** `git ls-files | grep __pycache__` (3 файла); `git check-ignore results/x` и `...duckdb-pair/x.so` -> не игнорируются; `Makefile:38`; `ci.yml:75-79`; `README.md:17`.
- **Как исправить:** удалить `.pyc` из индекса и добавить `__pycache__/`; добавить `results/`, `local/images/mariadb/duckdb-pair/`; либо вернуть `scripts/check-md.py`, либо убрать цель; добавить в CI `terraform validate` и ansible-lint (если он заявлен); поправить ссылку на GPU-документ.

### P19 — low — формулировка «обе карты держит LLM-брокер» неточна
- **Файлы/строки:** `план:78`.
- **Что не так:** на момент проверки `gpu_status` показывает брокер idle, модель не загружена; при этом `external_bytes` ≈ 49 ГБ и `available_llm_bytes` = 0. Карты заняты внешними процессами, а не загруженной моделью брокера; «согласовать паузу с брокером» может не освободить память.
- **Доказательство:** ответ `gpu_status` в 00:50: `service_state: idle`, `model.loaded: false`, `gpu.external_bytes: 49023025152`, `available_llm_bytes: 0`.
- **Как исправить:** написать «на картах ~49 ГБ внешней памяти; сначала выяснить, какой процесс держит, и согласовать его остановку»; после этого — `check_env.sh --config b`.

### P20 — low — план датирован будущим временем и не фиксирует снимок
- **Файлы/строки:** `план:3`; mtime плана.
- **Что не так:** в шапке «01:00», mtime 00:37; за 15 минут после плана появились незакоммиченные правки bench и пять ревью. План не указывает commit/снимок, поэтому его статусы невозможно воспроизвести.
- **Доказательство:** `ls -lT` плана -> 00:37:48; `git log -1` -> `28503be` 00:38; `git status` -> 18 изменённых/новых файлов.
- **Как исправить:** в шапке плана писать дату, коммит и явно «снимок рабочего дерева/HEAD»; после мержа правок обновить статусы.

## 3. Открытые вопросы: что уже отвечено

| Вопрос (`план:97-101`) | Что известно по репозиторию/замерам | Статус |
|---|---|---|
| Где брать MariaDB 13.2.2 для online-бранчинга | `docs/branching-bench-plan.md:19-24`: публично 13.2.2 нет (есть 13.2.0 Preview и 13.2.1 RC), online-путь требует ровно 13.2.2 (`src/main.rs:216`); план §5.1 уже решил снимать offline | **фактически отвечен: 13.2.2 нет, online не будет; вопрос нужно переформулировать в «когда появится/нужен ли online»** |
| Кто платит за AWS | В репозитории данных нет; terraform-ревью добавляет квоты/ключ/стоимость (TF-16) | **не отвечен** |
| Мержим ли PR #24 (API 10) | `gh`: PR OPEN, head `cdc-apply-speed`, API 10; пара для замеров живёт в ветках; без мержа воспроизводимость зависит от веток | **отвечен частично: merge не обязателен для локального перепрогона, но SHA/ветки нужно зафиксировать; вопрос остаётся к Роману** |
| Что публиковать при аффилиации с PLC | В репозитории нет | **не отвечен** |
| Нужен ли ARM-пакет и под какой дистрибутив | `terraform/envs/arm-article` (m7g) есть; `docs/local-stand.md:597-599`: релизный `.deb` движка только amd64, pair собирается под архитектуру хоста; автоматизации ARM-сборки нет | **отвечен частично: для ARM нужна сборка из исходников на arm64; пакета нет** |

## 4. Порядок работ: что можно сейчас, что заблокировано

| Работа | Можно ли сейчас | Чем заблокировано |
|---|---|---|
| Закоммитить и проверить правки bench (lock, digest, 03, pending fallback) | Да, без homelab | Ничем; но сейчас это чужие незакоммиченные правки |
| Перепрогон C/D после правки 03 | Только после появления snapshot на реплике | Сейчас на реплике нет `sbtest1..8`, CDC не включён; нужен pair/snapshot |
| Пересобрать пару и повторить live/drain/paced с артефактами | Нет | Нет `duckdb-pair`; сборка требует x86_64 Linux/homelab и исходников PR #24 + dt-plugin |
| Бранчинг, Btrfs-плечо | Нет (по правилу задачи homelab не трогаем) | Нужны root, loop, btrfs-progs/xfsprogs, MariaDB 13.2.1 на хосте, branchctl; место ~50 ГБ |
| Бранчинг, XFS/reflink | Нет | В коде нет reflink-плеча (P7) |
| GPU A/A′ | Частично | Нужен parquet-снимок `cdc_bench` и свободные карты; A′ можно на CPU |
| GPU B/C | Нет | Нет `backends/sirius.sh` (P8); карты заняты внешними ~49 ГБ |
| Feature toggles (~12 ч, 165 прогонов) | Нет | Нужен живой CDC-стенд и пара; в плане шага нет (P15) |
| Демо-стенд (grafana/snapshot/magento) | Да, независимо | Только решения по контракту; кода ещё нет |
| AWS | Нет | Оплата + A2 + R1-R3 + TF-13/TF-16 + устаревший AWS-план |

**Вывод по порядку:** ставить бранчинг «следующим шагом» можно только как Btrfs-плечо после `check_env`; XFS-ячейка и GPU-B/C не готовы кодом. Перед бранчингом/GPU правильнее восстановить доказательную базу замеров (пара + артефакты + перепрогон C) и закрыть feature-toggles, иначе числа для статьи останутся неподтверждёнными.

## 5. Чего в плане нет
- **Feature toggles** — целый план на 165 прогонов/~12 ч (`docs/features-local-bench.md`), который `measurements-local` ставит следующим, а план работ не упоминает.
- **Paced сломан** — `docs/measurements-local.md:33,76`: пейсинг ограничивает чтение binlog, а бэклог уже вычитан; 69k — это drain, а не paced. В плане `bench` по-прежнему описан как готовый.
- **C/03 и проверка маршрута** — см. P4/P5; план этого не знает.
- **Воспроизводимость стенда** — missing `.cnf` (L1), pair-артефакты, гейт `local.yml` (P1/P2), `local/artifacts` (P14).
- **Документальные противоречия** — digest против raw (P4/P5 и `docs-consistency-review`), версии/API (P13), fixture 8×1M/8×100k (P3), A–E в methodology против кода (см. `docs-consistency-review`).
- **Гигиена/CI** — tracked `.pyc`, `results/`, `duckdb-pair/`, `check-md.py`, отсутствие `terraform validate`/ansible-lint в CI (P18).
- **AWS-зависимости** — устаревший AWS-план, PR #24, API 8/10, квоты/ключ (P13/P16).
- **GPU-бэкенд** — каркас без `sirius.sh`; `sirius_status()` не автоматизирован (P8).
- **Новые (незакоммиченные) правки** — `run_raw_branch.sh`, `sql_digest.py`, изменения bench; план их не отражает.

## 6. Правки плана

1. **§1, строки 10-18:** заменить статусы на:
   - 1 — «готово как ревизия legacy (`28cbcee`); актуальное состояние — `docs/reviews/*`, открытые блокеры»;
   - 2 — «готово по validate; открытые TF-13/TF-16/TF-12»;
   - 3 — «не готово для AWS: A2, R1-R3, A10, A11; ansible-lint — 0 failures по `ansible-review`»;
   - 4 — «стенд поднимается; пара не воспроизводится: артефактов нет, API 10 только в PR #24»;
   - 5 — «числа — одиночные, артефактов нет; fixture 8×100k; C/03 до исправления; перепрогон обязателен»;
   - 6 — «готов Btrfs offline-путь; XFS/reflink и часть M1–M4 не реализованы; прогонов нет»;
   - 7 — «план и каркас готовы; GPU-бэкенда нет, B/C заблокированы»;
   - 9 — «отложено; блокирует не только оплата, но и A2/R1-R3/TF-13/TF-16».
2. **§2 (строки 24-30):** убрать «API 10» как факт без провенанса; добавить SHA PR #24 и `dt-plugin@cdc-apply-speed`; отметить, что `ansible-lint`/`changed=0` подтверждены только отчётом `ansible-review`, а не логом в репозитории.
3. **§3 (строки 36-43):** добавить сноску «одиночные наблюдения, сырые артефакты утрачены; fixture 8×100k по methodology/стенду, 8×1M — только в этом документе»; убрать 49k или дать источник; пометить C/03 как pre-fix.
4. **§4 (строки 49-56):** оставить вывод про raw `match_pattern` (подтверждён живой пробой), но добавить задачу «поправить `local/README.md:281`, `docs/local-stand.md:537`, `bench/README` и docs-consistency»; отметить, что правило по схеме пока не реализовано (в стенде правило по тексту).
5. **§5.1 (строки 62-71):**
   - п.3: «5 метрик» заменить на M1–M5 по `docs/branching-bench-plan.md:44-52`, BACKUP STAGE — отдельно;
   - п.4: XFS/reflink пометить «не реализовано, отдельная задача»;
   - размеры: «20 — впритык в парном режиме; 40 — только последовательно; 100 — нет»;
   - п.5: `BLOG_POST.md` — внешний файл `mdb-branching`, в этом репо его нет; указать путь/владельца.
6. **§5.2 (строки 75-83):** разделить «каркас/план готовы» и «GPU-бэкенд отсутствует»; шаги 2-5 перенести в блок «после появления `backends/sirius.sh`»; формулировку про карты заменить на «внешние ~49 ГБ, выяснить держателя».
7. **§5.4/§9 (строки 91 и 18):** перед AWS добавить A2, R1-R3, TF-13, TF-16 и «переписать `docs/CDC_APPLY_SPEED_AWS_PLAN.md` под новую структуру»; убрать «API 8».
8. **§6 (строки 97-101):** закрыть вопрос про 13.2.2 (ответ: публично нет, offline уже выбран); по PR #24 записать OID/ветки и решение; по ARM записать «нужна сборка на arm64, пакета нет»; оставить открытыми оплату AWS и публикацию при PLC.
9. **§7 (строки 105-109):** исправить пункт про legacy: «без идемпотентности только deploy/measure; local/ и bench/ — рабочие bash-обёртки, Ansible — провижининг»; добавить ссылку на живую проверку raw matching.
10. **Добавить §8 «Открытые технические долги»** со ссылками на P1-P20 (или на `docs/reviews/*`); обновить дату/commit/снимок в шапке.

## 7. Что проверено и подтвердилось
- **CI-гейты репозитория:** `tests/smoke.sh` — 29 PASS / 0 FAIL / 1 SKIP; `scripts/check-repo.sh` — OK, 0 skipped; terraform fmt+validate для модуля и четырёх env; ansible syntax 7/7; YAML/compose/secrets — чисто.
- **7 ролей и 7 плейбуков** — существуют, syntax-check проходит; ansible-lint production 0 failures (по `docs/reviews/ansible-review.md`, `uvx`, 98 файлов).
- **Локальный стенд** — 4 контейнера up; MariaDB 13.2.1 (source и replica), ProxySQL 3.0.13-613-ge49994f; `check-routing.sh` проходит (report -> 30, OLTP -> 10).
- **План §4/§7 про ProxySQL** — подтверждается живой пробой: `match_pattern` матчит **сырой** текст (перенос строки меняет hostgroup), digest в `stats_mysql_query_digest` нормализуется; правило по тексту хрупкое, вывод «надёжнее по схеме» обоснован.
- **PR #24** — существует, OPEN, head `cdc-apply-speed`, API 10; `dt-plugin@cdc-apply-speed` — VERSIONS 2.0.1-3 и status-переменные `backlog_records`/`pending_records`/`src_transactions`/`apply_thread_cpu_us`, то есть M1/M2/M3 старого harness-ревью к этой ветке не относятся (ревью читало другое дерево/снимок).
- **GPU-план** — статья Sirius/8,3× cost efficiency/отсутствие 2-GPU данных переданы в `docs/gpu-analytica-bench.md` точно; A/A′/B/C и `transfer_ms`/`latency_ms` в каркасе есть; отсутствует именно GPU-бэкенд.
- **Демо-стенд** — ролей grafana/snapshot, инвентаря magento и контракта переменных в репозитории нет; «не начато» верно.
- **Секреты** — `scripts/check-secrets.sh` чист; `ansible/playbooks/_secrets.yml` — не секрет, а `vars_prompt`-плей (не считается утечкой).

## 8. Ограничения этого отчёта
- Homelab не трогался: `check_env.sh`, `prepare_fs.sh`, `run_branch_bench.sh`, `check_env.sh --config b` и живые GPU-прогоны не запускались; выводы о них — по коду/докам/`gpu_status`, а не по живой машине.
- AWS не запускался; выводы по terraform/ansible — по коду и ревью коллег, не по `apply`.
- Числа плана не перемерялись; отчёт проверяет их согласованность с документами и наличие артефактов, а не воспроизводит.
- Рабочее дерево менялось во время проверки (00:46–00:52); правки bench не закоммичены. После коммита пункты P4/P5/P14 могут измениться — их нужно перепроверить на новом HEAD.

## Ревью кода PR #24 (`cdc-apply-speed`): CDC apply-путь, stage-счётчики, vacuum

> Источник: `docs/reviews/pr24-code.md`

- **Дата:** 2026-12-14.
- **Объект:** `drrtuy/duckdb-engine` PR #24, ветка `cdc-apply-speed` (cross-repo: head в `liqlos/duckdb-engine`), база `foundry`.
- **Снимок:** head `f32fc833b16a68610d5597e2d764bf7fb9ef9292` (`chore: release 2.0.1-3 for plugin API 10`), база `168611607ba6b6c45e68475c650345ea06917005`. 24 файла, +2261/−117, 8 коммитов.
- **Режим:** только чтение. PR не менялся, ветка не пушилась; `gh` использовался для чтения (`pr view`, `pr diff`, `pulls/24/commits`), затем ветка склонирована в отдельный каталог для контекста. Номера строк ниже — по файлам head-коммита (новая сторона диффа).
- **Что это:** ревью кода по скоупу «CDC apply-путь, работа с DuckDB API, многопоточность, ошибки binlog/DDL/транзакции, счётчики, тесты, стиль». Это не проверка производительности и не приёмка PR.

## 0. Коротко

PR несёт три разные вещи, и их надо оценивать по отдельности:

1. **ABI 10 и `stage_report`** — новое последнее поле `duckdb_engine_api_v1`, 48 счётчиков флаша/мержа в одном блоке, `VERSIONS` → `2.0.1-3`. Сделано аккуратно: поле добавлено в конец, плагин, собранный под API 10, но с `NULL`-указателем, грузится, размер передаётся вызывающим, память под структуру выделяет плагин.
2. **Всегда включённые изменения** — переделка оценки размера копии в vacuum (`dt_checkpointer`) и `shared_mutex` вокруг состояния нативного декодера. Это не эксперименты: они меняют поведение после апгрейда.
3. **Эксперименты merge-пути** за свитчами `duckdb_cdc_exp_*` (по умолчанию OFF) плюс вариант сборки DuckDB с другим `STANDARD_VECTOR_SIZE`.

**Главный вывод.** На пути по умолчанию (все `duckdb_cdc_exp_*` = OFF) я не нашёл ни падений, ни порчи данных; рефакторинг merge-пути сохраняет порядок и семантику операций (проверял по каждому изменённому месту). Риски сосредоточены в двух точках:

- **B2** — при `duckdb_cdc_exp_key_table_reuse=ON` ключевая таблица переиспользуется между мержами, а движок **не сериализует мержи**: `TakeMerge()`/`RequestMerge()` — `thread_local` (`runtime/delta_appender.cc:723-727`), глобального лока мержа нет. Два потока, которым плагин выдал мерж, могут одновременно вести один и тот же набор ключей одной таблицы: `DELETE FROM cdc_keys_*`, дозапись ключей и `DELETE ... WHERE EXISTS` идут без лока, поэтому часть строк переживёт удаление и будет вставлена повторно. Это единственное место в PR, где включённый эксперимент может испортить данные; на дефолте недостижимо.
- **E2–E4** — vacuum-оценка переписана и включена всегда. Логика оценки корректна и покрыта тестом на чистых функциях, но (а) `PickTable()` теперь отдаёт `error` и в раунде, где компактить нечего, а `CompactOnce()` превращает это в `failed`-рапорт в плагин (**E2**), (б) порог `vacuum_max_table_rows` сравнивается с живыми строками вместо stored, и убран fallback `wal_bytes_` — это изменение поведения без release-note и без MTR (**E3**), (в) для VARCHAR/BLOB ширина по-прежнему считается как 64 байта, и в случае «в блоках ничего нет» оценка = `live * 64`, то есть копия широкой таблицы может не влезть, а free-space gate её пропустит (**E4**). Тест это поведение фиксирует как ожидаемое (`CheckDeclaredWidthIsAGuess`).

**Счётчики.** Все 48 полей структуры заполняются, порядок совпадает с объявлением (проверил скриптом, см. Приложение A), единицы везде микросекунды, переполнения нет (`uint64` мкс ≈ 584 тыс. лет; `uses` — `uint32` при лимите ≤ 100000). Проблемы не в переполнении, а в семантике:

- в накопительные суммы попадает работа неудавшегося флаша (**B4**), и gauge-поля после неудачи описывают флаш, который не применился (**D5**);
- `stage_rows_by_generation` не чистится ни `Clear`, ни `ClearAll` — утечка на процесс и завышенный `flush_stage_rows` при повторном мерже (**B3**);
- заявленная в шапке согласованность снимка при `memory_order_relaxed` не достигается (**D6**);
- `merge_parallel_tables` пишется через `store()` и остаётся «замороженным» до следующего параллельного раунда, `chunk_rows_runs` считает не чанки, а таблицы (**D3**, **D4**).

В этом репозитории числовых `Duckdb_cdc_*` статус-переменных нет: единственная — `Duckdb_cdc_stage_experiments` (`ha_duckdb.cc:1991`), строковый дамп свитчей. Числа публикует плагин из `stage_report`, поэтому ниже проверяется именно контракт структуры и то, как движок её наполняет.

**Тесты.** В PR один новый бинарь — `runtime/dt_checkpointer_test.cc` (391 строка, чистые функции `EstimateCopy`/`DecideVacuumCandidate`/`DecideVacuumAffordable`/`VacuumSkipName`) плюс четыре проверки ABI в `common/plugin_api_test.cc`. На сам apply-путь (спул, stage-таблицы, ключевая таблица, сортировка ключей, дедуп, batch-DROP, повтор после сбоя) тестов нет вовсе. Новый бинарь не запускается в CI, хотя компилируется и проходит локально одной командой (проверил, **F2**).

**Блокеров на merge по коду я не вижу.** До релиза нужно закрыть E3 (release-note на изменение поведения vacuum) и A5 (документация: `architecture.md` всё ещё говорит «current release 2.0.1-2, ABI 9», а `CLAUDE.md` — «RPM release 2»). B2 — до того, как `cdc_exp_key_table_reuse` кому-либо включат.

## 1. Как проверялось

| Проверка | Способ | Результат |
|---|---|---|
| Объём и состав | `gh pr view 24 --json files`, `gh pr diff 24` (3145 строк), `pulls/24/commits` | 24 файла, +2261/−117, 8 коммитов; ядро — `delta_appender.cc` (692+/60−), `dt_checkpointer.cc/h` (190+/30− и 261+), `duckdb_context.h` (147+/4−) |
| Полнота `stage_report` | скрипт: поля структуры из `duckdb_plugin_api.h` vs присваивания в `FillStageReport` | 48 / 48, порядок идентичен, пропусков и лишних нет |
| Тест vacuum | `c++ -std=c++17 runtime/dt_checkpointer_test.cc && ./a.out` локально | компилируется standalone (в заголовке только STL), «all checks passed» |
| Исходники для контекста | `git clone --branch cdc-apply-speed git@github.com:liqlos/duckdb-engine` (cross-repo head) | чтение целых файлов, а не только хунков; поиск вызовов/мёртвого кода grep-ом |
| Мёртвый код | grep по всему дереву: `ObserveVacuum`, `VacuumStats`, `KeyCount`, `Impl::connection`, `merge_parallel` | часть объявленного не вызывается ниоткуда (E1, G2) |
| Документация | сверка утверждений `CLAUDE.md:57` и `docs/disabled-tests-plan.md:5` с деревом | 104 `*.test`, 24 в `disabled.def`, ровно 3 включённых с `have_debug.inc` (`create_table_column_timestamp`, `create_table_constraint`, `cross_engine_scan_error`), `duckdb_kill`/закомментированный `create_table_column` — как написано: **верно** |
| `STANDARD_VECTOR_SIZE` | `curl` DuckDB upstream `CMakeLists.txt` | опция существует (`set(STANDARD_VECTOR_SIZE ... CACHE STRING)`, добавляется в `CMAKE_CXX_FLAGS`) — передача `-DSTANDARD_VECTOR_SIZE` во ExternalProject корректна |

**Не проверялось:** сборка плагина (нет MariaDB SDK/тулчейна, а сборка DuckDB — часы), MTR, живые прогоны, гонки под нагрузкой. Всё, что ниже помечено как гонка (B2, C3) или как риск переполнения диска (E4), — вывод из чтения кода, а не воспроизведение; в §3 для таких пунктов сказано, как это проверить.

## 2. Сводная таблица

Severity: **medium** (стоит закрыть до релиза или до включения свитча), **low** (не блокирует), **info** (замечание/подтверждение). High/critical в этом PR по коду не нашлось — на дефолтной конфигурации путь остаётся прежним.

| ID | Sev | Где | Что не так |
|---|---|---|---|
| **B2** | medium | `runtime/delta_appender.cc:1173-1240, 1387-1413, 1505-1551` | переиспользуемая ключевая таблица не защищена от параллельного мержа той же таблицы: имя — только из (schema, table), лок держит лишь map, а не таблицу |
| **E4** | medium | `runtime/dt_checkpointer.cc:471-511, 563-570`; `runtime/dt_checkpointer.h:189-210` | VARCHAR/BLOB оцениваются в 64 байта; при «в блоках ничего нет» оценка = `live*64`, gate ×2 не спасает — копия широкой таблицы может залить диск |
| **B4** | medium | `runtime/delta_appender.cc:1840-1853` | накопительные счётчики мержа и gauge-поля обновляются и для неудавшегося флаша; повтор увеличивает `flush_keys_total` |
| **E2** | medium | `runtime/dt_checkpointer.cc:700, 1075` | `PickTable()` отдаёт `error`, когда компактить нечего, а `CompactOnce()` шлёт `failed` в `compaction_report` — плагин увидит «ошибку компакции» в обычном раунде |
| **E3** | medium | `runtime/dt_checkpointer.h:229-246, 2004-2018`; `runtime/dt_checkpointer.cc:514-572` | всегда включённое изменение поведения: `vacuum_max_table_rows` теперь про живые строки, fallback `wal_bytes_` удалён, ошибка измерения стала отказом |
| **E1** | medium | `runtime/dt_checkpointer.cc:421-470, 607-608, 699`; `runtime/dt_checkpointer.h:288-330` | `ObserveVacuum()` не вызывается ниоткуда: вся новая статистика vacuum считается (и держит `mutex_` + map на каждую таблицу раунда) и не публикуется |
| **F1** | medium | весь PR | нет ни одного теста на apply-путь: stage-счётчики, reuse ключевой таблицы, сортировка ключей, дедуп, batch-DROP, повтор после сбоя |
| **F2** | medium | `.github/workflows/build-foundry.yml:21-34`; `runtime/CMakeLists.txt:43-47` | новый `dt_checkpointer_test` не запускается в CI (и никем не запускается под `-DDUCKDB_UNIT_TESTS=ON`), хотя компилируется standalone |
| **B1** | low | `runtime/delta_appender.cc:1362, 1375-1386` | проверка «в батче смешались две кодировки ключа» стоит после `plan.rows= std::move(rows)` и итерирует уже пустой вектор — недостижима |
| **B3** | low | `runtime/duckdb_context.h:117-139`; `runtime/delta_appender.cc:1945-1986` | `stage_rows_by_generation` не чистится `Clear`/`ClearAll`: запись на каждую брошенную генерацию, память не возвращается |
| **D6** | low | `runtime/duckdb_context.h:44-49`; `duckdb_plugin_api.cc:182-233` | шапка обещает согласованный снимок счётчиков, а чтения `memory_order_relaxed` без seqlock этого не дают |
| **D1** | info | `runtime/duckdb_context.h:61-143`; `duckdb_plugin_api.cc:182-233` | единицы (мкс), диапазоны и переполнение — **в порядке**; числовых `Duckdb_cdc_*` в репозитории нет, только `Duckdb_cdc_stage_experiments` |
| **C3** | low | `runtime/dt_experiments.cc:8-16`; `runtime/dt_native_stage.cc:373-385, 640-650`; `runtime/delta_appender.cc:1274-1286` | свитчи читаются из рабочих потоков без синхронизации, а `SET GLOBAL` может их писать; часть свитчей меняет представление строк внутри одного батча |
| **B5** | low | `runtime/delta_appender.cc:925-946` | при раннем `return` для уже зарегистрированной stage-таблицы дельта строк не списывается и достанется следующей регистрации (другая таблица/генерация) |
| **B6** | low | `runtime/delta_appender.cc:854-880` | batch-DROP считает `stage_clear_batch_*` до выполнения и меняет семантику отказа с «по таблице» на «всё или ничего» |
| **B7** | low | `runtime/delta_appender.cc:1485-1503, 1857-1864` | `StatementRows()` может бросить на NULL-счётчике, а в `ApplyRows`/`MergeStage`/`CdcStage::Merge` нет `try/catch` — исключение уйдёт в `commit()` MariaDB |
| **A5** | low | `docs/architecture.md:64-66`; `CLAUDE.md:131-134` | документация противоречит себе после бампа: «current release 2.0.1-2, ABI 9» рядом с «ветка поднимает до 10»; «RPM release 2» при `VERSIONS 2.0.1-3` (release выводится из последней цифры, будет 3) |
| **A1** | low | `duckdb_plugin_api.h:60-70`; `duckdb_plugin_api.cc:235-242` | у `duckdb_cdc_stage_report` нет ни версии, ни `struct_size` внутри, а копирование позиционное — «только добавлять в конец» нигде не записано |
| **A2** | low | `duckdb_plugin_api.h:61-70` | «все поля монотонны, кроме двух gauge последнего мержа» — gauge-полей пять (и шестое пишется через `store()`) |
| **A3** | low | `runtime/delta_appender.cc:1495-1503, 1513-1514` | `rows_deleted_unknown` — «мержи без счётчика DELETE», а считается по statements и растёт также на **ошибочном** DELETE |
| **D2** | low | `runtime/duckdb_context.h:268-279` | `last_flush_only_us` обновляется только когда было что флашить: «последний вызов» на деле «последний непустой» |
| **D3** | low | `runtime/delta_appender.cc:1835` | `merge_parallel_tables` — `store()`, то есть gauge, но описан как сумма; после последовательного флаша не сбрасывается |
| **D4** | low | `runtime/dt_native_stage.cc:373-385, 640-650` | `chunk_rows_runs` считает stage-таблицы, а не чанки; `int_key_runs`/`key_arena_runs` — тоже таблицы, хотя имена говорят «runs» |
| **D5** | low | `runtime/delta_appender.cc:1845-1852` | gauge `flush_keys`/`flush_stage_rows` заполняются и после неудачи, то есть описывают флаш, который не применился |
| **E5** | low | `runtime/dt_checkpointer.cc:471-472` vs `:516` | `DeclaredRowWidth()` открывает **второе** соединение на каждого кандидата, хотя у `TableBytes()` уже есть своё |
| **E6** | info | `runtime/dt_checkpointer.cc:542` | проверка `blocks.IsNull()` недостижима (`count(DISTINCT ...)` не бывает NULL); текст ошибки про block size покрывает два разных случая |
| **C1** | low | `runtime/delta_appender.cc:1606-1623, 1789-1837` | параллельный мерж скомпилирован только под `DUCKDB_CDC_TEST_HOOKS` и по собственному комментарию в 3,6 раза медленнее — 60 строк мёртвого кода в прод-сборке |
| **C4** | info | `runtime/duckdb_context.h:22, 146-155` | `getrusage(RUSAGE_THREAD)` + `<sys/resource.h>` — только Linux; CI и пакеты Linux-only, но dev-сборка на macOS сломается |
| **G1** | low | `ha_duckdb.cc:1793-1862` | 8 почти одинаковых сеттеров + три пустые строки подряд (`:1863-1865`) |
| **G2** | low | `runtime/dt_stage_rows.h:29`; `runtime/dt_native_stage.cc:103` | мёртвые `KeyCount()` и `NativeBatch::Impl::connection` |
| **G3** | low | `runtime/delta_appender.cc:1770-1788` | вывод отвергнутого эксперимента (3,6× медленнее) оставлен в коде над веткой, которая компилируется только в тестовой сборке |
| **G4** | low | `runtime/delta_appender.cc:942` | магическая база `(worker+1) << 40` — неявно ограничивает и число воркеров, и число строк на воркера |
| **G6** | low | `tools/build-duckdb-variant.sh:63-68` | безусловный `ccache`, `-fpermissive` поверх пользовательских флагов, нет валидации `--vector-size`/`--name`; скрипт нигде не упомянут |
| **G5** | info | изменённые `*.cc`/`*.h` | `TODO`/`FIXME`/`XXX`/`HACK` и отладочного вывода нет (grep) |
| **B9** | low | `runtime/delta_appender.cc:1628-1673` | тело `ApplyMaterialized` сдвинуто на 4 пробела, как будто осталось внутри удалённого `if` |
| **F3** | low | `runtime/dt_checkpointer_test.cc` | не покрыты `TableBytes` (SQL, NULL/пустые блоки), `DeclaredRowWidth` (типы), `PickTable` (порядок кандидатов, space gate) |
| **G7** | info | `common/plugin_api_test.cc:14`; `common/plugin_api_fake_engine.cc:100-104` | `memset` без `<cstring>` (работает только через `<string.h>` из публичного заголовка) |
| **A4** | info | `duckdb_plugin_api.cc:182-242`; `common/plugin_api_test.cc:45-54` | заполнение всех 48 полей и совместимость с `NULL`-указателем — **корректны**, проверено |
| **B8** | info | `runtime/dt_native_stage.cc:468-503` | логика dedup-перезаписи строки — **корректна** (индекс чанка, deque для ключей, перенос `#mdb_row_no`) |
| **C2** | info | `runtime/dt_native_stage.cc:102-110, 268-272, 591-594` | `shared_mutex` вокруг meta/plans/checksum — **корректная** правка, рекурсивных захватов нет |
| **E7** | info | `runtime/dt_checkpointer.h:189-260` | математика `EstimateCopy` (аффинный worst case, границы, разложение на persisted_live/dead_rows) — **верна** |

## 3. Детали

### 3.1. API 10 и `stage_report`

**A4 — заполнение структуры (проверено, не баг).** Скрипт сравнил поля `struct duckdb_cdc_stage_report` (`duckdb_plugin_api.h:71-121`) с присваиваниями в `FillStageReport()` (`duckdb_plugin_api.cc:182-233`): 48 из 48, порядок идентичен. `StageReport()` (`duckdb_plugin_api.cc:235-242`) копирует `min(size, sizeof(full))` из локальной обнулённой структуры, поэтому «старый плагин с меньшим size» и «новый плагин с большим size» оба безопасны; плагин обязан обнулить блок до вызова — это записано в шапке (`duckdb_plugin_api.h:152-157`). `duckdb_engine_api_get()` (`:169-180`) по-прежнему требует `struct_size >= sizeof(*api)`, а тест явно проверяет, что `stage_report == NULL` **не** мешает загрузке (`common/plugin_api_test.cc:45-50`) — это соответствует обещанию «поле в конце, поэтому старый движок/плагин не ломается».

**A1 (low) — append-only контракт структуры нигде не зафиксирован.** `duckdb_cdc_stage_report` копируется позиционно (`memcpy` по смещениям), но внутри нет ни версии, ни размера, и в комментарии (`duckdb_plugin_api.h:60-70`) не сказано, что поля можно только дописывать в конец. Правило «в конец» соблюдено для `stage_report` в `duckdb_engine_api_v1` и даже вынесено в комментарий (`:152-157`), а для самой структуры отчёта — нет: если API 11 вставит поле в середину, обе стороны прочитают мусор без единой ошибки, `size` не поможет. *Фикс:* строка-контракт в комментарии + `static_assert(sizeof(duckdb_cdc_stage_report) == 48 * 8)` или константа `DUCKDB_CDC_STAGE_REPORT_BYTES`, которую обе стороны проверяют.

**A2 (low) — шапка неверно описывает gauge-поля.** `duckdb_plugin_api.h:61-70`: «Every field is monotone except the two gauges of the last merge». На деле gauge-полей пять: `last_flush_only_us`, `last_merge_us`, `last_merge_cpu_us`, `flush_keys`, `flush_stage_rows`, плюс `merge_parallel_tables` пишется через `store()` (`runtime/delta_appender.cc:1835`) и ведёт себя как gauge. *Фикс:* перечислить gauge-поля по именам — по этому тексту плагин решает, что считать дельтой, а что абсолютным значением.

**A3 (low) — `rows_deleted_unknown` считает не то, что написано.** Объявлено «merges whose DELETE reported no row count» (`duckdb_plugin_api.h:80`), а `AccountStatementRows()` (`runtime/delta_appender.cc:1495-1503`) вызывается на каждый DELETE и увеличивает счётчик также когда DELETE **завершился ошибкой** (`StatementRows()` возвращает −1 при `HasError()`), то есть «unknown» и «failed» смешаны. *Фикс:* либо считать по мержам (один инкремент, если хотя бы один DELETE не дал счётчик), либо переименовать в `delete_counts_missing` и добавить отдельный `delete_errors`.

**A5 (low) — документация противоречит себе.** `docs/architecture.md:64-66` в одном абзаце: «The current release is 2.0.1-2, with ABI 9» и «The cdc-apply-speed branch raises the ABI to 10 … so it needs a new release version before it ships», хотя `VERSIONS` уже `2.0.1-3` (`CLAUDE.md:131`). `CLAUDE.md:134` сохраняет «RPM release 2», но `cmake/duckdb-release.cmake` выводит release из последней цифры версии (`STRING(REGEX MATCH [0-9]+$ ...)`), то есть у `2.0.1-3` будет release **3**. *Фикс:* переписать два предложения после бампа (и решить, что релиз — `2.0.1-3` с release 3).

### 3.2. CDC apply-путь (`runtime/delta_appender.cc`)

**B2 (medium) — переиспользуемая ключевая таблица не сериализована между мержами.**

*Что не так.* При `duckdb_cdc_exp_key_table_reuse=ON` таблица ключей одной целевой таблицы живёт между флашами. Полный цикл одного мержа — это четыре раздельных обращения к ней: `DELETE FROM cdc_stage.main.cdc_keys_<hash>` перед дозаписью (`:1406`), `Appender` с ключами удаляемых строк (`:1432-1480`), `DELETE FROM <target> ... WHERE EXISTS (SELECT 1 FROM cdc_keys_... )` (`:1510-1511`) и `DELETE FROM cdc_stage.main.cdc_keys_...` после (`:1539`). Между ними лок `keys_table_mutex` **не держится** — он защищает только сам `std::map` (`:1196-1209, 1212-1216, 1547-1550`). Имя таблицы выводится только из `(schema, table)` (`KeysTableName`, `:1041-1049`), а ключ кэша включает ещё `pk_list` и `DESCRIBE`-форму (`:1195`), поэтому создание/пересоздание (`:1217` `DROP TABLE IF EXISTS`, `:1226` `CREATE TABLE`) идёт по общему физическому имени без лока.

*Доказательство.* Сериализации мержей в движке нет: `CdcStage::RequestMerge()`/`TakeMerge()` работают с `thread_local` (`:723-727`), `MergeStage()` не берёт глобального лока на время работы (только `stage_mutex` на сбор `targets`, `:1679-1693` и на регистрацию материализованных строк, `:1730-1737`), а `CdcStage::Merge()` (`:1857-1864`) — просто вызов `MergeStage` с логированием. При этом `DuckdbThdContext::flush_appenders()` (`runtime/duckdb_context.h:268-299`) вызывается из семи мест `ha_duckdb.cc` (109, 146, 510, 913, 1152, 1210, 1378), то есть на любом коммите плагина; мерж выполняет тот поток, у которого в `thread_local` стоит заявка. Если плагин когда-нибудь будет коммитить с двух потоков (или переиспользует соединение в двух коммиттерах), два мержа одной таблицы начнут делить один набор ключей: поток A удалит ключи потока B до `DELETE ... EXISTS`, часть строк B переживёт удаление и будет вставлена повторно (дубликаты PK/строк), а поток B может `DROP`-нуть таблицу, которую A ещё читает. Ровно об этом предупреждает и собственный комментарий PR в `dt_native_stage.cc:102-109`: «the invariant is not written down anywhere in the plugin», — но защиту получает только нативный декодер, а не ключевая таблица.

*Фикс (любой из трёх).* (1) `std::mutex merge_mutex` на весь `MergeStage` — самый дешёвый и честный вариант, последовательный мерж всё равно быстрее параллельного (это измерено в самом PR, `:1770-1774`); (2) включить идентификатор генерации/флаша в имя ключевой таблицы (`cdc_keys_<hash>_<generation>`) и держать кэш в расчёте на одну живую таблицу; (3) перенести ключевую таблицу в stage-путь с `std::shared_ptr`-владением и держать лок на всё время `PrepareRows` → `ApplyRows`.

*Как проверить.* Плагином с двумя коммиттерами или тестовым хуком, который вызывает `StageRequestMerge` из двух потоков на одну таблицу, под `-DDUCKDB_CDC_TEST_HOOKS` и с `cdc_exp_key_table_reuse=ON`; ожидаемо — либо дубликаты ключей в target, либо `write-write conflict` от DuckDB.

**B1 (low) — проверка смешанных кодировок ключа недостижима.**

*Что не так.* `PrepareRows()` берёт `rows` (список `StageRows` одной таблицы), в `:1362` делает `plan.rows= std::move(rows)` и только в `:1375-1386` проверяет, что у всех стадий одинаковый `int_encoded`:

```
1362:  plan.rows= std::move(rows);
...
1375:  int encoding= -1;
1376:  for (const auto &stage : rows)      // rows уже пуст после move
1377:  {
1378:    const int current= stage->int_encoded ? 1 : 0;
...
1383:      error= "key encoding changed inside a batch";
```

*Доказательство.* `std::vector` после `std::move` валиден, но пуст; цикл не выполняется ни разу, `encoding` остаётся −1, ошибка не выдаётся никогда. При этом на этой проверке держится обещание из `ha_duckdb.cc:414-420`: «The key of a stage table is encoded with the setting the table was written under, and the merge refuses a batch that carries two encodings» — то есть комментарий к `cdc_exp_int_key` описывает защиту, которой нет. Сейчас смешать кодировки в одной таблице, насколько я вижу, нельзя (`single_int` выводится из плана таблицы, а смена PK-набора ловится `SamePlan()` в `Inject`), поэтому это «спящая» защита, а не активный баг; но она станет настоящей, как только кодировка станет настраиваемой на батч.

*Фикс.* Перенести блок проверки выше `std::move` (или итерировать `plan.rows`). Одна строка.

**B5 (low) — атрибуция stage-строк по воркеру теряет дельту при раннем `return`.** `CdcStage::Register()` (`:925-946`) сначала ищет `stage_table` в уже зарегистрированных и делает `return` (`:933-934`), и только потом списывает дельту: `staged= stage_row - base - stage_rows_reported` (`:943`). `stage_rows_reported` — `thread_local` (`:722`), `stage_row` двигает `NextRow()` (`:905`) на каждый `Append` (`:143, 225`). Сценарий: `flush_all()` упал на середине и не очистил `m_append_infos` (`:649-666`), плагин повторяет коммит — тот же `(schema, table, generation, worker)` даёт то же имя stage-таблицы (`CdcStage::TableName` в `Initialize`, `:1172-1174`), `CREATE TABLE IF NOT EXISTS` дописывает строки в неё же, `Register()` выходит по раннему `return`, дельта остаётся «в долгу» и достанется следующей регистрации (другая таблица или другая генерация), а если поток больше не зарегистрирует ничего — пропадёт. *Фикс:* списывать дельту до проверки на дубликат (или считать `stage_rows` прямо в `NextRow()` — там же, где инкремент, это одна атомарная операция на строку).

**B3 (low) — `stage_rows_by_generation` не очищается.** `TakeStageRows(first, last)` (`runtime/duckdb_context.h:130-140`) — единственное место, где `std::map` уменьшается. `CdcStage::Clear()` (`delta_appender.cc:1873-1943`) снимает `stage_targets` и дропает таблицы, но запись в `stage_rows_by_generation` оставляет; `CdcStage::ClearAll()` (`:1945-1986`) чистит `stage_targets`, `keys_table_cache`, `retention`, но не карту строк (проверено grep-ом: имя встречается только в `duckdb_context.h` и в `TakeStageRows`). Последствия: (а) запись на каждую брошенную генерацию на всё время жизни процесса; (б) если позже мерж запросят на диапазон, включающий брошенную генерацию, `flush_stage_rows` (`:1845`) покажет строки, которых в stage уже нет. *Фикс:* в `Clear()` и `ClearAll()` вычитать/удалять диапазон из `stage_rows_by_generation`.

**B4 (medium) — накопительные счётчики мержа включают неудавшуюся работу.** В `MergeStage()` блок `:1840-1853` выполняется **после** того, как `failed` уже известен:

```
1840:  if (failed && side) DropKeysTables(*side, plans);
1845:  cdc_stage_counters.flush_stage_rows.store(staged, ...);
1846:  uint64_t keys= 0;
1848:    keys+= plan.second.keys;                        // все планы, включая неприменённые
1852:    cdc_stage_counters.flush_keys_total.fetch_add(keys, ...);
1854:  return failed;
```

*Доказательство.* `plans` наполняется в `PrepareRows()` до применения (`:1716-1719`), а `ApplyRows`/`ApplyMaterialized` могут упасть на любой таблице — тогда часть таблиц применена, часть нет, но `flush_keys_total`, `flush_keys`, `merge_rows_targets`/`merge_table_targets` (инкременты в `:1760, 1765`) уже/всё равно посчитаны. Плюс `TakeStageRows()` (`:1696`) к этому моменту **уже стёр** записи, поэтому повторный мерж покажет `flush_stage_rows = 0`, хотя строки будут те же. Плагин публикует эти поля как свои `Duckdb_cdc_*`, и на стенде, где сбои apply — обычное дело, «сумма ключей всех мержей» окажется завышенной, а `flush_stage_rows` — заниженным. *Фикс:* считать и публиковать только при `!failed` (или по каждому реально применённому плану), а `TakeStageRows` вызывать после успеха либо возвращать значение обратно в карту при ошибке.

**B6 (low) — batch-DROP: счётчики до успеха и смена семантики отказа.** `DropStageTables()` (`:854-880`): при `CdcExpStageClearBatch()` и `names.size() > 1` инкременты `stage_clear_batch_runs`/`_tables` (`:864-865`) идут до `BEGIN; DROP ...; COMMIT;` (`:866-873`), поэтому упавшая транзакция всё равно засчитывается как «удалено одним statement-ом». Кроме того прежний цикл (`:874-887`) дропал таблицы по одной и продолжал после первой ошибки, а batch-вариант — «всё или ничего»: одна кривая таблица теперь не даёт удалить остальные (утечка stage-таблиц в `cdc_stage`). *Фикс:* инкрементить после успеха и при ошибке откатываться на per-table цикл.

**B7 (low) — `StatementRows()` может бросить, `try/catch` вокруг мержа нет.** `:1488` `chunk->GetValue(0, 0).GetValue<int64_t>()` на NULL-значении бросит `duckdb::Exception`; `AccountStatementRows()` вызывается из `ApplyRows` (`:1513-1514`) и `ApplyMaterialized` (`:1670-1672`), у которых нет `catch`, у `MergeStage` тоже, у `CdcStage::Merge` (`:1857-1864`) — только логирование. Исключение уйдёт в `DuckdbThdContext::commit()` (`runtime/duckdb_context.h:268-299`) и дальше в коммит MariaDB. На практике DELETE/INSERT всегда возвращают счётчик, поэтому это латентная дыра, но дешёвая в закрытии: `if (value.IsNull()) return -1;` плюс `try/catch` в `Merge` по образцу `NativeInject` (`duckdb_plugin_api.cc:329-342`).

**B8 (info) — dedup-перезапись строки проверена, ошибок нет.** `Sink::Emit()` в режиме `cdc_exp_dedup_batch` (`runtime/dt_native_stage.cc:468-503`) хранит в `seen` пару `(индекс чанка, строка)`, где индекс — `out->chunks.size()` на момент записи, то есть ровно будущий индекс после `Flush()`; `key_store` — `std::deque<std::string>`, поэтому `string_view` в `seen` не инвалидируются при росте; повторная запись делает `WriteRow(..., overwrite=true)` и переносит `#mdb_row_no` более поздней строки (`:538-541`), так что выбор победителя в мерже (`ORDER BY batch_no DESC, row_no DESC`) сохраняется. Проверял оба направления — delete поверх insert и insert поверх delete — оба корректны.

**B9 (low) — форматирование `ApplyMaterialized`.** `:1628-1673`: тело функции сдвинуто на 4 пробела (как будто осталось внутри удалённого `if`). На поведение не влияет, но при следующем рефакторинге легко принять за вложенный блок.

### 3.3. Многопоточность

**C2 (info) — `shared_mutex` в нативном декодере: правка корректна.** `NativeBatch::Impl::mutex` (`runtime/dt_native_stage.cc:102-110`) закрывает `meta`, `plans`, `checksum`; `Prepare()` берёт `unique_lock` (`:268-272`), `Inject()` и `Known()` — `shared_lock` (`:592-594`, `:232`), `Describe()/Forget()` — `unique_lock` (`:236-241`). Рекурсивных захватов нет: `Known()`/`Describe()` не вызываются изнутри `Inject()`; `s.checksum` читается один раз под shared-lock. Плагин, который джойнит inject-воркеры перед `Prepare()`, от этого становится быстрее, а не медленнее; если дисциплина нарушится, будет корректная блокировка, а не гонка.

**C3 (low) — свитчи читаются из потоков без синхронизации.** `runtime/dt_experiments.cc:8-16` — обычные `my_bool`/`ulonglong`, а читаются они в `Sink::NewChunk()`/`Emit()` (`:373-385, 640-650`), `PrepareRows()` (`delta_appender.cc:1274-1286, 1318, 1387`) и в нативном мерже. Все они меняются `SET GLOBAL` (`ha_duckdb.cc:1793-1862`), причём `PLUGIN_VAR_READONLY` стоит только у `cdc_exp_int_key`, и именно там комментарий объясняет, почему менять на ходу нельзя. По той же логике `key_arena`/`dedup_batch`/`chunk_rows` меняют представление строк **внутри одного батча** (разные `Sink` одного батча получат разные настройки), а чтение неатомарного `my_bool` — формально UB/TSAN. *Фикс:* `PLUGIN_VAR_READONLY` для `key_arena`/`dedup_batch`/`chunk_rows` (как у `int_key`), либо снимать снимок настроек в начале батча и передавать его в `Sink`/`PrepareRows` явно.

**C1 (low) — параллельный мерж: мёртвый код в прод-сборке.** `MergeWorkers()` (`:1606-1623`) в обычной сборке возвращает 1, а весь параллельный блок — под `#ifdef DUCKDB_CDC_TEST_HOOKS` (`:1789-1837`). Собственный комментарий (`:1770-1774`) сообщает, что четыре соединения дали 191,6 мс против 53,1 мс, то есть эксперимент отвергнут. 60 строк, две лишние `CreateConnection()` на воркера и обработка ошибок через `bad`/`first_error` остаются в дереве без теста. Плюс запись с нескольких соединений в одну базу DuckDB не обрабатывает `write-write conflict`: конфликт придёт как `HasError` и уронит весь флаш. *Фикс:* либо вынести в отдельный тестовый TU, либо удалить, оставив вывод в сообщении коммита.

**C4 (info) — Linux-only CPU-время.** `runtime/duckdb_context.h:22` безусловно включает `<sys/resource.h>`, `ThreadCpuUs()` (`:146-155`) использует `getrusage(RUSAGE_THREAD)`. На macOS `RUSAGE_THREAD` нет — сломается dev-сборка. CI (`ubuntu-24.04`, `almalinux:10`) и пакеты Linux-only, так что это info; если macOS нужен, `#ifdef __linux__` и возврат 0.

### 3.4. Счётчики (`duckdb_cdc_stage_report`)

**D1 (info) — диапазоны и единицы.** 48 `uint64` в микросекундах/штуках; переполнение невозможно (`uint64` мкс ≈ 5,8·10^5 лет), `KeyCacheEntry::uses` — `uint32` при лимите ≤ 100000 (`ha_duckdb.cc:1860-1862`), `stage_keys_counter` — `std::atomic<uint64_t>` (`delta_appender.cc:959`). Все накопительные поля — `fetch_add`, все gauge — `store`. В репозитории числовых `Duckdb_cdc_*` нет: есть только `Duckdb_cdc_stage_experiments` (`ha_duckdb.cc:1968-1991`), который печатает свитчи и `min(chunk_rows, STANDARD_VECTOR_SIZE)`; числа публикует плагин.

**D6 (low) — «согласованный снимок» не обеспечен.** `runtime/duckdb_context.h:44-49`: «Every field is written by whichever thread did the work and read through the plugin status lock with a single call, so a reader never pairs a figure from before a flush with one from after it». `FillStageReport()` (`duckdb_plugin_api.cc:182-233`) читает все 48 полей с `memory_order_relaxed`, лок плагина с писателями движка не связан, поэтому статус-чтение может увидеть `flush_only_us` уже после флаша, а `merge_us` — ещё до мержа того же коммита (таймеры ставятся в разные моменты, `duckdb_context.h:277-278` и `:288-292`). На числа это влияет в пределах одного коммита, на диагностику — заметно, когда по `flush_only_us + merge_us` сверяют COMMIT. *Фикс:* либо ослабить формулировку, либо добавить поколение (seqlock): `uint64_t epoch`, `fetch_add` в начале/конце мержа, плагин перечитывает блок, если epoch изменился.

**D2 (low) — `last_flush_only_us` — «последний непустой».** `flush_appenders()` (`duckdb_context.h:268-279`) обновляет gauge только внутри `if (m_appenders && !m_appenders->is_empty())`. Коммит без appender-ов gauge не трогает, и `last_flush_only_us` может месяцами описывать старый флаш. Такое же поведение у `merge_*`-gauge. *Фикс:* либо документировать («последний непустой»), либо писать 0 в ветке «нечего флашить».

**D3 (low) — `merge_parallel_tables` — gauge, а не сумма.** `:1835` `merge_parallel_tables.store(items.size())`; после последовательного флаша не сбрасывается, поэтому в статусе висит число таблиц последнего параллельного раунда (а он бывает раз в жизни). Объявлено как «tables that went through that dispatch» (`duckdb_plugin_api.h:87`), что читается как сумма. *Фикс:* `fetch_add` (счётчик `merge_parallel_runs` уже есть), а для gauge — сбрасывать в 0 в последовательной ветке.

**D4 (low) — имена счётчиков расходятся со смыслом.** `chunk_rows_runs` (`dt_native_stage.cc:373-385`) инкрементится один раз на `Sink`, то есть на stage-таблицу, а называется «stage chunks that started from the configured row capacity»; `int_key_runs`/`key_arena_runs` (`:640-650`) тоже считают stage-таблицы. Комментарии в структуре (`duckdb_plugin_api.h:113-119`) это уточняют, но имена — нет. *Фикс:* `chunk_rows_tables`, `int_key_tables`, `key_arena_tables`.

### 3.5. Checkpoint / vacuum (`runtime/dt_checkpointer.*`)

**E1 (medium) — новая статистика vacuum не публикуется.** `ObserveVacuum()` (`dt_checkpointer.cc:421-425`) объявлен публичным (`dt_checkpointer.h:323`) и не вызывается ни из `ha_duckdb.cc`, ни из `duckdb_plugin_api.cc`, ни из плагина — проверено grep-ом по всему дереву (`ObserveVacuum`, `VacuumStats`, `vacuum_stats_` встречаются только в `dt_checkpointer.*`). При этом `CountSkip()` (`:427-452`) на **каждую** неподходящую таблицу раунда пишет `last_reason[table]= "..."` в `std::map<std::string, std::string>` и берёт `mutex_`, `PickTable()` чистит эту map в начале раунда (`:607-608`), `CountEstimate()` (`:454-469`) и `picked` (`:699`) тоже никем не читаются. На схеме с тысячами таблиц это тысячи вставок/копий строк и захватов мьютекса на каждый `vacuum_every`-коммит ради данных, которых никто не видит. *Фикс:* либо довести до `SHOW STATUS`/API (одно поле на причину + `last_reason` через отдельный вызов), либо выкинуть из PR — сейчас это половина коммита `6b1d5c3`, невидимая снаружи.

**E2 (medium) — `CompactOnce` шлёт `failed` в обычном раунде «компактить нечего».**

*Что не так.* `PickTable()` возвращает пустое имя и в случае «кандидатов нет», и в случае «были кандидаты, но размер не измерился»; во втором случае он кладёт причину в `error` (`:700` `if (name.empty()) error = first_error;`). `CompactOnce()` (`:1069-1076`) теперь вызывает `fail(error)` при непустом `error` даже когда `picked` истинно, а `fail()` дергает `compaction_report_` плагина с `failed=1` (`:1047-1051`).

*Доказательство.* `fail()` — это колбэк в плагин (`duckdb_plugin_api.cc:110-118` собирает `duckdb_compaction_report` с `failed`), то есть плагин зафиксирует ошибку компакции в раунде, где компакция просто не нашла, что копировать (например, единственная таблица не отдала `pragma_database_size()`). `NoteSwapFailure()` в `PickTable` (`:676`) ограничивает частоту backoff-ом, но первое срабатывание будет на каждом «плохом» столе. Раньше такие ошибки молча терялись — это была другая крайность, но теперь метрика ошибок компакции перестаёт означать «компакция упала». *Фикс:* вернуть из `PickTable()` исход (`Picked` / `NothingToDo` / `MeasurementFailed`) и `fail()` вызывать только для третьего, с `sql_print_warning` один раз на стол.

**E3 (medium) — всегда включённое изменение поведения без release-note.** Заголовок PR и его тело обещают «merge experiments … off by default; with every switch off the merge path behaves as before», но `TableBytes()`/`DeclaredRowWidth()` (`:471-572`), `EstimateCopy()`/`DecideVacuumCandidate()`/`DecideVacuumAffordable()` (`dt_checkpointer.h:189-260, 2004-2028`) и правки `PickTable()`/`CompactOnce()` (`:574-706, 1069-1076`) включены всегда. Что меняется для пользователя: (1) `duckdb_cdc_vacuum_max_table_rows` теперь сравнивается с живыми строками, а не с `duckdb_tables().estimated_size` — таблицы, которые раньше навсегда исключались порогом, снова попадают в компакцию (это и есть цель коммита, но это изменение политики); (2) при `persisted_rows = 0` оценка больше не `wal_bytes_`, а `live * declared_width`; (3) отсутствие `block_size`, `pragma_storage_info` или `duckdb_columns()` теперь **отказ** компакции, а не «возьмём wal_bytes_». Для апгрейда это три разных поведения сразу. *Фикс:* строка в release notes/`docs/`, MTR или хотя бы запись в `CLAUDE.md` о смене семантики порога; PR body стоит поправить.

**E4 (medium) — VARCHAR/BLOB по 64 байта: gate ×2 не покрывает широкие строки.** `DeclaredRowWidth()` (`:471-511`) суммирует «объявленные» ширины: для `VARCHAR%`/`BLOB%`/`VARINT%`/`BIT%` — 64, для остальных неизвестных — 256. В случае `CopyBasis::EmptyFile` (в блоках нет ни одной строки, `dt_checkpointer.h:194-205`) оценка целиком `live * max(64, width)`. Таблица с 7 млн живых строк и VARCHAR-ами по 4 КБ в этом режиме оценивается в 448 МБ при реальной копии 28 ГБ; `DecideVacuumAffordable()` требует свободных `2 * 448 МБ`, gate открывается, копия пишет 28 ГБ — на файловой системе, где лежит и сама база, и её WAL. Тест это поведение **фиксирует** как ожидаемое: `CheckDeclaredWidthIsAGuess` (`dt_checkpointer_test.cc:2302-2314`) прямо проверяет `estimate.bytes < 7e6 * 4000`. Старый код в этом случае брал `wal_bytes_`, то есть был не лучше, — это не регрессия, но PR заявляет честную оценку, а дыра остаётся. *Фикс (дешёвый):* для переменных типов брать выборочную среднюю длину (`SELECT avg(octet_length(c)) FROM t USING SAMPLE 10000 ROWS` по каждой колонке) или, если `persisted_rows = 0` и в таблице есть VARCHAR/BLOB, требовать запас не ×2, а ×4–×8 по числу таких колонок; ещё проще — запрещать компакцию таблицы без блоков, если оценка по фиксированным ширинам заметно меньше `free/2`. Как минимум — вынести риск в release-note.

**E5 (low) — лишнее соединение на кандидата.** `DeclaredRowWidth()` (`:471-472`) зовёт `DuckdbManager::CreateConnection()` для каждого кандидата, а `TableBytes()` (`:516`) уже создал своё. `PickTable()` вызывает `TableBytes` только для отфильтрованных кандидатов, так что это не O(все таблицы), но два открытия соединения (с настройкой DuckDB) на кандидата в фоновом цикле vacuum. *Фикс:* передать `connection` аргументом.

**E6 (info) — `blocks.IsNull()` недостижим.** `:542`: первый подзапрос — `count(DISTINCT b)` (`:519`), он не бывает NULL; реально проверить можно только `block_size`. Текст ошибки «no block size» покрывает и «нет block_size», и «нет блоков» — при разборе логов это путает.

**E7 (info) — математика оценки корректна.** Проверил `EstimateCopy()` (`dt_checkpointer.h:192-216`): оценка аффинна по `new_live`, берётся максимум на концах отрезка `[new_live_min, new_live_max]`, границы корректно зажимаются при несогласованных счётчиках, `persisted_live + new_live == live_rows`, `persisted_live + dead_rows == persisted_rows` (при `persisted_rows >= 1`). `uint64_t`-вычитания безопасны, `std::ceil` к double — без переполнений на реальных объёмах. Тест покрывает 6 точек × 4 ширины, монотонность по трём осям, границы кандидатов и имена причин; я прогнал его локально — проходит.

### 3.6. Обработка ошибок: binlog, DDL, транзакции

- **Binlog-события.** `NativePrepare`/`NativeInject` (`duckdb_plugin_api.cc:310-342`) ловят `std::exception` и возвращают код/текст — исключения из `Build()`/`Packed()`/`Image()` через C-ABI не утекают. Отказ по «частичному образу» и «неизвестному типу события» реализован через `excluded`/`flags` и не роняет батч (`Prepare`, `:284-360`). Отдельно отмечу: `NativeInject` бросает при `row event without a prepared table` и при `table metadata changed inside a batch` — это верно, но означает, что частично застейдженные `Sink` уничтожаются, а `StageRows()`/`RegisterRows()` не вызываются (оба в конце функции, `:695-703`), то есть счётчик не расходится с реально зарегистрированными строками. Хорошо; жаль, что тот же приём не применён к `stage_rows_by_generation` (B3).
- **DDL.** Новых обработчиков DDL в PR нет; `CdcStage::RetainBreak()` (`:2012-2024`) по-прежнему ломает online-компакцию при DDL. Замечание: кэш ключевых таблиц (B2) при DDL не инвалидируется — если у таблицы меняется PK-проекция, `KeysCacheKey` меняется (в нём есть `pk_list` + `DESCRIBE`-форма, `:1195`), и старая запись стирается по имени (`:1212-1216`), но физическая таблица пересоздаётся (`:1217-1233`) в том числе под работающим мержем — это частный случай B2.
- **Транзакции.** Раскладка не изменилась: `DELETE FROM <target>` идёт на `connection` коммитящего потока (`:1510`), а работа с ключевой таблицей — на отдельном `side` (`:1518, 1539`, `side` из `DuckdbManager::CreateConnection()`, `:1705-1712`). Следствие прежнее: при откате транзакции плагина удаление и ключевая таблица уже применены/удалены, и корректность держится на том, что плагин переотправит батч и stage-строки сохранятся; новых поломок в этой схеме PR не вносит, но и не чинит. Единственное новое — batch-DROP в собственной транзакции (B6) и потенциальный выброс исключения (B7).

### 3.7. Тесты

**Что есть.** `runtime/dt_checkpointer_test.cc` (391 строка, новый): матрица `(persisted, deleted, inserted, live)` × 4 ширины, контрпример из ревью (10/8/5/7), bounded split, пустой файл, монотонность по трём осям, фильтр кандидатов, free-space gate, имена причин. Плюс 4 проверки в `common/plugin_api_test.cc:45-54`: `stage_report = NULL` не мешает `duckdb_engine_api_get`, `stage_report` со значением тоже, и плагин API 9 не цепляется к движку API 10 в обе стороны. Обе части я собрал и прогнал локально: тест vacuum проходит, standalone-компиляция работает без MariaDB-заголовков (в `dt_checkpointer.h` только STL).

**F1 (medium) — на apply-путь тестов нет.** Ни одного теста/сценария на: `PrepareRows` + `MergeStage` целиком, reuse ключевой таблицы (`AcquireKeysTable`, `ApplyRows` с `keys_reused`), сортировку ключей (`CdcExpSortKeys`), дедуп `Sink::Emit`, key arena, `int_key` и его защиту от смешивания (B1), batch-DROP (`DropStageTables`), `TakeStageRows`, и главное — **восстановление после сбоя**: упавший `ApplyRows` → `DropKeysTables` → повторный мерж; упавший `flush_all` → повторная регистрация (B5); `ClearAll` во время мержа. Это ровно те места, где PR меняет поток управления.

**F2 (medium) — новый тест не запускается в CI.** В `.github/workflows/build-foundry.yml:21-34` job `api-contract` собирает standalone только `common/plugin_api_test.cc` и `runtime/dt_stage_name_test.cc`; `dt_checkpointer_test` там нет. В CMake таргет появляется только под `-DDUCKDB_UNIT_TESTS=ON` (`runtime/CMakeLists.txt:43-47`, `build.sh:290-292`), и даже в этом режиме его никто не исполняет (ни `ctest`, ни скрипта). *Фикс:* две строки в job: `c++ -std=c++17 runtime/dt_checkpointer_test.cc -o ... && ...` — этого достаточно, тест намеренно не тянет ни DuckDB, ни MariaDB.

**F3 (low) — что не покрыто даже в новом тесте.** `TableBytes()` (сам SQL, `pragma_storage_info` с NULL/пустыми блоками, `block_size`), `DeclaredRowWidth()` (маппинг типов: `DECIMAL%`, `HUGEINT%`, `UUID%`, `INTERVAL`, `TIMESTAMP WITH TIME ZONE`, и fallback 256 для `STRUCT`/`LIST`/`MAP`), `PickTable()` (порядок `stable_sort` по `dead`, `space_warned_`, backoff `swap_failures_`). Это те места, где живут настоящие ошибки измерения, а не арифметика.

**F4 (info) — документация по тестам проверена.** `CLAUDE.md:57` и `docs/disabled-tests-plan.md:5`: 104 `*.test`, 24 в `disabled.def`, ровно 3 включённых с `have_debug.inc` (`create_table_column_timestamp`, `create_table_constraint`, `cross_engine_scan_error`), `duckdb_kill` (включает ещё `have_debug_sync.inc`) и закомментированный include в `create_table_column` — всё сходится с деревом. Единственное, чего не хватает: в PR body «MTR (79 pass, 3 debug-only skipped)» не складывается с 80 включёнными тестами, если «pass» — тесты, а не прогоны (в документации исторически считают прогоны, включая replication-комбинации). Стоит указать единицу измерения.

### 3.8. Стиль и поддерживаемость

- **G1 (low)** — `ha_duckdb.cc:1793-1866`: восемь почти идентичных `update_cdc_exp_*_cb` и три пустые строки подряд (`:1863-1865`). Ещё описание `cdc_exp_key_table_reuse_limit` (`:1861`: «the deleted rows of every flush stay in it until then, so 0 keeps them for the life of the process») не соответствует коду: таблица ключей очищается после каждого мержа (`runtime/delta_appender.cc:1539`), а не копится до пересоздания — DBA прочитает это как «растёт до лимита». Если MariaDB сохраняет значение без сеттера, достаточно `nullptr`; если нет — шаблон на тип. Сейчас это ~70 строк ради ничего.
- **G2 (low)** — мёртвый код: `StageRows::KeyCount()` (`runtime/dt_stage_rows.h:29`), `NativeBatch::Impl::connection` (`runtime/dt_native_stage.cc:103`), parallel-мерж в не-хук сборках (C1), `ObserveVacuum()`/`VacuumStats` (E1), недостижимая проверка кодировок (B1), `blocks.IsNull()` (E6).
- **G3 (low)** — `MergeStage()` держит «Serially, and measured to stay that way» (~10 строк вывода измерений) над веткой, альтернатива которой компилируется только в тестовой сборке. Такие выводы — место в commit message (там они и есть), а не в коде, который читают через год.
- **G4 (low)** — магические числа: `(uint64_t(stage_worker) + 1) << 40` (`delta_appender.cc:942`) — неявный контракт «до 2^24 воркеров, по 2^40 строк на воркера», нигде не названный константой; `64`/`256` в `DeclaredRowWidth` хотя бы описаны комментарием; `128` в `Sink::NewChunk` — прежний.
- **G5 (info)** — `TODO`/`FIXME`/`XXX`/`HACK` в изменённых C++ файлах нет (grep), отладочных `printf` нет; `sql_print_information` под `DUCKDB_CDC_TEST_HOOKS` — намеренные и закрыты `#ifdef`.
- **G6 (low)** — `tools/build-duckdb-variant.sh:63-68`: безусловный `-DCMAKE_CXX_COMPILER_LAUNCHER=ccache` (падение без ccache), `-DCMAKE_CXX_FLAGS=-fpermissive` затирает пользовательские `CXXFLAGS`, `--vector-size` не валидируется как число, `--name` без санитайза подставляется в путь, нет обработки `--`; сам скрипт не упомянут ни в `docs/`, ни в CI, а `.gitignore:9` добавляет `build-hooks/`, которое в PR ничто не создаёт. Вариант сборки, который никто не собирает, лучше либо подключить к CI-матрице, либо не тащить.
- **G7 (info)** — `memset` в `common/plugin_api_test.cc:14` и `common/plugin_api_fake_engine.cc:100-104` без `<cstring>`: работает только потому, что публичный заголовок включает `<string.h>`. В тесте `StageReport` не клампит `size` (в фикстуре — клампит), мелочь.

## 4. Что проверено и признано корректным

Чтобы не перечитывать заново:

1. **Все 48 полей `stage_report` заполняются, порядок совпадает** с объявлением структуры; `memcpy` ограничен `min(size, sizeof)`; `NULL`-указатель обрабатывается; тест фиксирует совместимость плагина API 9 с движком API 10 и наоборот (`common/plugin_api_test.cc:45-54`).
2. **Merge-путь с выключенными свитчами эквивалентен прежнему:** `PrepareRows()` в ветке без reuse создаёт `k_<n>` теми же двумя statement-ами (`:1415-1428`), `deletes` наполняется в том же месте (`:1345-1350`), `ApplyRows()` выдаёт те же DELETE/INSERT, `MergeStage()` собирает `items` в порядке `std::map` (как раньше цикл по `targets`) и вызывает `ApplyRows`/`ApplyMaterialized` в том же порядке. Различие только в таймерах, `Fetch()` результата DELETE (результат и так материализован: `duckdb_query` → `connection.Query`, `runtime/duckdb_query.cc:202-222`) и переставленной проверке ошибок DELETE/DROP (`:1513-1535`), которая сохраняет прежний приоритет сообщения.
3. **Dedup-перезапись строки** (B8) и **`shared_mutex` в нативном декодере** (C2) — ошибок не нашёл, разбор выше.
4. **Математика `EstimateCopy`** и её тест (E7) — корректны; границы, разложение и монотонность проверены и вручную, и тестом.
5. **Правки документации по тестам** (`CLAUDE.md:57`, `docs/disabled-tests-plan.md:5`: числа 104/24/3) — соответствуют дереву; удаление ссылок на несуществующий design-документ — правильно, но в `docs/architecture.md:64-66` осталось противоречие (A5).
6. **`STANDARD_VECTOR_SIZE`-вариант** передаётся и в ExternalProject DuckDB (`cmake/duckdb.cmake:211-214`), и в компиляцию плагина (`CMakeLists.txt:92-95`) — расхождения ABI между плагином и libduckdb в этой схеме нет (upstream DuckDB действительно читает `-DSTANDARD_VECTOR_SIZE` как CMake-переменную и добавляет в `CMAKE_CXX_FLAGS`).

## 5. Порядок работ (моя рекомендация)

| Приоритет | Что | Почему |
|---|---|---|
| P0 | **E3** (release-note/описание смены поведения vacuum), **A5** (документация про 2.0.1-2/ABI 9 и RPM release) | без этого апгрейд молча меняет политику компакции, а документация противоречит `VERSIONS` |
| P0 | **B2** (сериализация мержа или generation в имени ключевой таблицы) | единственное место, где свитч может испортить данные; до включения `cdc_exp_key_table_reuse` кому-либо |
| P1 | **B4/D5** (счётчики неудавшегося флаша), **B3** (чистка карты генераций), **E2** (`failed` в пустом раунде) | числа, по которым на стенде будут делать выводы о скорости и надёжности |
| P1 | **F1/F2** (тест на apply-путь + прогон `dt_checkpointer_test` в CI), **E4** (широкие VARCHAR при `persisted_rows = 0`) | тест в CI — две строки; E4 — риск переполнения диска в редком, но реальном случае |
| P2 | **B1**, **B5**, **B6**, **B7**, **C3**, **D6**, **D2–D4**, **A1–A3**, **E1** (дорешать: публиковать или убрать), **E5**, **C1**, **G1–G7** | корректность метрик, мёртвый код, мелочи |

Отдельно: **E1** и **C1** — это два места, где PR несёт код без потребителя (статистика vacuum и параллельный мерж). Если их не доводить в этом PR, лучше вырезать: иначе ревью следующего PR будет снова разбирать ~300 строк, которые никто не вызывает.

## Приложение A. Команды и артефакты проверки

```
gh pr view 24 --repo drrtuy/duckdb-engine --json title,state,author,additions,deletions,changedFiles,headRefName,baseRefName,mergeable
gh pr view 24 --repo drrtuy/duckdb-engine --json headRefName,headRefOid,headRepository,headRepositoryOwner,isCrossRepository
gh pr diff 24 --repo drrtuy/duckdb-engine > pr24.diff          # 3145 строк
gh api repos/drrtuy/duckdb-engine/pulls/24/commits
git clone --depth 80 --branch cdc-apply-speed git@github.com:liqlos/duckdb-engine.git   # head этого PR — в форке
```

Полнота `stage_report` (48/48, порядок совпадает):

```python
fields   = re.findall(r"uint64_t\s+(\w+);", struct_body)      # duckdb_plugin_api.h, duckdb_cdc_stage_report
assigned = re.findall(r"report->(\w+)\s*=", fill_body)        # duckdb_plugin_api.cc, FillStageReport
assert fields == assigned                                        # True
```

Тест vacuum (проходит, ничего не требует кроме STL):

```
c++ -std=c++17 -O1 runtime/dt_checkpointer_test.cc -o /tmp/dtck_test && /tmp/dtck_test
# copy estimate and vacuum candidate filter: all checks passed
```

Проверки документации по тестам, которые сошлись:

```
find mysql-test -name "*.test" | wc -l                     # 104
grep -v "^#" mysql-test/duckdb/disabled.def | grep -c .    # 24
grep -l have_debug mysql-test/duckdb/t/*.test              # 5 файлов: 3 включённых + duckdb_kill + закомм. в create_table_column
curl -sL https://raw.githubusercontent.com/duckdb/duckdb/main/CMakeLists.txt | grep -n STANDARD_VECTOR_SIZE   # опция существует
```

Мёртвый код — искал вызовы по всему дереву: `ObserveVacuum`, `VacuumStats`, `vacuum_stats_`, `KeyCount`, `impl_->connection`, `merge_parallel_*`. Нашлись только определения/инкременты, без потребителей (E1, G2, C1).

Правила ревью: PR не менялся, ничего не пушилось и не коммитилось, ветка только читалась; сборка плагина и MTR не запускались (нет MariaDB SDK и времени на DuckDB), поэтому всё, что зависит от рантайма (гонка B2, риск E4, поведение batch-DROP B6), помечено как вывод из кода с указанием, как это воспроизвести.

## Ревью гигиены коммитов PR #24 (`cdc-apply-speed`)

> Источник: `docs/reviews/pr24-commits.md`

Предмет: PR [drrtuy/duckdb-engine#24](https://github.com/drrtuy/duckdb-engine/pull/24),
ветка `cdc-apply-speed` (форк `liqlos/duckdb-engine`, head `f32fc83`), база `foundry`
(merge-base `1686116`), 8 коммитов, 24 файла, +2261/−117. Состояние на 2026-12-14 02:30:
`OPEN`, `isDraft: true`, `mergeable: MERGEABLE`, `mergeStateStatus: UNSTABLE`, 9 checks,
из них 2 FAILURE — обе MariaDB 11.4 (`build / deb/tgz - MariaDB 11.4` и
`build / rpm (el10) - MariaDB 11.4`).

Ревью независимое: PR не менялся, ничего не пушилось, не коммитилось и не мержилось.
Источники: `gh pr view 24`, `gh pr diff 24`, `gh api .../pulls/24/commits`; клон
`liqlos/duckdb-engine@cdc-apply-speed`; архив оригинала
`drrtuy/fancy-duckdb-engine@archive/cdc-experiments`; ветка `cdc-apply-speed` в
`raftedproc/dt-plugin` (`engine-release.env`, `release-pair.json`).

## 0. Три расхождения с вводной

1. **PR создан не в сентябре.** По GitHub `createdAt = 2026-12-13T19:10:03Z`,
   `updatedAt` тот же. В репозитории #24 — самый новый PR (2026-12-13), #23 — 2026-12-12,
   #22 — 2026-12-01. На момент проверки PR живёт меньше суток.
2. **Ветки `cdc-apply-speed` в `drrtuy/duckdb-engine` нет.** Она в форке
   `liqlos/duckdb-engine`: `git clone --branch cdc-apply-speed` из drrtuy даёт
   `Remote branch not found`, `gh api repos/drrtuy/duckdb-engine/branches/cdc-apply-speed`
   → 404. Тянуть надо форк или `refs/pull/24/head`.
3. **У всех 8 коммитов одинаковые `author date` и `commit date` — 2026-12-13 18:42:49 +0100.**
   История пересобрана одним проходом непосредственно перед открытием PR: `git log` не даёт
   хронологии работы, а исходные даты живут только в архиве.

## Вердикт

По форме гигиена хорошая: 8 коммитов в conventional-commit стиле, без WIP/fixup,
линейная история, нет merge-коммитов и нет верхнеуровневого коммита, откатывающего
предыдущий; артефактов, бинарников и секретов нет.

Мешает мержу:

1. Сообщения — вложенный changelog на 54 текста и ~44 KB, с 7 ссылками на файлы,
   которых в репозитории нет, устаревшим именем `cdc_native_stage.cc` и API 12,
   которого в PR нет.
2. Четыре сообщения расходятся с диффом: `804140e` (105/81/four против 104/80/three),
   `1431f3e` (гонка, которую сам коммит объявляет недостижимой), `00af3c4`
   (row change/image счётчиков в движке нет), `c5a83d4` (API 10 против API 12).
3. `VERSIONS` = `2.0.1-2` на четырёх коммитах с API 10; `docs/architecture.md`
   на HEAD всё ещё описывает 2.0.1-2/ABI 9. Релизный бамп стоит последним и это не чинит.
4. Три заголовка длиннее 72: 84, 87, 78.
5. Описание PR не сходится с коммитами: 138 против 54 задокументированных; 79/3 против
   104/80/3 в диффе; docs-коммит не упомянут.
6. Docs-коммит `804140e` не по теме PR.

Предложение: **8 → 6 коммитов** в PR, docs — отдельным PR; готовые тексты — в разделе 4.

## 1. Инвентарь

| # | коммит | заголовок | длина | файлов | +/− | сообщение | свёрнуто |
|---|---|---|---|---|---|---|---|
| 1 | `804140e` | docs: fix the debug-test count and drop a link to a missing design page | 71 | 3 | +4/−4 | 1.6 KB | 2 |
| 2 | `6b1d5c3` | fix(engine): size the vacuum copy from the live rows that are persisted | 71 | 4 | +847/−31 | 11.0 KB | 9 |
| 3 | `1431f3e` | fix(engine): serialize the native decoder state | 47 | 1 | +12/−0 | 2.0 KB | 2 |
| 4 | `00af3c4` | feat(engine): report the stage flush and merge to the CDC plugin, plugin API 9 -> 10 | **84** | 9 | +258/−11 | 5.7 KB | 4 |
| 5 | `b45c238` | feat(engine): per-table merge dispatch for test builds, and merge path and CPU counters | **87** | 4 | +187/−38 | 3.8 KB | 7 |
| 6 | `c5a83d4` | feat(engine): merge-path speed experiments behind switches, all off by default | **78** | 10 | +874/−37 | 18.2 KB | 28 |
| 7 | `967943a` | build: optional DuckDB vector-size variant | 42 | 3 | +83/−0 | 1.4 KB | 2 |
| 8 | `f32fc83` | chore: release 2.0.1-3 for plugin API 10 | 40 | 2 | +2/−2 | 0.3 KB | 0 |

Сумма по коммитам +2267/−123 больше итогового диффа (+2261/−117) на 6/6 строк — это
переписывание строк между коммитами (см. 2.2).

### 1.1. Что с сообщениями

Формально всё хорошо: 8/8 в conventional-commit стиле (`docs:`, `fix(engine):`,
`feat(engine):`, `build:`, `chore:`), ни одного WIP/fixup/squash!, ни одного сообщения
вида «fix»/«update»/«asdf» (у всех есть область и тело),
ни одного merge-коммита, линейная история (`git rev-list --merges` = 0, ahead 8 / behind 0).
Сообщения не пустые: самое короткое — 272 байта (релизное), у остальных есть тело.
Автор у всех — `Aleksei Bukhalov <33004359+liqlos@users.noreply.github.com>`, трейлеров
(`Signed-off-by`, `Co-authored-by`) нет; подписей нет (`%G?` = `N`).

Проблемы:

1. **Три заголовка длиннее 72**: 84 (`00af3c4`), 87 (`b45c238`), 78 (`c5a83d4`).
2. **Сообщения — это вложенный changelog, а не описание изменения.** В них 54 текста
   исходных коммитов (2/9/2/4/7/28/2/0), всего ~44 KB; максимум 773 символа в строке
   (`c5a83d4`), у `6b1d5c3` 112 строк длиннее 72. Читатель не видит дифф за текстом;
   для мержа это сообщение на 18 KB про 874 добавленные строки.
3. **Вложенные тексты ссылаются на файлы, которых в этом репозитории нет.** В `00af3c4`
   7 из 9 путей отсутствуют: `cdc/applier.cc`, `cdc/plugin.cc`, `cdc/events.cc`,
   `cdc/row_counts_test.cc`, `cdc/metrics_test.cc`, `./tools/gate.sh`,
   `runtime/cdc_native_stage.cc`. В `1431f3e` — `runtime/cdc_native_stage.cc`: файл
   в базовом коммите `1686116` переименован в `runtime/dt_native_stage.cc`. Это следствие
   склейки двух репозиториев (движок + плагин) и переименования в базе; проверяющий
   не может сходить по этим путям.
4. **Четыре сообщения расходятся с собственным диффом** (таблица 1.2).

### 1.2. Расхождения «сообщение против диффа»

| коммит | сообщение утверждает | в диффе |
|---|---|---|
| `804140e` | «105 `*.test` files», «81 enabled», «four enabled tests are skipped» (`create_table_column`, `create_table_column_timestamp`, `create_table_constraint`, `cross_engine_scan_error`) | 104 `*.test`, 24 в `disabled.def` → 80 enabled, три debug-only теста; `create_table_column` исключён (его include закомментирован). Сам же вложенный текст ниже говорит «three of the enabled ones» — 4 и 3 в одном сообщении |
| `1431f3e` | «Two threads inside `std::map` without a lock is a data race on the tree»; `Prepare()` пересекается с `Inject()`, `Describe()` пишет `meta` во время батча | Вложенный `b965de7` в том же сообщении: «Neither is reachable today», `ApplyStaged()` сначала делает `FinishInject()`; комментарий в коде на HEAD: «nothing races here … the members are protected rather than left to that discipline». Гонка не воспроизведена, TSan не запускался; это защитный лок, а не фикс |
| `00af3c4` | «flush and merge timers, **row change, image** and staged-row counters»; правки в `cdc/applier.cc`, `cdc/plugin.cc`, `cdc/events.cc` и тестах плагина | В структуре `duckdb_cdc_stage_report` на этом коммите 11 полей `uint64_t`: `flush_only_us`, `merge_us`, `last_*`, `stage_rows`, `rows_deleted`, `rows_inserted`, `rows_deleted_unknown`, `flush_keys`, `flush_keys_total`, `flush_stage_rows`. Счётчиков row change/image в движке нет — это статусы плагина в другом репозитории. 7 путей из сообщения отсутствуют |
| `c5a83d4` | «The stage report grows inside API 10» | Вложенный `cbaf38b` в том же сообщении: «the plugin API moves to version **12** for the two new report fields». Фактический API на HEAD — 10, версии 12 в PR нет |

Плюс отдельно: `f32fc83` («release 2.0.1-3 для plugin API 10») стоит последним, а до него
четыре коммита (`00af3c4`, `b45c238`, `c5a83d4`, `967943a`) несут `DUCKDB_PLUGIN_API_VERSION 10`
при `VERSIONS = 2.0.1-2`. `docs/architecture.md:63-66` на HEAD всё ещё говорит «release is
`2.0.1-2`, with ABI 9 … needs a new release version», хотя `VERSIONS:1` уже `2.0.1-3`,
а `CLAUDE.md:131` уже обновлён релизным коммитом. Формально API-контракт на каждом коммите
не сходится: тег `;duckdb-api=10` есть, а релизного номера под него нет 4 коммита из 8.

### 1.3. Авторство

Верхние 8 коммитов — один автор. Среди 54 свёрнутых: 35 `liqlos`, 12 `Leeklass`,
2 `cdc-tracing` (у всех троих один и тот же GitHub noreply-адрес), 5 —
`fde <fde@homelab.local>`; все 5 попали в `b45c238`, `Co-authored-by` в нём нет.
Если `fde` — другой человек, авторство потеряно; если это локальная конфигурация того же
автора, ок, но локальный адрес остался в архиве (в самом PR его нет).

## 2. Логическая структура

### 2.1. Пересечения по файлам

| файл | коммиты |
|---|---|
| `runtime/delta_appender.cc` | `00af3c4`, `b45c238`, `c5a83d4` |
| `duckdb_plugin_api.h` | `00af3c4`, `b45c238`, `c5a83d4` |
| `duckdb_plugin_api.cc` | `00af3c4`, `b45c238`, `c5a83d4` |
| `runtime/duckdb_context.h` | `00af3c4`, `b45c238`, `c5a83d4` |
| `runtime/dt_native_stage.cc` | `1431f3e`, `00af3c4`, `c5a83d4` |
| `CLAUDE.md` | `804140e`, `f32fc83` |
| `runtime/CMakeLists.txt` | `6b1d5c3`, `c5a83d4` |

`duckdb_cdc_stage_report` растёт в трёх коммитах подряд: 11 полей в `00af3c4`, +6 в
`b45c238`, +31 в `c5a83d4` (48 на HEAD). ABI-изменение нельзя оценить в одном месте:
рецензент видит три разных среза одной структуры. Это главный кандидат на сквош, но не
все три в один: получится ~1300 строк и 48 полей в одном коммите.

### 2.2. Откаты и переделки

На верхнем уровне откатывающих коммитов нет: скрипт, который ищет удалённые строки,
ранее добавленные внутри PR, находит всего 11 строк (7 в `b45c238`/`delta_appender.cc`,
3 в `c5a83d4`/`delta_appender.cc`, 1 в `c5a83d4`/`dt_native_stage.cc`) — это переделка
одного и того же места, а не revert.

Откаты есть **внутри** вложенных текстов (они уже свёрнуты в один верхний коммит):

- прямой revert: `0fa4eac` «release the winner map when the merge stops reading it» →
  `988fc2e` «keep the winner map between merges» (снимает две строки, включая
  `winners= WinnerMap{}`); оба текста остались в сообщении `c5a83d4`;
- add/remove/add: `226d013` (распараллелить merge) → `ae31dea` (убрать, «3.6 times slower»)
  → `42e81e4` (вернуть, off by default) → `85520ef`/`cabc703` (спрятать в test hooks) —
  всё в `b45c238`;
- цепочка из 9 исправлений одной оценки в `6b1d5c3`: `77e18bb` → `c250f69` → `ba90bac` →
  `3dfaaf5` → `f660abd` → `bf21d61` → `20eaece` → `e720f3d` → `96a7cae`;
- `0587c84` (вариант vector size) → `67706f6` (движок компилировался с дефолтным размером) —
  в `967943a`.

Это честная история попыток, но для merge-коммита она не нужна: она объясняет, почему
сообщения такие длинные, и почему в них остались числа, которые уже неверны.
Переписывать её не надо — она есть в `archive/cdc-experiments`; в PR нужен короткий
итог «что и зачем».

### 2.3. Тесты по коммитам

| коммит | тесты в диффе |
|---|---|
| `804140e` | нет (docs) |
| `6b1d5c3` | `runtime/dt_checkpointer_test.cc` (+391), CMake-цель |
| `1431f3e` | нет; TSan в сообщении признан отсутствующим |
| `00af3c4` | `common/plugin_api_test.cc` (+11): NULL `stage_report`, отказ API 9, fake engine |
| `b45c238` | нет; `DUCKDB_CDC_MERGE_WORKERS` во всём репозитории не выставляет ни один тест — путь живёт только в коде |
| `c5a83d4` | нет; 874 строки, 9 sysvar, проверка — внешняя матрица |
| `967943a` | нет |
| `f32fc83` | нет (версия) |

`c5a83d4` и `b45c238` — самые большие коммиты и оба без тестов в этом репозитории.
Для экспериментов, которые «all off by default», это допустимо, но в сообщении стоит
прямо сказать, где они проверяются (это уже сделано в `c5a83d4`: «validated by the external
matrix»; в `b45c238` сказано про сценарии dt-plugin — но их в PR нет).

## 3. План сквоша

> Обновление 15.12: фикс `662bf36` и upgrade-note уже лежат отдельными коммитами `6bbb90a`, `4ad0029` в `drrtuy/duckdb-engine@cdc-apply-speed-v2` (10 коммитов от `foundry`). При сквоше они вливаются в коммит 3 вместе с `f32fc83`. Состояние — `docs/pr24.md`.

Цель: 6 коммитов в PR (+1 docs отдельным PR). Ничего не теряем по содержанию, кроме
дублирующих changelog-текстов; провенанс остаётся одной строкой со ссылкой на архив.

| текущий | заголовок | действие | итоговый |
|---|---|---|---|
| `804140e` | docs: fix the debug-test count… | **вынести в отдельный PR** (не по теме), числа исправить | — |
| `6b1d5c3` | fix(engine): size the vacuum copy… | **оставить, переписать** сообщение | 1 |
| `1431f3e` | fix(engine): serialize the native decoder state | **оставить, переписать** (или удалить, если защитный лок не нужен) | 2 |
| `00af3c4` | feat(engine): report the stage flush and merge… | **переписать + влить `f32fc83`**, добавить правку `docs/architecture.md`, убрать `.gitignore` | 3 |
| `b45c238` | feat(engine): per-table merge dispatch… | **оставить, переписать**; сюда перенести `.gitignore` (build-hooks) | 4 |
| `c5a83d4` | feat(engine): merge-path speed experiments… | **оставить, переписать** (сократить, убрать API 12) | 5 |
| `967943a` | build: optional DuckDB vector-size variant | **оставить** (сообщение можно не трогать) | 6 |
| `f32fc83` | chore: release 2.0.1-3… | **сквош в `00af3c4`** | → 3 |

### 3.1. Итоговые коммиты и файлы

**1. `fix(engine): size the vacuum copy from the live persisted rows`**
`runtime/CMakeLists.txt`, `runtime/dt_checkpointer.cc`, `runtime/dt_checkpointer.h`,
`runtime/dt_checkpointer_test.cc`.

**2. `fix(engine): guard the native stage maps with a shared_mutex`**
`runtime/dt_native_stage.cc`.

**3. `feat(engine): stage report for the CDC plugin, plugin API 10`**
`CLAUDE.md`, `VERSIONS`, `docs/architecture.md`, `common/plugin_api_fake_engine.cc`,
`common/plugin_api_test.cc`, `duckdb_plugin_api.cc`, `duckdb_plugin_api.h`,
`runtime/delta_appender.cc`, `runtime/dt_native_stage.cc`, `runtime/duckdb_context.h`.

**4. `feat(engine): merge-path counters and test-build dispatch`**
`.gitignore`, `duckdb_plugin_api.cc`, `duckdb_plugin_api.h`, `runtime/delta_appender.cc`,
`runtime/duckdb_context.h`.

**5. `feat(engine): merge-path experiments behind cdc_exp_* switches`**
`duckdb_plugin_api.cc`, `duckdb_plugin_api.h`, `ha_duckdb.cc`, `runtime/CMakeLists.txt`,
`runtime/delta_appender.cc`, `runtime/dt_experiments.cc`, `runtime/dt_experiments.h`,
`runtime/dt_native_stage.cc`, `runtime/dt_stage_rows.h`, `runtime/duckdb_context.h`.

**6. `build: optional DuckDB vector-size variant`**
`CMakeLists.txt`, `cmake/duckdb.cmake`, `tools/build-duckdb-variant.sh`.

**Отдельный PR (docs):** `CLAUDE.md`, `docs/disabled-tests-plan.md`,
`docs/mariadb-duckdb-incompatibilities.md`.

### 3.2. Механика

1. Сначала вынести docs-коммит на отдельную ветку: `git branch docs-mtr-counts 804140e`
   (открыть отдельный PR). Затем интерактивный rebase от `1686116`: `pick 6b1d5c3` (reword), `pick 1431f3e` (reword),
   `pick 00af3c4` (edit: влить `f32fc83`, поправить `VERSIONS`, `CLAUDE.md`,
   `docs/architecture.md`), `pick b45c238` (reword, перенести `.gitignore`),
   `pick c5a83d4` (reword), `pick 967943a`, `fixup f32fc83`, `drop 804140e`.
2. В коммите 3 поправить `docs/architecture.md:63-66`: сейчас там «release is `2.0.1-2`,
   with ABI 9 … branch raises the ABI to 10 … needs a new release version»; должно быть
   «release `2.0.1-3`, ABI 10 (`;duckdb-api=10`, adding `stage_report`)», как в `VERSIONS`
   и `CLAUDE.md:131`.
3. В сообщениях удалить блоки «Folded from these commits…»: готовые тексты в разделе 4
   уже содержат одну строку провенанса. Если хочется сохранить 54 текста для аудита —
   вынести их в docs/ или в описание PR, но не в сообщения коммитов.
4. Обновить описание PR (см. раздел 6): 54 вместо 138, 104/80/3 вместо 79/3, упомянуть
   docs-коммит или его отсутствие, указать, что dispatch/эксперименты проверяются в dt-plugin.
5. Force-push в форк. Ветка в `drrtuy/duckdb-engine` не лежит, так что PR просто покажет
   force-push; ссылки на старые SHA в обсуждении станут неактуальными.

### 3.3. Альтернатива на 5 коммитов

Если ревью хочет меньше коммитов: влить `b45c238` в `00af3c4` (тогда report + counters +
dispatch в одном, ~450 строк) или в `c5a83d4` (тогда «merge-path experiments and the
test-build dispatch» — один коммит на ~1050 строк). Первый вариант логичнее по смыслу
(всё про отчёт), второй — по теме (всё про merge, всё off/test-only). Рекомендация — 6
коммитов: dispatch меняет границу транзакции flush и заслуживает отдельного взгляда.

## 4. Готовые сообщения

### 4.1. Коммит 1 — vacuum

`fix(engine): size the vacuum copy from the live persisted rows` (62)

```text
The compaction copy estimate no longer borrows the WAL threshold. A
table with no persisted block is charged the declared width of its
columns per live row; a table with blocks is scaled by the live share of
its rows, and the rows that are committed but still outside the blocks
are charged the declared width, bounded by the segments
pragma_storage_info reports without a block. The candidate filter
compares duckdb_cdc_vacuum_max_table_rows with the live rows, not the
stored ones, so a table with a deep dead history stays a candidate. An
unreadable column list, block size or block count is an error, not a
cheap table.

Why: the old figure came from a WAL threshold (64 GiB of WAL demanded
128 GiB free, so the table was never compacted) and then from stored
rows (which refused exactly the churned tables compaction exists for).
The width query is scoped to current_database(), and the 4096-byte cap
is gone because the cap threw away widths that are known exactly.

Tests: runtime/dt_checkpointer_test.cc covers EstimateCopy(),
DecideVacuumCandidate() and DecideVacuumAffordable() over the
(persisted, deleted, inserted, live) matrix, monotonicity, and the five
skip reasons.

Folded from 9 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.2. Коммит 2 — decoder lock

`fix(engine): guard the native stage maps with a shared_mutex` (60)

```text
NativeBatch::Impl keeps the table metadata, the prepared plans and the
checksum flag in plain members, and Inject() runs on several workers.
Readers now take a shared lock; Describe(), Forget() and Prepare() take
it exclusively.

This is a defensive lock, not a reproduced race. Today every write stays
on the applier thread and ApplyStaged() joins the inject workers before
the only Prepare() call, so Prepare() does not overlap Inject() and
Describe() does not run while a batch is applied. The invariant that
keeps the writers apart is not written down anywhere, and a
ThreadSanitizer run is still missing.

Folded from 2 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.3. Коммит 3 — stage report + release

`feat(engine): stage report for the CDC plugin, plugin API 10` (60)

```text
stage_report() is appended to duckdb_engine_api_v1: flush-only and merge
timers, stage rows, target rows deleted and inserted,
deletion-count-unknown merges, and the flush key gauges. The plugin
cannot time these itself: flush_appenders() runs flush_all and
CdcStage::Merge() inside the COMMIT, and the plugin owns neither call,
so the engine reports both halves and the plugin subtracts them from its
own COMMIT.

The call takes the caller's block size and writes at most that many
bytes, so an engine and a plugin built from different points of the
branch cannot write past each other's report. A NULL stage_report still
attaches and reports nothing.

The structure grew, so the API version and tag move 9 -> 10 and VERSIONS
to 2.0.1-3: a plugin built against 2.0.1-2/API 9 must not attach, and
this build must not carry the release number of API 9.
docs/architecture.md says the same mapping. common/plugin_api_test.cc
checks the NULL field and the API 9 refusal; the fake engine fills the
field like every other one.

Cost: two clock readings per flush_all and per Merge; no clock and no
counter on the row path.

Folded from 4 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.4. Коммит 4 — counters + dispatch

`feat(engine): merge-path counters and test-build dispatch` (57)

```text
The per-table merge is extracted from the flush, and
DUCKDB_CDC_MERGE_WORKERS can spread its tables over connections in
DUCKDB_CDC_TEST_HOOKS builds (default 1). Product builds always merge on
one connection: spreading the writes of one flush over connections
breaks the single transaction (a table commits separately from the
position update), and it measured slower too, 191.6 ms per flush against
53.1 over three interleaved pairs.

The stage report grows merge_rows_targets and merge_table_targets (which
path a flush took), merge_parallel_runs/_tables, and merge_cpu_us /
last_merge_cpu_us, the processor time around the merge: 45.7 ms of CPU
inside 91.5 ms of wall at load 47.8, which says the merge is work rather
than waiting.

No test in this repository sets DUCKDB_CDC_MERGE_WORKERS; the staged
scenarios in the dt-plugin branch exercise the test-hook path.

Folded from 7 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.5. Коммит 5 — эксперименты

`feat(engine): merge-path experiments behind cdc_exp_* switches` (62)

```text
Nine sysvars, all inactive by default: cdc_exp_key_table_reuse
(+_limit), cdc_exp_sort_keys, cdc_exp_dedup_map, cdc_exp_key_arena,
cdc_exp_int_key (read-only, settled at startup), cdc_exp_dedup_batch,
cdc_exp_chunk_rows and cdc_exp_stage_clear_batch. The settings and their
readers live in runtime/dt_experiments.cc, so duckdb_runtime does not
depend on ha_duckdb.cc; the merge reads the settings directly, which is
what makes a command-line value visible to the first merge (a
callback-fed atomic copy was still at its default there). Each mechanism
has a counter in the stage report and in Duckdb_cdc_stage_experiments,
so a run can prove the path ran. With every switch off the merge is the
code of the previous commit.

The report grows inside API 10, so build the engine and the plugin from
the same tip. The mechanisms are validated by the external matrix; this
commit adds no unit test.

Folded from 28 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.6. Коммит 6 — vector-size variant

`build: optional DuckDB vector-size variant` (42)

```text
With DUCKDB_EXPERIMENT_VECTOR_SIZE set, CMake forwards
STANDARD_VECTOR_SIZE to the DuckDB ExternalProject and defines it for
the engine build as well: passing it to DuckDB alone gave an engine
compiled for the default width, a mismatch that does not fail at link
time. tools/build-duckdb-variant.sh configures such a build into an
output directory of its own and prints the engine module path; the
default build, the pinned DuckDB checkout and the default data directory
are untouched. A variant needs its own data directory, because a module
built against a different DuckDB is not a drop-in replacement for the
files of the default build.

Folded from 2 commits of cdc-experiments; the originals, including
reverted attempts and their reasons, are on archive/cdc-experiments in
drrtuy/fancy-duckdb-engine.
```

### 4.7. Отдельный PR — docs

`docs: correct the MTR counts and drop a dead design link` (56)

```text
CLAUDE.md said one test requires a debug build. The suite now holds 104
*.test files, 24 of them in disabled.def, and three enabled tests
include have_debug.inc and are skipped on a RelWithDebInfo server:
create_table_column_timestamp, create_table_constraint and
cross_engine_scan_error. The two other users of have_debug.inc are
duckdb_kill (disabled) and the commented-out include in
create_table_column, so they do not add to the count. The 57-run figure
from 2026-11-10 is labelled historic.

Three pages pointed at docs/mariadb-peg-dialect-migration-design.md for
scope, parser-count evidence, measurements and open release gates. The
file is not in the repository and does not appear in its history, so the
pages now say that the measurements and the gates are not written up
here.

Files: CLAUDE.md, docs/disabled-tests-plan.md,
docs/mariadb-duckdb-incompatibilities.md.
```

## 5. Артефакты, бинарники, секреты

**Чисто.** Проверено:

- 24 изменённых пути, все текстовые; `git diff --numstat` не содержит `-` (признак
  бинарника); нет ни одного `.so/.o/.a/.zip/.tar/.db/.duckdb/.parquet/.env/.pem/.key`,
  `build/`, `__pycache__`, `.DS_Store`, `*.orig/rej/bak`;
- добавлены только 4 файла: `runtime/dt_checkpointer_test.cc` (текст),
  `runtime/dt_experiments.cc`, `runtime/dt_experiments.h`, `tools/build-duckdb-variant.sh`
  (100755);
- самый большой blob в диапазоне — 72,629 байт (изменённый существующий файл), новых
  больших файлов нет;
- в 2261 добавленной строке нет совпадений с AWS/GitHub/private-key/Slack/OpenAI
  шаблонами, нет `password=`, `token=`, `api_key=`, нет высокоэнтропийных строк >32
  символов; в текстах сообщений нет `/git/`, `homelab`, `fde@`;
- `.gitignore` добавляет `build-hooks/` — это каталог локальной сборки с test hooks, не
  артефакт; правило уместнее в коммите 4 (test hooks), чем в API-коммите;
- в `tools/build-duckdb-variant.sh` дефолт `/data/cdc-variants/NAME` — единственный
  абсолютный путь, он документирован и не секрет;
- локальный адрес `fde@homelab.local` есть только в архиве (автор 5 свёрнутых коммитов),
  в метаданных PR — noreply-адрес.

## 6. Описание PR против коммитов

Описание (1.4 KB) в целом покрывает верхний уровень:

| пункт описания | коммиты | вердикт |
|---|---|---|
| stage report, API 9 → 10, `VERSIONS` 2.0.1-3 | `00af3c4` + `f32fc83` | да |
| «Two fixes: vacuum copy sizing, and serialized native decoder state» | `6b1d5c3`, `1431f3e` | да, но формулировка про гонку неверна (1.2) |
| эксперименты `duckdb_cdc_exp_*`, всё off, multi-connection только в test hooks | `c5a83d4`, `b45c238` | да |
| optional vector-size variant | `967943a` | да |
| «The original 138 commits were squashed into these few» | 54 текста в сообщениях | **нет** |
| «Each commit message lists the texts of the commits it folds» | 7 из 8 | почти: у `f32fc83` текстов нет |
| «MTR (79 pass, 3 debug-only skipped)» | docs говорят 104/80/3 | **нет** |
| «Left as a draft until performance is rechecked» | `isDraft` | да |
| plugin часть на `cdc-apply-speed` в `raftedproc/dt-plugin` | ветка есть, `ENGINE_VERSION=2.0.1-3` | да |

Детали расхождений:

1. **138 против 54.** В сообщениях задокументировано 54 исходных коммита (2+9+2+4+7+28+2+0),
   все 54 SHA находятся в `archive/cdc-experiments`. В архиве от merge-base `d10f94a` до
   tip — 192 коммита; 138 из них не названы ни в одном сообщении. Число 138 в описании
   совпадает ровно с 192 − 54, то есть с числом **не**задокументированных коммитов; как
   «original 138 commits squashed» оно не сходится ни с 192, ни с 54. Нужно либо назвать
   базу и дать точное число, либо написать «54 коммита свёрнуты, 138 — работа плагина/стенда,
   которая в этот PR не входит» (среди 138: 44 только `cdc/`, 24 только `docs/`, 24 только
   `mysql-test/`, 12 смешанных, 34 задевают engine-пути — часть из них уже в foundry под
   другими SHA).
2. **79/3 против 104/80/3.** В диффе ветки 104 `*.test`, 24 в `disabled.def` (80 включённых)
   и 3 debug-only; так написано и в `804140e`/`CLAUDE.md`. Числа «79 pass, 3 debug-only,
   24 disabled» лежат в `release-pair.json` ветки плагина — но там `release: 2.0.1-2`,
   `abi: 9`, то есть это проверка предыдущей пары, а не этого движка. Описание стоит либо
   пересчитать на 2.0.1-3/API 10, либо явно пометить, откуда цифры.
3. **Docs-коммит не упомянут.** `804140e` меняет `CLAUDE.md` и две docs-страницы, не
   относится к CDC apply speed и не назван в описании. Это отдельный PR (или отдельный
   абзац описания).
4. **`docs/architecture.md` устарел на HEAD.** Строки 63-66 всё ещё описывают 2.0.1-2/ABI 9
   как текущий релиз и «branch raises ABI to 10 … needs a new release version», хотя
   `VERSIONS` уже 2.0.1-3. Релизный коммит поправил `CLAUDE.md:131`, но не architecture.md.
5. **«API contract on every commit»** не проверяемо статически и косвенно противоречит
   четырём коммитам с API 10 и версией 2.0.1-2; CI-джоба `api-contract` гоняется на head,
   а не на каждом коммите.
6. **`release-pair.json` плагина** (не дефект этого PR, но контекст): на ветке
   `cdc-apply-speed` он всё ещё `2.0.1-2`/`abi 9`, хотя `engine-release.env` уже
   `ENGINE_VERSION=2.0.1-3`. Если пара собирается этим PR, запись нужно обновить в
   plugin-репозитории, иначе релизный аудит увидит старую пару.

## 7. Что проверено

- `gh pr view 24 --json ...`: 8 коммитов, 24 файла, +2261/−117, draft, mergeable, checks;
  `gh pr list --state all`: #24 создан 2026-12-13, ветки в drrtuy нет;
- `gh api repos/drrtuy/duckdb-engine/pulls/24`: head repo `liqlos/duckdb-engine`, head SHA
  `f32fc83`, base `foundry`; `branches/cdc-apply-speed` в drrtuy → 404; в форке → `f32fc83`;
- клон `liqlos/duckdb-engine@cdc-apply-speed`: merge-base с `upstream/foundry` = `1686116`,
  `git rev-list --merges` = 0, ahead 8 / behind 0; все 8 `author/committer date` совпадают;
- по коммитам: `git show --numstat`, `--name-only`, `git diff --check`, размеры сообщений,
  длины строк, `%G?`, `%(trailers)`, `git show <c>:VERSIONS` и номер API;
- пересечения и churn: скрипт по `git show --unified=0` (11 удалённых строк, добавленных
  ранее внутри PR);
- архив: клон `drrtuy/fancy-duckdb-engine@archive/cdc-experiments`, merge-base с foundry
  = `d10f94a`, 192 коммита, 54 folded SHA найдены все, авторство 35/12/5/2, категории 44/24/24/12/34;
- артефакты/секреты: `git diff --numstat` (нет бинарников), размеры blob, regex-скан
  2261 добавленной строки, high-entropy скан, список добавленных файлов, режимы;
- docs: `git ls-tree` — 104 `*.test`, 24 строки в `disabled.def`; `CLAUDE.md`,
  `docs/disabled-tests-plan.md`, `docs/architecture.md` на HEAD;
- плагин: `engine-release.env` и `release-pair.json` ветки `cdc-apply-speed`.

Ограничения: сборка и тесты не запускались (стенд и нагрузка — вне объёма этого ревью),
TSan не запускался; сравнение содержимого архива с PR частичное (blobless-клон отдавал
не все blob по запросу), поэтому выводы о полноте переноса кода не делаются — только о
текстах и метаданных.

## 8. Рекомендации

**P0 (до ревью):**

1. Переписать сообщения `804140e`, `1431f3e`, `00af3c4`, `c5a83d4` по текстам из раздела 4
   (числа, пути, API 12, гонка).
2. Влить `f32fc83` в `00af3c4` и поправить `docs/architecture.md` — иначе 4 коммита с
   API 10 и версией 2.0.1-2.
3. Исправить описание PR: 54/192 вместо 138; 104/80/3 вместо 79/3; назвать docs-коммит
   или вынести его.

**P1:**

4. Сократить заголовки `00af3c4`/`b45c238`/`c5a83d4` до ≤72.
5. Заменить 54 вложенных текста одной строкой провенанса; детали оставить в архиве.
6. Вынести `804140e` в отдельный PR.
7. Перенести `.gitignore` (build-hooks) в коммит 4.

**P2:**

8. Проверить, нужен ли `b45c238` с test-hook dispatch в product-репозитории: ни один тест
   здесь не выставляет `DUCKDB_CDC_MERGE_WORKERS`; если оставляем — добавить сценарий или
   сослаться на dt-plugin в сообщении.
9. Добавить `Co-authored-by` для `fde`, если это отдельный человек.
10. Указать в сообщении `c5a83d4` (874 строки), что это самый крупный коммит без
    unit-теста, и где он проверяется.

---

Отчёт подготовлен 2026-12-14, база сравнения — `f32fc83` (head PR) и `1686116` (foundry).
PR не изменялся; все команды — только чтение.

## PR #24 `cdc-apply-speed` → `foundry`: готовность к мержу и совместимость

> Источник: `docs/reviews/pr24-merge.md`

Предмет: [drrtuy/duckdb-engine#24](https://github.com/drrtuy/duckdb-engine/pull/24), ветка
`liqlos:cdc-apply-speed`, база `foundry`. Проверка 2026-12-14, только чтение: PR не менялся,
ничего не пушилось и не коммитилось, живой стенд не поднимался. Все ссылки на код даны на
голову PR `f32fc83` и базу `16861160`.

## 0. Поправки к вводным задания

Часть исходных данных не совпадает с фактическим состоянием репозитория — это важно, потому что
от неё зависят выводы о базе и об API.

| В задании | Фактически | Доказательство |
|---|---|---|
| Репозиторий приватный | **Публичный** | `gh repo view drrtuy/duckdb-engine` → `"visibility":"PUBLIC"` |
| PR открыт с сентября | Создан **2026-12-13 19:10:03Z**, вчера; всё ещё **draft** | `pulls/24`: `createdAt 2026-12-13T19:10:03Z`, `draft:true` |
| База — `master` | База — **`foundry`**, дефолтная ветка репозитория | `pulls/24`: `baseRefName:"foundry"`, `baseRefOid 16861160`; `branches/foundry` — default |
| В main «API 8» | В `main`/`master` **вообще нет** `duckdb_plugin_api.h` и символа `DUCKDB_PLUGIN_API_VERSION` | `git grep DUCKDB_PLUGIN_API_VERSION origin/main origin/master` — пусто; `git ls-tree -r origin/main` — файла нет |
| API 10, версия 2.0.1-3 | **Верно** | `VERSIONS` на голове PR: `2.0.1-3`; `duckdb_plugin_api.h:8`: `10U` |

Почему PR выглядит «старым»: работа действительно начата раньше (в `drrtuy/fancy-duckdb-engine`,
ветка `cdc-experiments`, 138 исходных коммитов), но в публичный репозиторий она сведена в PR #24
только 2026-12-13. Все 8 коммитов PR имеют одинаковый авторский штамп `2026-12-13 17:42:49Z` —
это переписанная/сведённая история, а не восьмимесячное ревью.

## TL;DR

**К мержу не готов.** Код merger-able и конфликтов нет, но: (1) CI красный — сборка под
MariaDB 11.4 падает на компиляции из-за нового `#include` в PR; (2) PR — draft, и автор сам
держит его в draft до «performance rechecked»; (3) документация в PR противоречит сама себе по версии и
ABI; (4) выпуск `v2.0.1-3`, на который уже ссылается `dt-plugin`, нельзя создать без
согласования версии сервера (13.2.2 не существует, CI собирает 13.2.1) — иначе парный плагин
упрётся в 404. Разрыв API 9→10 реален, но затрагивает только веточные сборки: ни один релиз
API 9 не выпускался.

## Вердикты по пунктам задания

| # | Вопрос | Вердикт | Severity |
|---|---|---|---|
| 1 | База, дивергенция, конфликты | База — tip `foundry`, PR впереди на 8 коммитов и позади на 0; конфликтов нет. `master` — мёртвая ветка (215 коммитов позади foundry), к PR отношения не имеет | — |
| 2 | Совместимость plugin API | Жёсткий разрыв 9→10: точное сравнение версии+тега+ABI, старый плагин к новому движку не подключается (и наоборот). Ломает только dev-пары, не релизы. | major (контролируемый) |
| 3 | Сборка, зависимости, MariaDB | 12.3 и 13.2 — зелёные (сборка, пакеты, MTR 79+3). **11.4 — красный** (обе задачи): регрессия PR, лечится одной строкой. | **blocker** |
| 4 | Документация в PR | Коммит-сообщения и PR body хороши для ревью; документация в дереве противоречива (2.0.1-2/ABI 9 vs 2.0.1-3/API 10), новые ручки не описаны. | major |
| 5 | Риски, feature flag, миграция | Миграции данных нет; эксперименты за флагами, все off; главный риск — выпуск/связка с `dt-plugin` и сборка 11.4 | major |
| 6 | Вердикт | **Нужны правки** (P1×3, P2×3, P3×6) | — |

## 1. База, дивергенция, конфликты

### 1.1. Что именно мержится

| Параметр | Значение |
|---|---|
| PR | #24, OPEN, **draft**, без ревью и без запрошенных ревьюеров |
| База | `foundry` @ `16861160` (`docs: record the independently reproduced fiber unit baseline failure`, 2026-12-13 07:41:46Z) |
| Голова | `liqlos:cdc-apply-speed` @ `f32fc83` (`chore: release 2.0.1-3 for plugin API 10`, 2026-12-13 18:42:49+01:00) |
| Merge-base | `16861160` — ровно tip базы |
| Дивергенция | ahead 8 / behind 0 |
| Объём | 24 файла, +2261 / −117 |
| GitHub | `mergeable: MERGEABLE`, `mergeStateStatus: UNSTABLE` (2 упавшие проверки), `reviewDecision:` пусто |
| Защита ветки | `branches/foundry` → `protected:false` (required checks/ревью не настроены; 404 на protection API — защиты нет) |

Ветка `cdc-apply-speed` есть только в форке `liqlos/duckdb-engine` (`f32fc83`); в базовом
`drrtuy/duckdb-engine` такой ветки нет — после мержа чистить нужно форк.

### 1.2. Насколько ушёл master (и main)

| Ветка | Tip | Дата | Отношение к PR |
|---|---|---|---|
| `master` | `7f163430` | **2026-04-01** | Полностью в истории головы PR: 223 коммита позади головы, 0 впереди. Формально merge был бы fast-forward на 223 коммита — то есть PR в master не мержится как PR |
| `main` | `0cca5c02` | 2026-11-18 | diverged: голова PR впереди main на 42 и позади на 2; у main два своих коммита — `Align plugin version with DuckDB upstream` (VERSIONS) и `single VERSION file` (VERSIONS/CMakeLists/ha_duckdb) |
| `foundry` | `16861160` | **2026-12-13** | Активная ветка; foundry на 215 коммитов впереди master и на 34 впереди main (2 позади) |

Релизы цепляются к foundry: `v2.0.1` (2026-12-02, `target_commitish: foundry`), `v2.0.1-duckdb-fork`
(2026-11-06), `v2.0` (2026-11-01). Поэтому база PR выбрана правильно: мерж в `master`/на `main` был
бы не «мержем фичи», а переносом полугодового объёма.

### 1.3. Конфликты

**Конфликтов нет.** GitHub отдаёт `MERGEABLE`, merge-base совпадает с tip базы, behind = 0.
Единственное условие: если `foundry` сдвинется до мержа (сейчас tip базы = 2026-12-13 07:41Z),
нужен rebase; на момент проверки (2026-12-14, ~02:20 CET) сдвига не было.

## 2. Совместимость plugin API

### 2.1. Реальная линия версий API

| Линия | Где | `VERSIONS` | API | Комментарий |
|---|---|---|---|---|
| Релиз | тег `v2.0.1` (2026-12-02) | `2.0.1` | **нет** | `duckdb_plugin_api.h` в теге отсутствует (404 в API GitHub); CDC-потребителя в релизе нет |
| База PR | `foundry` @ `16861160` | `2.0.1-2` | **9** | API 9 введён коммитом `ddc6a9a` (`feat(engine): support an independently packaged CDC consumer`, 2026-12-13 07:41Z) — в тот же день, за ~11 часов до PR, и **ни в одном релизе** |
| PR #24 | `f32fc83` | `2.0.1-3` | **10** | + `stage_report()`, +48 полей отчёта, VERSIONS bump |
| Приватное дерево (вне репо) | `~/Downloads/cdc-engine` | `2.0.2` | **15** | Наблюдение для контекста: работа в `fancy-duckdb-engine` ушла дальше; к этому PR не относится |

Ответ на «как это соотносится с main (API 8?)»: **никак — API 8 в этом репозитории не существует.**
`main` и `master` — линии до разделения движка и CDC (`duckdb_plugin_api.h` там нет вообще).
Цифра «8» встречается только в плановых документах стенда (`docs/CDC_APPLY_SPEED_AWS_PLAN.md:45`
говорит «2.0.2, API 8») и к коду отношения не имеет.

### 2.2. Как устроена проверка и что именно ломается

Проверка в `duckdb_plugin_api.h` (строки 169–190 на голове PR) — точная, без «мягкой»
совместимости:

* `strcmp(actual_version, expected_version)` — сравнивается **полная строка версии с тегом**,
  т.е. `2.0.1-3;duckdb-api=10`, а не только число;
* `api->abi_version != DUCKDB_PLUGIN_API_VERSION` — число ABI должно совпасть точно;
* `api->struct_size < sizeof(*api)` — структура не может быть меньше ожидаемой.

`stage_report` добавлен **последним полем** `duckdb_engine_api_v1`; движок пишет не больше
размера, переданного вызывающим (`duckdb_plugin_api.cc:235-242`), и переживает `NULL`-указатель
(комментарий в заголовке: «an engine that does not implement it leaves the pointer NULL»).
Контрактный тест `common/plugin_api_test.cc:47-54` проверяет оба направления отказа
(`;duckdb-api=9` с обеих сторон) и подтверждает, что `NULL stage_report` не мешает подключению.
Локально тест проходит: `plugin API validation tests passed`.

Что происходит при несовпадении на сервере:

1. `duckdb_plugin_api_init()` (`duckdb_plugin_api.cc:386-398`): если CDC-плагин установлен, но
   несовместим, движок пишет `DuckDB: incompatible CDC plugin API; install matching engine and CDC
   packages` и возвращает 1 (отсутствие плагина — не ошибка: `plugin_lock_by_name()` вернёт
   `NULL`, и движок загрузится без CDC);
2. `duckdb_init_func()` (`ha_duckdb.cc:291`) возвращает 1 — **handlerton не инициализируется**,
   движок DuckDB не загружен;
3. сервер при этом стартует, но таблицы `ENGINE=DuckDB` недоступны до установки парного пакета.
   Порчи данных нет; откат — установка совместимой пары.

Обратное направление (плагин API 10 + движок API 9) тоже отказывает: `duckdb_engine_api_get()`
сравнивает версию/ABI/размер структуры и возвращает `NULL`.

### 2.3. Кого это реально ломает

* **Пользователей релизов — не ломает.** `v2.0.1` не содержит ни `duckdb_plugin_api.h`, ни CDC
  (`VERSIONS` тега = `2.0.1`, файла в теге нет), а `ddc6a9a` с API 9 появился только
  2026-12-13 — уже после релиза. То есть «сломать установленную пару 9→10» некому.
* **Ломает веточные сборки** — в первую очередь наш стенд: движок и CDC собираются из веток
  `duckdb-engine@cdc-apply-speed` и `dt-plugin@cdc-apply-speed`. После мержа/пересборки оба модуля
  обязаны быть с одного tip; старый `.so` CDC (API 9) к новому движку не подключится, и наоборот.
  Это не баг, а заявленный контракт («A plugin built against 9 does not attach»), но он требует
  дисциплины «пара собирается и ставится вместе».
* **Требуется точная версия, а не только API**: строка версии сравнивается целиком, поэтому
  движок `2.0.1-3` требует CDC, собранный против `2.0.1-3`; пересборка только одной стороны
  ломает пару.

Замечание по процессу: в ходе ветки структура отчёта росла внутри того же API 10 (коммит
`c5a83d4`: «The stage report grows inside API 10: build the engine and the plugin from the same
tip»). На голове PR это безопасно (проверка `struct_size` закрывает несовпадение отказом), но
собирать движок и плагин с разных промежуточных коммитов ветки нельзя.

## 3. Сборка, CI и версии MariaDB

### 3.1. Что меняется в сборке

| Файл | Изменение |
|---|---|
| `CMakeLists.txt` | при заданном `DUCKDB_EXPERIMENT_VECTOR_SIZE` добавляет `-DSTANDARD_VECTOR_SIZE=N` всему движку |
| `cmake/duckdb.cmake` | то же значение прокидывается в `ExternalProject_Add(duckdb_build)`; по умолчанию не задано — сборка и пин DuckDB не меняются |
| `runtime/CMakeLists.txt` | + `dt_experiments.cc` в `duckdb_runtime`; + цель `dt_checkpointer_test` под `DUCKDB_UNIT_TESTS` |
| `tools/build-duckdb-variant.sh` (новый) | отдельная сборка варианта в свой каталог, `--plan`; по умолчанию `/data/cdc-variants/NAME` |
| `VERSIONS` | `2.0.1-2` → `2.0.1-3` |
| `debian/control` | не менялся; `Depends: mariadb-server (= ${server:Version})` — пакет жёстко привязан к версии сервера |

Новых внешних зависимостей нет: DuckDB по-прежнему из сабмодуля через ExternalProject, HTTPFS и
OpenSSL/libcurl — как в базе. Пин DuckDB (`8d78114e…`, v2.0.1) не менялся.

### 3.2. CI: что гоняется

`.github/workflows/build-foundry.yml` (на foundry и PR):

1. `api-contract` (ubuntu-24.04, ~16 c): `VERSIONS` → `-DPLUGIN_VERSION`; компиляция
   `common/plugin_api_test.cc`, `runtime/dt_stage_name_test.cc`, `python3 -B common/plugin_release_test.py`,
   C11-`-fsyntax-only` заголовка SDK.
2. `build` через reusable `lefred/mariadb-plugin-ci/.github/workflows/build-plugin-new.yml@v1`:
   матрица MariaDB **11.4 / 12.3 / 13.2**, форматы **deb / rpm / tgz**, AlmaLinux 10,
   `test_suites: duckdb`, `parallel: 4`, `allow_partial_release: true`.
   После установки пакета гоняется MTR-сьют `duckdb`.
3. `Publish GitHub Release` — **только на push тега `v*`** (в reusable workflow условие
   `startsWith(github.ref, 'refs/tags/v')`), на PR — `skipped`.

### 3.3. Результат на голове PR (run [49151440856](https://github.com/drrtuy/duckdb-engine/actions/runs/49151440856))

| Job | Результат |
|---|---|
| api-contract | **pass** (16 s) |
| build / versions | pass (3 s) |
| build / deb/tgz — MariaDB 12.3 | **pass** (32m20s), MTR: `All 79 tests were successful`, 3 skipped (debug-only) |
| build / deb/tgz — MariaDB 13.2 | **pass** (31m44s), MTR: 79/3 |
| build / rpm — MariaDB 12.3 | pass (18m7s) |
| build / rpm — MariaDB 13.2 | pass (23m3s) |
| build / deb/tgz — **MariaDB 11.4** | **fail** (15m39s), [job 151199150401](https://github.com/drrtuy/duckdb-engine/actions/runs/49151440856/job/151199150401) |
| build / rpm (el10) — **MariaDB 11.4** | **fail** (15m28s), [job 151199150369](https://github.com/drrtuy/duckdb-engine/actions/runs/49151440856/job/151199150369) |
| Publish GitHub Release | skipped (не тег) |

Пакеты на 12.3/13.2 собрались: `mariadb-plugin-duckdb-12.3.4-2.0.1-3+maria~ubu2404_amd64.deb`,
`mariadb-plugin-duckdb-13.2.1-2.0.1-3+maria~ubu2404_amd64.deb`.

### 3.4. Причина падения 11.4 — регрессия PR, а не флак

Обе задачи 11.4 падают на компиляции одного и того же translation unit:

```
In file included from /usr/include/mariadb/server/private/mysqld.h:20,
                 from .../field.h:28,
                 from .../runtime/delta_appender.h:25,
                 from .../runtime/duckdb_context.h:26,
                 from .../runtime/dt_native_stage.cc:4:
/usr/include/mariadb/server/private/sql_basic_types.h:23:9: error: 'ulonglong' does not name a type
```

`runtime/dt_native_stage.cc` в этом PR получил новый `#include "duckdb_context.h"` (строка 4)
**до** `<my_global.h>`. На 11.4 `field.h`/`mysqld.h` не самодостаточны: `ulonglong`/`int64`
объявлены в `my_global.h`, и без него `sql_basic_types.h` разваливается. На 12.3/13.2 их
заголовки самодостаточны, поэтому тот же TU собирается.

Почему это регрессия, а не среда: baseline-прогон foundry `16861160`
([run 49083139402](https://github.com/drrtuy/duckdb-engine/actions/runs/49083139402)) полностью
зелёный, включая 11.4: [job 150982515928](https://github.com/drrtuy/duckdb-engine/actions/runs/49083139402/job/150982515928)
собрал `mariadb-plugin-duckdb-11.4.14-2.0.1-2` и прогнал MTR 79/3. Тот же workflow, тот же
раннер, та же 11.4.14.

Фикс локален и очевиден: все остальные TU, включающие `duckdb_context.h`, ставят `<my_global.h>`
первым (`duckdb_plugin_api.cc:1`, `runtime/delta_appender.cc:22`, `runtime/duckdb_context.cc:21`,
`ha_duckdb_pushdown.cc:21`). Достаточно добавить `#include <my_global.h>` перед
`duckdb_context.h` в `dt_native_stage.cc` (или не тянуть `duckdb_context.h` в этот TU, вынеся
счётчики в отдельный лёгкий заголовок). После фикса — перезапустить workflow целиком: за первым
TU могли пойти следующие.

### 3.5. Чего CI не проверяет

* `dt_checkpointer_test` (391 строка, новый) **не собирается и не запускается в CI**:
  `DUCKDB_UNIT_TESTS` включается только `build.sh -u`, а workflow его не передаёт. Я собрал и
  прогнал его локально — `copy estimate and vacuum candidate filter: all checks passed`; тест не
  требует MariaDB-заголовков и без проблем встал бы в `api-contract`.
* CDC-интеграция (64 staged scenarios, о которых пишет PR body) живёт в `raftedproc/dt-plugin` и в
  CI этого репозитория не запускается — здесь проверяется только API-контракт и MTR движка.
* Санитайзеры, ARM, macOS — не гоняются.

### 3.6. Поддерживаемые MariaDB

Фактическая матрица — **11.4, 12.3, 13.2** (deb/rpm/tgz, AlmaLinux 10). На голове PR 11.4
красная, то есть **заявленная поддержка 11.4 сейчас не подтверждена**. Отдельно: `allow_partial_release: true`
означает, что если тег поставить при красной 11.4, релиз всё равно опубликуется — **без 11.4-пакетов**
(условие release-джобы допускает частичный релиз). Это тихая потеря пакетов, а не падение.

## 4. Документация в PR

### 4.1. Что есть

* **PR body** (17 строк): назначение, API 9→10 и `VERSIONS 2.0.1-3`, два фикса (vacuum sizing,
  native decoder), эксперименты за `duckdb_cdc_exp_*` (все off), multi-connection merge только в
  `DUCKDB_CDC_TEST_HOOKS`, опциональный vector-size вариант, локальные проверки (13.2.1, API
  contract, unit, MTR 79/3, CDC 64 сценария), статус draft до перепроверки производительности.
* **Commit messages** — очень подробные: каждый коммит перечисляет свёрнутые тексты, включая
  отменённые попытки и причины отмены, с замерами. Для ревью это сильнее, чем body.
* **В дереве**: `docs/architecture.md` (+3/−2), `CLAUDE.md` (+3/−3), `docs/disabled-tests-plan.md`,
  `docs/mariadb-duckdb-incompatibilities.md`, `VERSIONS`.

### 4.2. Чего не хватает для мержа

| Проблема | Детали |
|---|---|
| **Противоречие по версии/ABI** | `docs/architecture.md:64-66`: «The current release is `2.0.1-2`, with ABI 9… The `cdc-apply-speed` branch raises the ABI to 10… so it needs a new release version before it ships». В том же PR `VERSIONS` уже `2.0.1-3` — текст описывает ветку, а не результат мержа |
| **Второе противоречие** | `CLAUDE.md:131`: «The release in `VERSIONS` is `2.0.1-3` (plugin API 10)», а следом `CLAUDE.md:135`: «The C ABI is 9» — обе строки в одном PR |
| **Нет upgrade-note** | Нигде, кроме commit message, не сказано пользователю: движок и CDC ставятся только парой, при несовпадении движок не загрузится с конкретным сообщением. Для релиза это главное, что нужно написать |
| **Новые ручки не документированы** | 9 sysvar `duckdb_cdc_exp_*`, статус `Duckdb_cdc_stage_experiments`, `DUCKDB_CDC_TEST_HOOKS`, `DUCKDB_CDC_MERGE_WORKERS` (test-only), `tools/build-duckdb-variant.sh`, `DUCKDB_EXPERIMENT_VECTOR_SIZE` — только help-строки sysvar и usage скрипта; в `docs/`/README нет |
| **README не тронут** | В README вообще нет раздела про CDC/plugin API — для мержа это терпимо, но upgrade-note придётся дать в release notes |
| **CHANGELOG отсутствует** | В репозитории нет changelog; release notes генерируются автоматически (`--generate-notes` в reusable workflow) и разрыв API 9→10 сами не упомянут |
| **Мелочь** | Коммит `804140e` в тексте говорит «105 `*.test` files», в дереве — **104** (пересчёт `find mysql-test -name '*.test'`), и `CLAUDE.md:57`/disabled-tests-plan уже исправлены на 104. Текст коммита на единицу врёт |
| **Мелочь** | PR body называет «two fixes», включая «serialized native decoder state», но финальный текст коммита `b965de7` честно пишет, что гонка сегодня недостижима и лок поставлен «на всякий случай». Формулировку body стоит смягчить |

Вывод: для инженерного ревью документации достаточно (commit messages + body), **для мержа и
релиза — нет**: нужен один непротиворечивый upgrade-note и правка двух противоречий.

## 5. Риски, feature flag, миграция

### 5.1. Что сломается у пользователей

| Риск | Severity | Кого задевает | Митигация |
|---|---|---|---|
| Несовпадение пары engine/CDC (API 9↔10) | major | только веточные сборки и стенд; релизов API 9 нет | собирать/ставить парой; сообщение в логе уже есть; upgrade-note |
| Сборка под MariaDB 11.4 | **blocker** | всех, кто ставит 11.4-пакет | фикс include; зелёный CI |
| Релиз без 11.4 из-за `allow_partial_release` | major | релиз `v2.0.1-3` | не тегировать при красной 11.4; проверить assets после релиза |
| Связка релиза с `dt-plugin` | major | пару engine+CDC нельзя собрать | см. 5.3 |
| Смена поведения vacuum | minor/major | пользователи с компакцией | это фикс (оценка копии по live-строкам, ошибки не прячутся); гейт «двойной свободный объём» сохранён; данные не мигрируют |
| Dormant-код экспериментов в продукте | minor | оператор, включивший `SET GLOBAL duckdb_cdc_exp_*` | все флаги по умолчанию off; часть механизмов меняет merge, помечать как экспериментальные/неподдерживаемые |
| `RUSAGE_THREAD` в `duckdb_context.h` | nit | не-Linux сборки | `RUSAGE_THREAD` нет в macOS; CI только Linux, build.sh перечисляет osx-цели — если macOS-сборка поддерживается, это сломается; иначе — просто пометить |
| Лицензионные заголовки | nit | репозиторий | `runtime/dt_experiments.{cc,h}`, `runtime/dt_checkpointer_test.cc`, `tools/build-duckdb-variant.sh` без GPL-шапки, тогда как все существующие файлы её имеют |
| `tools/build-duckdb-variant.sh` | nit | автор варианта | usage обещает «engine and a CDC module», собирает только движок; default `/data/cdc-variants` без предупреждения о правах |

### 5.2. Нужен ли feature flag

* Для **экспериментов** — флаги уже есть: 9 sysvar `cdc_exp_*` (все `FALSE` по умолчанию),
  multi-connection merge вообще вырезан из продукта (`DUCKDB_CDC_TEST_HOOKS`), `int_key` —
  startup-only. С этой точки зрения PR безопасен: по умолчанию меняются только два фикса.
* Для **API 10** флаг невозможен и не нужен: это контракт пары, а не runtime-переключатель.
  Раскатка — только «парный релиз/парная установка». Рекомендация: не бэкпортить API 10 в
  релизную ветку отдельно от CDC-релиза.
* Отдельно стоит подумать о флаге/пометке для `duckdb_cdc_exp_*`: сейчас любой оператор может
  включить недозревший механизм через `SET GLOBAL`. Достаточно (а) документации «не для
  продакшена», (б) префикса/варнинга в логе при включении.

### 5.3. Миграция данных

**Не нужна.** В диффе нет изменений формата хранения, каталога или пина DuckDB; `third_parties/duckdb`
не менялся; новые поля — только счётчики в памяти и отчёт. Данные, записанные 2.0.1-2, читаются
2.0.1-3 без конвертации.

«Миграция» здесь другая — **смена пары**:
1. движок и CDC пересобираются/переставляются вместе (точная версия `2.0.1-3`);
2. `dt-plugin` уже требует `ENGINE_VERSION=2.0.1-3` и `ENGINE_RELEASE_TAG=v2.0.1-3`;
3. **но** `engine-release.env` в `dt-plugin@cdc-apply-speed` требует
   `ENGINE_SERVER_VERSION=13.2.2` и качает
   `…/download/v2.0.1-3/mariadb-plugin-duckdb-13.2.2-2.0.1-3+maria~ubu2404_amd64.deb`.
   CI движка на 2026-12-13 собирает пакеты **против 13.2.1** (`mariadb-plugin-duckdb-13.2.1-2.0.1-3…`),
   а 13.2.2 не существует — это же записано в нашем стенде
   (`ansible/group_vars/all.yml:7-11`: «13.2.2 does not exist», `mariadb_version: 13.2.1`).
   Плюс `debian/control:3`: `Depends: mariadb-server (= ${server:Version})`.
   Итог: **если смержить и поставить тег сейчас, `dt-plugin` не сможет скачать/собрать пару** —
   либо 404 по `ENGINE_DEB_URL`, либо `FATAL_ERROR` в его CMake
   (`DUCKDB_ENGINE_SERVER_VERSION != SERVER_VERSION`).
   Это надо чинить в `dt-plugin` (13.2.2 → 13.2.1) **или** ждать релиза 13.2.2 и только тогда
   тегировать движок. Проверить после тега: asset `…-13.2.1-2.0.1-3+maria~ubu2404_amd64.deb`
   существует и `ENGINE_DEB_URL` на него указывает.

## 6. Вердикт

**К мержу не готов — нужны правки.** Код сам по себе аккуратный, конфликтов нет, миграции нет,
эксперименты инертны; блокируют процесс и CI.

### P1 — до мержа

1. **Починить сборку 11.4** (`runtime/dt_native_stage.cc`: `<my_global.h>` перед
   `duckdb_context.h`), перезапустить workflow, добиться зелёных обеих 11.4-задач. Без этого
   мерж кладёт поддерживаемую серию и создаёт риск частичного релиза.
2. **Закрыть draft-гейт автора:** «performance rechecked». Либо приложить замеры и снять draft,
   либо явно решить, что инструментация мержится до выводов по производительности (тогда это
   фиксируется в PR/релиз-ноуте). Сейчас PR формально нельзя мержить: он draft.
3. **Согласовать релизную тройку** engine/CDC/server: исправить `ENGINE_SERVER_VERSION` в
   `dt-plugin` на 13.2.1 (или дождаться 13.2.2), проверить `ENGINE_DEB_URL`, и только после
   зелёного CI ставить тег `v2.0.1-3` (не при `allow_partial_release` с красной 11.4).

### P2 — до или сразу после мержа

4. **Документация:** `docs/architecture.md:64-66` переписать на «release 2.0.1-3, ABI 10»;
   `CLAUDE.md:135` — «The C ABI is 9» → 10; добавить в PR body/release notes абзац upgrade-note
   (пара ставится вместе; при несовпадении движок не загрузится).
5. **Описать новые ручки** (`duckdb_cdc_exp_*`, статус, test-hooks, vector-size вариант) или
   явно объявить их внутренними/неподдерживаемыми — иначе оператор включит их «вслепую».
6. **CI-покрытие:** добавить `dt_checkpointer_test` в `api-contract` (он безсерверный и уже
   проходит локально); желательно — отдельную job с `build.sh -u`, чтобы юнит-тесты вообще
   запускались.

### P3 — по возможности

7. GPL-шапки в четырёх новых файлах.
8. Поправить «105» → 104 в тексте коммита (историю не переписывать — достаточно упомянуть в PR).
9. Смягчить в PR body формулировку про «race fix» (лок защитный, гонка не воспроизведена).
10. `RUSAGE_THREAD` — либо `#ifdef`, либо явно записать, что сборка поддерживается только Linux.
11. `build-duckdb-variant.sh`: usage обещает CDC-модуль, собирает только движок; `/data` по
    умолчанию.
12. `plugin_release_test.py` хардкодит `2.0.1-2` — тест не поймает расхождение `VERSIONS` с
    реальным релизом (не блокер, но ложное чувство защиты).

## Чек-лист «до мержа»

- [ ] `dt_native_stage.cc`: `<my_global.h>` перед `duckdb_context.h`; локально/в CI 11.4 собирается
- [ ] Полный workflow на голове PR зелёный: `api-contract`, `versions`, 6 build-задач (11.4/12.3/13.2 × deb/rpm)
- [ ] MTR 79+3 на всех трёх сериях (11.4 в том числе)
- [ ] `dt_checkpointer_test` собирается и проходит (лучше — в CI)
- [ ] Performance recheck выполнен или явно отложен решением мейнтейнера; draft снят
- [ ] `docs/architecture.md` и `CLAUDE.md` не противоречат `VERSIONS 2.0.1-3` / ABI 10
- [ ] Upgrade-note (пара engine+CDC, поведение при несовпадении) — в PR body и/или release notes
- [ ] Новые `cdc_exp_*`/test-hooks/vector-size описаны или помечены внутренними
- [ ] `dt-plugin@cdc-apply-speed`: `ENGINE_SERVER_VERSION` = реально существующая версия (13.2.1) либо ждём 13.2.2
- [ ] Ветка всё ещё на tip `foundry` (`behind 0`), иначе rebase; `mergeable=MERGEABLE`
- [ ] Ревью мейнтейнера получено (сейчас `reviewDecision` пуст), draft снят
- [ ] Решено, как мержить: merge/rebase, чтобы сохранить подробные commit messages; squash их потеряет

## Чек-лист «после мержа»

- [ ] Поставить тег `v2.0.1-3` на merge-коммит; workflow соберёт пакеты и опубликует release
- [ ] Проверить assets: `…-11.4.14-2.0.1-3…`, `…-12.3.4-2.0.1-3…`, `…-13.2.1-2.0.1-3…` (все три серии, deb/rpm/tgz + sha256)
- [ ] Собрать `dt-plugin@cdc-apply-speed` против выпущенного SDK; прогнать его CI и 64 сценария
- [ ] Проверить, что `engine-release.env` указывает на существующий asset и совпадающую версию сервера
- [ ] Обновить стенд: `ansible/group_vars/all.yml` (`cdc_plugin_version` 2.0.2 → 2.0.1-3, пакет движка, API 10), `docs/measurements-local.md`/`local-stand.md`
- [ ] Пересобрать пару, записать sha256 в `local/artifacts`/`duckdb-pair`, поднять `up.sh --pair`
- [ ] Проверить на живом сервере: `information_schema.PLUGINS` = `2.0.1-3;duckdb-api=10`; в логе нет `incompatible CDC plugin API`
- [ ] Удалить ветки `cdc-apply-speed` (форк и базовый репозиторий) после мержа; задачу закрыть
- [ ] Не смешивать с приватным деревом `fancy-duckdb-engine` (там API 15/2.0.2) — это отдельная линия

## Что проверено и чего нет

Проверено (чтение + локальные прогоны на голове PR):

* `gh`: PR #24, коммиты, файлы, checks, runs/jobs, релизы, ветки, сравнения `master/main/foundry`;
  `dt-plugin@cdc-apply-speed` (`VERSIONS`, `engine-release.env`, `CMakeLists.txt`, `build.yml`).
* `git`: диff `16861160…f32fc83` (24 файла), история `duckdb_plugin_api.h`, теги/релизы,
  отсутствие API в `main`/`master`, `git diff --check` — чисто.
* Локально прогнаны шаги `api-contract`: `plugin_api_test` (`plugin API validation tests passed`),
  `dt_stage_name_test` (`stage table names are unique (120)`), C11-`-fsyntax-only` заголовка,
  `plugin_release_test.py` (2 теста OK).
* Локально собраны и запущены `runtime/dt_checkpointer_test.cc` — `all checks passed` (391 строка).
* Логи CI: упавшие 11.4 (обе), зелёные 12.3/13.2/13.2-rpm, baseline foundry 11.4.

Не проверялось: полная сборка 11.4 локально (нет SDK 11.4 на macOS), живой стенд, CDC-интеграция
(64 сценария), замеры производительности, MTR локально, сборка vector-size варианта.

## Security review: cdc-bench-infra и локальный стенд

> Источник: `docs/reviews/security-review.md`

Дата: 2026-12-14. Ветка: `main` (7 коммитов; на момент разбора рабочее дерево было чистым).
Объект: репозиторий `cdc-bench-infra` и homelab-стенд (MariaDB 13.2.1 + DuckDB + CDC в docker).

Правила, по которым шёл разбор: ничего не запускать на homelab, не коммитить, чужие каталоги не трогать.
Все находки получены чтением файлов и одним локальным экспериментом в `/tmp` (см. S4). На стенде ничего не
запускалось, образы не собирались, `docker` не вызывался.

Предыдущие обзоры (`2026-12-13-pre-bench-review.md`, `bench-harness-review.md`) уже описывали часть проблем
с другой точки зрения: где находка повторяет известную, это сказано явно и указано, что она **не исправлена**.

---

## 1. Сводка

Проверено шесть областей: секреты (логи ansible, argv, env, git, build-контекст, артефакты), права на файлы и
ключи, сеть, SQL-доступы, CI и зависимости. Найдено 22 проблемы: 2 high, 8 medium, 8 low, 4 info.

**Чинить первым (в этом порядке):**

1. **S1** — по умолчанию на AWS TLS собран из публичных тестовых сертификатов MariaDB. Это не шифрование и не
   аутентификация: ключ известен всем, кто скачал пакет `mariadb-test`. При этом вся конструкция `REQUIRE SSL`
   для `duckdb_cdc` и тексты в документации создают впечатление, что канал защищён.
2. **S9** — на реплике `loader` имеет `ALL ON *.*` с тем же паролем, что `app` и `bench`, TLS у реплики нет
   вообще, а порт 13307 опубликован на всех интерфейсах. Один утёкший пароль даёт полный DBA на реплике.
3. **S10** — `bench` на источнике имеет `SELECT ON *.*` (читает `mysql.global_priv` со всеми хешами) плюс
   `BINLOG ADMIN` (`PURGE BINARY LOGS` рвёт позицию CDC) и `RELOAD` (глобальный `FLUSH TABLES WITH READ LOCK`).
4. **S4** — `scripts/check-secrets.sh` не видит `password=<...>` в нижнем регистре (то есть основную форму  <!-- secret-scan: allow: synthetic example in a review report -->
   файлов, которые сам же проект рендерит в `*.cnf`), а когда находит — печатает секрет в лог целиком. Гейт,
   который должен ловить утечки, сам является каналом утечки в GitHub Actions.

### Сводная таблица

Пути сокращены: `common/...`, `mariadb/...`, `bench/...`, `proxysql/...`, `cdc_plugin/...` — это
`ansible/roles/<role>/...`; `ci.yml` — `.github/workflows/ci.yml`; остальные пути — от корня репозитория.

| ID | Severity | Где | Суть |
|---|---|---|---|
| S1 | **high** | `ansible/group_vars/all.yml:76`, `common/tasks/tls.yml:35-61` | TLS по умолчанию = публичные тестовые сертификаты: нет конфиденциальности и нет аутентификации |
| S2 | medium | `ansible/roles/bench/tasks/*.yml`, `proxysql/tasks/verify.yml:34,62`, `local/up.sh:332,345` | пароли БД в argv (`--mysql-password`, `-p`, `-e MYSQL_PWD=...`) → видны в `ps` и в аудите команд |
| S3 | medium | `local/compose.yaml:16-20,35-41,61-63`, нет `local/.dockerignore` | build-контекст уносит `.env`, `secrets.yml`, `runtime/tls/*`, `runtime/proxysql/*` на демон (и по сети при `--context`) |
| S4 | medium | `scripts/check-secrets.sh:132,144-146` | сканер не видит `password=` в нижнем регистре и печатает найденный секрет целиком в лог |  <!-- secret-scan: allow: synthetic example in a review report -->
| S5 | low | `scripts/check-secrets.sh:12-13`, `ci.yml:30` | история git не сканируется, в CI `fetch-depth: 1` → секрет, добавленный и удалённый в одном PR, невидим |
| S6 | low | `deploy/cdc2_lib.sh:1-9`, `deploy/cdcart_deploy.sh:118` | реальные AWS IP, операторский путь в `/tmp` и литеральный `-padmin` в отслеживаемых файлах |
| S7 | low | `mariadb/templates/users.sql.j2` (не используется ни одной задачей) | мёртвый дубль ACL: второй, нигде не используемый список грантов |
| S8 | info | `bench/tasks/setup.yml:41`, `.gitignore:25-28`, закоммиченные `.pyc` | гигиена: `no_log: false`, `results/` не игнорируется, бинарный кэш в индексе |
| S9 | **high** | `local/config/replica-init.sql.tmpl:2-4`, `mariadb/defaults/main.yml:92-95`, `97-replica-base.cnf.j2` | `loader` = `ALL ON *.*` на реплике без TLS, пароль общий с `app`/`bench` |
| S10 | medium | `mariadb/templates/users.sql.j2:9-10`, `local/config/source-init.sql.tmpl:4-5` | `bench`: `SELECT ON *.*` (хеши паролей), `BINLOG ADMIN`, `RELOAD`, `LOCK TABLES` — всё лишнее |
| S11 | low | `common/tasks/tls.yml:69-78,162-171`, `local/up.sh:248-254` | CA-ключ живёт на источнике, создаётся с дефолтным umask; один сертификат на оба контейнера, 3650 дней |
| S12 | medium | `local/compose.yaml:56`, `local/images/mariadb/entrypoint.sh:10-16` | `*.so` из `local/artifacts` копируется в каталог плагинов на каждом старте = исполняемый код из каталога репозитория |
| S13 | low | `common/tasks/tls.yml:52-58,162-171` + `99-cdc-source.cnf.j2:26-28` | ключ `0600 root:root`, а mariadbd работает под `mysql` → SSL не поднимется (уже A2), но «чинить» через 644 нельзя |
| S14 | medium | `local/compose.yaml:26,51,80,81` | все четыре порта (включая admin ProxySQL) на `0.0.0.0`, а `local/README.md:7-8` обещает `127.0.0.1` (повтор L4, не исправлено) |
| S15 | low | `local/config/proxysql.cnf.tmpl:6` | admin слушает `0.0.0.0:6032`, тогда как ansible-роль уже слушает `127.0.0.1` (повтор L14) |
| S16 | info | `97-replica-base.cnf.j2`, `proxysql/defaults/main.yml:17` | у реплики и у ProxySQL нет TLS: трафик `app`/`loader`/`monitor` идёт в открытом виде |
| S17 | medium | `ci.yml:38-47`, `scripts/check-repo.sh:12-13,134-136` | гейт может быть полностью зелёным, не выполнив ни одной содержательной проверки; ansible-синтаксис в CI не проверяется |
| S18 | medium | `ci.yml:28,34,44-47` | сторонние actions по плавающим тегам, `pip install pyyaml` без версии при декларации «no network calls» |
| S19 | low | `proxysql/defaults/main.yml:9`, `cdc_plugin/defaults/main.yml:11`, `common/tasks/repo.yml:13-20`, `local/images/mariadb/Dockerfile:21-23` | `.deb` и ключ репозитория ставятся без проверки контрольной суммы/отпечатка |
| S20 | low | `ansible/requirements.yml:5-14`, `terraform/.gitignore:9-11` | диапазоны `>=1.5.0` без верхней границы и lock-файла; `.terraform.lock.hcl` намеренно не коммитится |
| S21 | info | `local/up.sh:442` | выводит «admin/admin», хотя пароль случайный 32-hex → провоцирует поставить слабый |
| S22 | info | `ansible/roles/bench/files/drain_node.py:73-80` | `sh -c` со склейкой пути и приём произвольных строк в root-конфиг MariaDB |

---

## 2. Секреты

### S1. high — TLS-материал по умолчанию состоит из публичных тестовых сертификатов

**Где.** `ansible/group_vars/all.yml:76` (`common_tls_mode: mariadb_test`), `ansible/roles/common/defaults/main.yml:70,73-76`,
`ansible/roles/common/tasks/tls.yml:11-61`. Тот же режим закреплён в плане: `docs/CDC_APPLY_SPEED_AWS_PLAN.md:41`
(«TLS-сертификаты из `mariadb-test` (`/usr/share/mariadb/mariadb-test/std_data`)»).

**Что не так.** Роль копирует в `/etc/mysql/tls` файлы `cacert.pem`, `server-cert.pem`, `server-key.pem` из пакета
`mariadb-test`. Это тестовый материал MTR, который лежит в публичном дереве MariaDB (`mysql-test/std_data`),
вместе с ключом CA (`cakey.pem`). Значит:

* `server-key.pem` известен любому, кто поставил `mariadb-test` → пассивный перехват трафика расшифровывается;
  свойство «TLS» у канала source→replica равно нулю;
* ключ CA тоже публичный → любой может выпустить сертификат на `cdc-src`, а CDC-клиент, по собственному
  признанию роли (`common/defaults/main.yml:65-66`: «the CDC client verifies the CA chain, not the hostname»),
  проверяет только цепочку → MITM на потоке binlog, то есть подмена применяемых данных и перехват пароля
  `duckdb_cdc`.

**Доказательство.**

* `ansible/group_vars/all.yml:76` — `common_tls_mode: mariadb_test` (значение по умолчанию для **всех** стендов,
  включая AWS; локальный стенд переопределяет его на `provided` в `group_vars/local.yml:21`);
* `common/tasks/tls.yml:35-42` — копирование `cacert.pem` в `ca.pem`, `:44-61` — `server-cert.pem`/`server-key.pem`,
  источник задан в `common/defaults/main.yml:73-76`;
* `mariadb/templates/99-cdc-source.cnf.j2:26-28` подключает эти файлы как `ssl-cert`/`ssl-key`/`ssl-ca`, то есть
  источник действительно поднимает SSL именно на них;
* `mariadb/tasks/verify.yml:25` требует `have_ssl == 'YES'` — проверяется факт TLS, но не его качество;
* публичность материала: `mysql-test/std_data/cacert.pem` и `mysql-test/std_data/cakey.pem` — файлы публичного
  дерева MariaDB (см. ссылки в конце раздела);
* `docs/local-stand.md:339-341` утверждает, что «CDC-клиент проверяет сертификат источника по этому CA» — на AWS
  это утверждение неверно по существу: проверять нечего, CA известен всем.

**Риск.** Защита CDC-канала на AWS — фикция при формально выполненных проверках роли. Опаснее всего то, что
документация и `REQUIRE SSL` создают ложное чувство защищённости: следующий читатель не будет искать MITM.

**Как исправить.**

1. Поставить `common_tls_mode: generate` (режим уже реализован, `tls.yml:63-183`) или `provided` по умолчанию,
   а `mariadb_test` разрешить только явным `-e` для одноразового стенда.
2. Добавить в `mariadb/tasks/source.yml` assert, который падает при `common_tls_mode == 'mariadb_test'`, если
   `cdc_node_role == 'source'` и стенд не помечен как одноразовый (например, `stand_throwaway: true`).
3. Для `duckdb_cdc` заменить `REQUIRE SSL` на `REQUIRE X509` + `REQUIRE ISSUER`/`SUBJECT` (`users.sql.j2:12-13`,
   `mariadb_accounts` в `defaults/main.yml:89-90`) и включить в клиенте плагина проверку имени, а не только цепочки.
4. Записать в `docs/local-stand.md` и `docs/CDC_APPLY_SPEED_AWS_PLAN.md`, что `mariadb_test` — не защита, а
   удобство, и что для любого стенда с внешним трафиком нужен `generate`.

### S2. medium — пароли БД в argv

**Где.**

* `ansible/roles/bench/tasks/prepare.yml:48,72`, `run.yml:49`, `live.yml:49`, `paced.yml:71`, `drain.yml:58` —
  `--mysql-password={{ bench_password }}` в argv sysbench;  <!-- secret-scan: allow: synthetic example in a review report -->
* `ansible/roles/proxysql/tasks/verify.yml:34,62` — `-p{{ proxysql_app_password }}` в argv `mariadb`;
* `local/up.sh:332,345`, `local/status.sh:199,203`, `local/check-routing.sh:26,31` —
  `compose exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD"` (значение уходит в argv CLI `docker compose`).

**Что не так.** Пароль виден в `ps aux`, в `/proc/<pid>/cmdline` и в любом аудите, который логирует командные
строки. Файловых прав, которые защищали бы argv, не существует. На AWS у клиента один пользователь, поэтому там это
теоретически; на homelab-машине и на control host (где гоняются локальные скрипты) это реальный локальный канал.

**Доказательство.** В самом репозитории уже есть правильный образец: `bench/lib/common.sh` (функции
`bench_client_sql`, `bench_proxy_sql`, `bench_sysbench_prepare`/`_run`) передаёт пароль только через env
(`MYSQL_PWD="$X" docker exec -e MYSQL_PWD`), и в argv его нет. Значит проблема
не в отсутствии решения, а в том, что половина кода его не использует. Там же, где пароль всё-таки в argv,
`no_log: true` (`prepare.yml:57`, `verify.yml:42`) прячет его только из вывода Ansible — в `ps` он остаётся.

**Как исправить.** Перевести все `command`-задачи на `--defaults-extra-file` (шаблон уже есть:
`cdc_plugin/tasks/snapshot.yml:81-96` и `proxysql/tasks/apply.yml:2-19`, файлы `0600`), либо передавать пароль через
`environment:` + `MYSQL_PWD` без значения в argv. В локальных скриптах заменить `-e MYSQL_PWD="$X"` на форму из
`bench/lib/common.sh`.

### S3. medium — build-контекст без `.dockerignore` уносит секреты на демон

**Где.** `local/compose.yaml:16-20` (`source`), `:35-41` (`replica`), `:61-63` (`client`) — `context: .`; файла
`local/.dockerignore` не существует (`ls` по репозиторию не находит ни одного `.dockerignore`); `local/up.sh:14,58-64`
и `docs/local-stand.md` описывают запуск с `--context homelab`.

**Что не так.** В контексте лежат `local/.env` (4 пароля), `local/secrets.yml` (те же пароли),
`local/runtime/tls/{ca-key,server-key}.pem`, `local/runtime/proxysql/{proxysql.cnf,apply.sql}` (admin-пароль),
`local/artifacts/*.so`. В слои они не попадают, но целиком уходят демону при каждом `build`, а при
`--context homelab` — ещё и по сети, и остаются в builder-кэше homelab. Это повтор находки L2 предыдущего обзора:
**не исправлено** (`.dockerignore` так и не появился).

**Доказательство.** `local/` содержит ровно эти файлы (`ls -la local`), `.gitignore` их прячет от git, но
docker-контекст `.gitignore` не читает. `local/README.md:45` приглашает запускать `./local/up.sh --context homelab`.

**Как исправить.** `local/.dockerignore`: `.env`, `secrets.yml`, `runtime/`, `artifacts/`, `*.tgz`,
`images/mariadb/duckdb-pair/`; либо сузить контексты до `images/mariadb` и `images/client` и поправить
`dockerfile:`/`COPY` соответственно.

### S4. medium — сканер секретов не видит основную форму пароля и сам печатает секрет

**Где.** `scripts/check-secrets.sh:132` (шаблон `password_literal`), `:144-146` (`redact`), `:126-135` (таблица
шаблонов). Тот же скрипт запускается в CI (`ci.yml:76`) и в pre-commit (`.pre-commit-config.yaml:21-26`).

**Что не так, две независимые проблемы.**

1. Шаблон `password_literal|critical||[A-Za-z0-9_]*(PASSWORD|PASSWD|PWD|SECRET|TOKEN)=["']?[A-Za-z0-9]` объявлен
   **без флага `-i`** и требует `=` сразу после имени. Строка `password=hunter2secret` (именно так выглядит  <!-- secret-scan: allow: synthetic example in a review report -->
   `[client]`-конфиг, который проект сам рендерит: `ansible/roles/bench/templates/source.cnf.j2:5`,
   `replica.cnf.j2:5`, `proxysql/templates/admin.cnf.j2:6`) не детектируется вообще. Ловится только
   `PASSWORD=` в верхнем регистре, что в реальных конфигах встречается редко.  <!-- secret-scan: allow: synthetic example in a review report -->
2. `redact()` маскирует только серии `[A-Za-z0-9+/]{24,}`, а строку режет по 200 символам. Любой секрет короче
   24 символов попадает в вывод **целиком** — то есть в лог GitHub Actions и в вывод pre-commit.

**Доказательство (воспроизводимо).** Скрипт прогнан на синтетическом git-репозитории в `/tmp` (в репозиторий
ничего не писалось):

```
# client.cnf:  [client] / user=bench / password=hunter2secret  <!-- secret-scan: allow: synthetic example in a review report -->
$ bash scripts/check-secrets.sh --path /tmp/secscan --quiet
CRIT  aws.sh:1   [aws_secret_access_key_value] AWS secret access key value: AWS_SECRET_ACCESS_KEY=abcd1234efgh5678  <!-- secret-scan: allow: synthetic example in a review report -->
CRIT  env_list.sh:1   [password_literal] password literal in code or template: BENCH_PASSWORD=hunter2secret  <!-- secret-scan: allow: synthetic example in a review report -->
CRIT  grant.sql:1   [identified_by_literal] ... IDENTIFIED BY 's3cr3tvalue';  <!-- secret-scan: allow: synthetic example in a review report -->
WARN  vars.yml:1   [yaml_password_literal] ... db_password: hunter2yaml  <!-- secret-scan: allow: synthetic example in a review report -->
== check-secrets: 6 file(s) scanned, 3 critical, 1 warning(s) ==
```

Пробелы между колонками в блоке сжаты, тексты строк и вердикты — как в реальном прогоне. Файла `client.cnf`
в выводе нет — при том что именно такой файл проект и создаёт. И три найденных секрета напечатаны открытым
текстом (значение `abcd1234efgh5678` короче 24 символов).

**Риск.** Гейт пропускает ровно тот формат, который проект использует для хранения паролей (`*.cnf` с
`password=`), и, срабатывая, публикует секрет в логе, который читают все, у кого есть доступ к Actions.  <!-- secret-scan: allow: synthetic example in a review report -->
Это худший вариант: ложное «зелено» плюс канал утечки.

**Как исправить.**

* добавить `-i` и разрешить `:`/пробелы вокруг разделителя: `-i` +
  `[A-Za-z0-9_.-]*(password|passwd|pwd|secret|token|api_key)[[:space:]]*[:=][[:space:]]*["']?[^[:space:]"'$]{6,}`;
* заменить стратегию вывода: печатать `<redacted>` вместо значения (совпадение показывать только как
  `***N chars***`), а в отчёте оставлять `path:line` и имя шаблона;
* добавить регрессионные фикстуры (как в этом разделе) в `tests/secrets.sh` — сейчас он лишь оборачивает тот же
  скрипт (`tests/secrets.sh:39-54`) и повторяет его слепоту;
* отдельно прогнать сканер по `local/runtime/*` и `ansible/secrets.yml` вручную с `--include-ignored`, чтобы
  убедиться, что после исправления он их видит.

### S5. low — история git не сканируется, в CI доступен один коммит

**Где.** `scripts/check-secrets.sh:12-13` (честно сказано: «A clean run does not mean the git history is clean»),
`ci.yml:29-31` (`fetch-depth: 1`).

**Что не так.** Секрет, добавленный и удалённый в одном PR (или в одном коммите с последующей правкой),
не оставляет следов ни в дереве, ни в индексе — только в истории, которую CI не получает. Ущерб не в «позорной»
истории, а в том, что после удаления файла значение остаётся валидным: ротация не происходит.

**Как исправить.** Отдельный шаг с `fetch-depth: 0` и `gitleaks detect`/`trufflehog git file://. --only-verified`;
или pre-push hook. В `README`/`scripts/README.md` добавить правило: удаление секрета без ротации — не исправление.

### S6. low — реальные адреса и литеральный пароль в `deploy/`

**Где.** `deploy/cdc2_lib.sh:1-9` (`A=/home/ubuntu/...`, `SRC=54.167.74.151`, `REP=54.80.35.36`, `CLI=44.201.142.29`,
`SRC_PRIV=172.31.94.89`, `REP_PRIV=172.31.86.166`, `PKG_DIR=/tmp/claude-1000/-home-ubuntu-aurora-gg-orthus-...`),
`deploy/cdcart_deploy.sh:118` (`mysql -h127.0.0.1 -P6032 -uadmin -padmin`).

**Что не так.** В отслеживаемых файлах лежат публичные IP прошлых стендов AWS, приватные адреса VPC и
операторский путь с именем внутреннего проекта. Публичные адреса AWS переиспользуются: через месяц они
принадлежат другому аккаунту, и скрипт, запущенный «как раньше», стучится в чужие машины. Литеральный `-padmin`
фиксирует дефолтный пароль админского интерфейса ProxySQL — тот самый, который в `local/up.sh:442` до сих пор
рекламируется как рабочий (S21).

**Как исправить.** `deploy/` и `measure/` помечены как legacy в `docs/infra-review.md` — правильнее всего удалить
или вынести в отдельный архив, заменив адреса на `$SRC`/`$REP`/`$CLI` из окружения. Пароль — только
`--defaults-extra-file`.

### S7. low — мёртвый дубль списка грантов

**Где.** `ansible/roles/mariadb/templates/users.sql.j2` (27 строк `CREATE USER`/`GRANT`) — файл не используется
ни одной задачей: `grep -rn 'users.sql.j2' ansible/` даёт только сам файл. Фактический ACL создаётся из
`mariadb_accounts` (`mariadb/defaults/main.yml:70-96`) через `ansible.mysql.mysql_user` (`tasks/users.yml:13-29`).

**Что не так.** Два источника истины для привилегий. Кто-то правит шаблон (он выглядит «настоящим» и содержит
комментарий «Contains passwords: root-only, 0600»), не видит эффекта и расширяет реальные гранты в defaults,
чтобы «совпало». Для security-ревью это худший класс расхождения: ACL меняется, а шаблон врёт.

**Как исправить.** Удалить шаблон или сделать его единственным источником (рендерить и применять с
`no_log: true`), но не держать оба.

### S8. info — гигиена: `no_log: false`, `results/` вне `.gitignore`, `.pyc` в индексе

* `ansible/roles/bench/tasks/setup.yml:41` — единственное место, где `no_log` явно выключен (`no_log: false`).
  Сейчас задача копирует только скрипты, секретов в ней нет; но если в список `loop` попадёт `.cnf` или `.env`
  с паролем, он попадёт в лог молча.
* `.gitignore:25-28` — есть `artifacts/` и `runs/`, но нет `results/`, хотя `bench_controller_results`
  (`bench/defaults/main.yml:12`) и `collect_controller_results` (`collect/defaults/main.yml:11`) указывают на
  `<repo>/results`, а `bench/tasks/publish.yml:23-29` и `collect/tasks/main.yml:80-88` распаковывают туда
  архивы с удалённых хостов. В `meta.txt` пишется `target=<host>:<port>` (`run.yml:38`), в собранных файлах —
  имена узлов и сетевые счётчики: коммит такого каталога публикует топологию стенда (повтор замечания A13-A18,
  но с точки зрения утечки).
* В индексе лежат `ansible/inventory/__pycache__/from_terraform.cpython-315.pyc` и
  `ansible/roles/bench/files/__pycache__/{drain_node,summarize}.cpython-315.pyc`. Они не исполняются
  (`bench/tasks/setup.yml:33-40` копирует явный список файлов), но это непрозрачные бинарные артефакты в
  репозитории, чья ценность — возможность ревью. Корневой `.gitignore` `__pycache__/` не содержит.

**Как исправить.** Убрать `no_log: false`; добавить `results/` и `__pycache__/` в корневой `.gitignore`;
`git rm -r --cached` для трёх `.pyc`.

---

## 3. Права и SQL-доступы

### S9. high — `loader` с `ALL ON *.*` на реплике: пароль общий, TLS нет, порт наружу

**Где.** `local/config/replica-init.sql.tmpl:2-4` (`loader`@`%`, `GRANT ALL ON *.*`),
`ansible/roles/mariadb/defaults/main.yml:92-95` (то же), `mariadb/templates/users.sql.j2:16-18` (то же),
`ansible/roles/mariadb/templates/97-replica-base.cnf.j2:1-10` (ни одного `ssl-*`),
`ansible/roles/proxysql/defaults/main.yml:17` (`proxysql_have_ssl: false`), `local/compose.yaml:51` (`13307:3306`).

**Что не так.** На реплике `loader` — фактический DBA (`ALL` включает `FILE`, `PROCESS`, `SUPER`-подобные права
и запись в `mysql.*`), при этом:

* пароль `loader` — это тот же `bench_password`, что у `bench` на источнике и у `app` на обоих узлах
  (`defaults/main.yml:73,82,94`; `replica-init.sql.tmpl:2-6`);
* TLS у реплики не настроен вообще, а ProxySQL ходит в бэкенды с `have_ssl=false` → пароль передаётся открытым
  текстом;
* порт 13307 опубликован на всех интерфейсах (S14), то есть подключиться может вся LAN.

**Риск и цепочка.** Пароль `bench_password` записан минимум в четырёх местах на диске
(`bench_workdir/source.cnf`, `replica.cnf` — `bench/tasks/setup.yml:43-59`; `snapshot/source.cnf`,
`snapshot/replica.cnf` — `cdc_plugin/tasks/snapshot.yml:81-113`; `proxysql.cnf` и `apply.sql` —
`proxysql/templates/*`), а также проходит через argv sysbench (S2). Утечка любого из них даёт:
`DROP`/`ALTER` на реплике, чтение `mysql.*`, и — после исправления A2 (`chown root:mysql`, `0640`) —
`LOAD_FILE('/etc/mysql/tls/server-key.pem')`, потому что `FILE` есть, а mysqld этот файл читает. То есть
привилегия `ALL` на реплике обнуляет смысл приватного ключа, если его когда-нибудь добавят.

**Доказательство.** `SHOW GRANTS` для `loader` выводится из `ALL ON *.*`; в репозитории это буквально три
независимых места (`replica-init.sql.tmpl:3`, `users.sql.j2:18`, `defaults/main.yml:95`), и все три совпадают.
`97-replica-base.cnf.j2` не содержит `ssl-cert/ssl-key/ssl-ca`, в отличие от источника (`99-cdc-source.cnf.j2:26-28`);
`mariadb/tasks/verify.yml` проверяет `have_ssl` **только** для источника (`:15-32`), у реплики такой проверки нет —
то есть отсутствие TLS на реплике не замечается.

**Как исправить.**

1. Разделить учётки: `loader` → `INSERT, UPDATE, DELETE, CREATE, DROP, ALTER, INDEX` на `cdc_bench.*` только;
   `FILE`, `PROCESS`, `SUPER` не выдавать.
2. Разные пароли: `bench_password`, `loader_password`, `app_password` (сейчас один на троих).
3. Включить TLS на реплике (`ssl-cert/ssl-key/ssl-ca` в `97-replica-base.cnf.j2`) и `REQUIRE SSL` для всех
   не-root аккаунтов; `proxysql_have_ssl: true` (`proxysql/defaults/main.yml:17`).
4. Добавить в `verify.yml` проверку `have_ssl == 'YES'` для реплики — сейчас её нет.

### S10. medium — привилегии `bench` на источнике шире, чем нужно, и включают чтение системных таблиц

**Где.** `ansible/roles/mariadb/templates/users.sql.j2:9-10`, `ansible/roles/mariadb/defaults/main.yml:83`,
`local/config/source-init.sql.tmpl:4-5`.

**Что не так.** `bench`@`%` получает `BINLOG ADMIN`, `SELECT ON *.*`, `RELOAD`, `LOCK TABLES`, `BINLOG MONITOR`
поверх `ALL ON cdc_bench.*`. Лишнее:

* `SELECT ON *.*` — чтение **всех** баз, включая `mysql.global_priv` с хешами паролей всех учёток (в том числе
  root); sysbench читает только `cdc_bench`;
* `BINLOG ADMIN` — `PURGE BINARY LOGS`, то есть возможность снести бинарные логи, на которые опирается CDC:
  поток встаёт, позиция теряется, восстановление — переснимок;
* `RELOAD` — `FLUSH TABLES WITH READ LOCK`, глобальный стоп записи на всём сервере во время чужого замера;
* `LOCK TABLES` — не используется ни одним сценарием роли.

**Доказательство.** Позиция binlog снимается **не** этим пользователем, а root по unix-socket:
`cdc_plugin/tasks/position.yml:40-53` (`login_user: root`, `login_unix_socket`). `SHOW MASTER STATUS` для CDC
делает плагин под `duckdb_cdc` с `REPLICATION SLAVE` (`users.sql.j2:14`). Значит `BENCH` не нужен ни один из
четырёх глобальных грантов.

**Как исправить.** Оставить `GRANT ALL ON cdc_bench.*`; если понадобится лаг — `REPLICATION CLIENT` (минимально
достаточный для `SHOW MASTER STATUS`/`SHOW REPLICA STATUS`). Убрать `BINLOG ADMIN`, `RELOAD`, `LOCK TABLES`,
`SELECT ON *.*` из обоих мест (шаблон роли — и синхронно `local/config/source-init.sql.tmpl`, иначе стенды
разъедутся).

### S11. low — CA-ключ живёт на источнике, создаётся до `chmod`, один сертификат на оба контейнера

**Где.** `ansible/roles/common/tasks/tls.yml:69-78` (`openssl genrsa -out ca-key.pem` — файл создаётся с umask
процесса, `chmod 0600` идёт позже, в `:162-171`), `local/up.sh:242-258` (`umask 077` есть, но `-days 3650` и
один сертификат на `source`, `replica`, `cdc-src`, `localhost`, `127.0.0.1` монтируется в **оба** контейнера).

**Что не так.** (а) Между созданием ключа CA и `chmod 0600` есть окно, в котором `/etc/mysql/tls` (0755,
`tls.yml:4-8`) содержит world-readable `ca-key.pem`; (б) ключ CA остаётся на источнике навсегда (3650 дней) и
не нужен ни mariadbd, ни CDC-клиенту — он нужен только для подписи; кто его прочитает, тот выпустит сертификат
на `cdc-src` и встанет в середину канала; (в) реплика предъявляет сертификат с CN `source` — компромисс одного
контейнера даёт возможность выдать себя за другой.

**Как исправить.** `umask 077` в начале блока `generate`; подписывать и **удалять** `ca-key.pem` с хоста после
выпуска (`shred -u`), хранить его только на control host; отдельные сертификаты для source и replica с
правильными CN/SAN; срок 90-365 дней вместо 3650; зафиксировать процедуру ротации в README.

### S12. medium — `*.so` из `local/artifacts` копируется в каталог плагинов при каждом старте

**Где.** `local/compose.yaml:56` (`./artifacts:/opt/cdc-artifacts:ro`),
`local/images/mariadb/entrypoint.sh:10-16` (`for artifact in /opt/cdc-artifacts/*.so; cp -f ... $PLUGIN_DIR`),
`local/up.sh:137-156` (только предупреждение, и только в режиме `--pair`).

**Что не так.** Любой `.so`, положенный в `local/artifacts`, попадает в `/usr/lib/mysql/plugin/` и будет загружен
mariadbd (для `duckdb_cdc.so` это прямо прописано в `plugin-load-add`, `cdc_plugin/templates/z90-duckdb-cdc.cnf.j2:4`).
То есть каталог внутри git-чекаута является точкой доставки исполняемого кода в контейнер БД, который видит
датадир и TLS-материал. Проверка целостности выключена по умолчанию: `cdc_plugin_so_sha256: ""`
(`cdc_plugin/defaults/main.yml:8`), а `up.sh:363-420` сравнивает sha только с локальной сборкой пары.

**Риск.** Не «удалённый взлом», а расширение поверхности: любой процесс/скрипт/CI, который может писать в
рабочее дерево (а `local/artifacts` не в `.gitignore`-исключениях для инструментов, наоборот — это ожидаемое
место для артефактов), получает исполнение кода от root внутри контейнера при следующем `up.sh`.

**Как исправить.** Проверять sha256 перед копированием и **отказываться** стартовать при несовпадении
(`cdc_plugin_so_sha256` уже есть — сделать его обязательным для копии из `artifacts`); печатать список
скопированного в лог старта; в режиме `analytics` не копировать ничего.

### S13. low — ключ TLS `0600 root:root` при mariadbd под `mysql`, и почему нельзя «починить» через 644

**Где.** `ansible/roles/common/tasks/tls.yml:52-58` (тестовый режим, `mode: "0600"`), `:162-171` (сгенерированный),
`mariadb/templates/99-cdc-source.cnf.j2:26-28`.

**Что не так.** Это уже описано как блокер A2 в предыдущем обзоре (`2026-12-13-pre-bench-review.md:98,146-148`):
`mariadbd` работает под `mysql`, не может прочитать `server-key.pem`, `have_ssl` не поднимается, и
`REQUIRE SSL` у `duckdb_cdc` делает учётку неподключаемой. Здесь важно другое: **очевидное исправление
(chmod 644) переводит A2 в S1** — ключ станет читаемым всем, а в режиме `mariadb_test` он и так публичный.
Правильный фикс ровно один: `owner: root, group: mysql, mode: "0640"`, как уже сделано в
`local/images/mariadb/entrypoint.sh:21-23`.

**Как исправить.** Повторить `root:mysql 0640` в роли (и не забыть, что `FILE`-привилегии тогда становятся
опасны — см. S9).

---

## 4. Сеть

### S14. medium — все порты опубликованы на всех интерфейсах, документация обещает loopback

**Где.** `local/compose.yaml:26` (`"13306:3306"`), `:51` (`"13307:3306"`), `:80` (`"16032:6032"`),
`:81` (`"16033:6033"`). `local/README.md:7-8` при этом пишет `127.0.0.1:13306` / `127.0.0.1:13307`.

**Что не так.** В docker короткая форма `"13306:3306"` означает bind на `0.0.0.0`: порты видны всей локальной
сети. Наружу уезжают: MariaDB source (`bench` с `SELECT ON *.*`, S10), MariaDB replica (`loader` = DBA, S9) и,**
самое неприятное,** admin-интерфейс ProxySQL — полный контроль над маршрутизацией, `stats_mysql_query_digest`
(текст всех запросов приложения) и таблица `mysql_users` с паролями. Плюс сам `local/README.md:12` перечисляет
«порты наружу», но не связывает это с риском.

**Доказательство.** `local/README.md:7-8` против `compose.yaml:26,51`; `docs/local-stand.md:38-41` уже признаёт
проблему текстом («в compose порты опубликованы без адреса … на homelab с публичным интерфейсом это надо
закрывать файрволом») — то есть опасность осознана, но не устранена. Это повтор L4 предыдущего обзора:
**не исправлено**.

**Как исправить.** `127.0.0.1:13306:3306` и так далее (контейнеры друг с другом общаются по сети `cdc-bench-net`,
публикация нужна только для отладки с хоста). Если нужен доступ с другой машины — через ssh-туннель, а не
публикацией. Отдельно: закрыть 16032 административным ACL ProxySQL (`admin_variables.mysql_ifaces` уже
ограничивается в ansible-роли, см. S15).

### S15. low — локальный шаблон ProxySQL слушает `0.0.0.0:6032`

**Где.** `local/config/proxysql.cnf.tmpl:6` (`mysql_ifaces="0.0.0.0:6032"`) против
`ansible/roles/proxysql/templates/proxysql.cnf.j2:7` (`127.0.0.1`).

**Что не так.** Внутри bridge-сети admin-интерфейс должен быть доступен только `localhost` контейнера
(так делает роль); локальный стенд расширяет его на всю сеть контейнеров, а через публикацию 16032 (S14) — и
на LAN. Повтор L14, не исправлено.

**Как исправить.** Скопировать значение из роли: `mysql_ifaces="127.0.0.1:6032"`.

### S16. info — у реплики и ProxySQL нет TLS

**Где.** `ansible/roles/mariadb/templates/97-replica-base.cnf.j2:1-10` (нет `ssl-*`),
`ansible/roles/proxysql/defaults/main.yml:17` (`proxysql_have_ssl: false`),
`local/config/proxysql.cnf.tmpl:16` (`have_ssl=false`).

**Что не так.** TLS есть только на источнике. Трафик `app`→ProxySQL→реплика, `monitor`→бэкенды и загрузка
снимка (`loader`) идут открытым текстом: пароли и данные видны любому, кто может слушать трафик. На AWS это
внутри VPC и одного security group, на homelab — внутри bridge-сети (пока S14 не исправлен — и в LAN).
Само по себе не критично, но вместе с S9/S14 складывается в «пароль DBA в открытом виде по сети».

**Как исправить.** Включить TLS на реплике и `have_ssl=true` в ProxySQL (после S1 — на нормальном CA),
`REQUIRE SSL` для не-root аккаунтов.

---

## 5. CI

### S17. medium — гейт может быть зелёным, не выполнив ни одной содержательной проверки

**Где.** `.github/workflows/ci.yml:38-47`, `scripts/check-repo.sh:12-13` («A missing tool is reported as SKIP
and never fails the run»), `:131-136` (нет `ansible-playbook` → SKIP), `:196-201` (нет PyYAML → SKIP),
`ci.yml:60-73` (нет shellcheck → SKIP).

**Что не так.** `ubuntu-latest` не содержит `ansible`, поэтому `check_ansible` в CI **всегда** пропускается —
синтаксис плейбуков и ролей в CI не проверяется никогда, при том что `ansible`-часть и есть основная логика
стенда. Если `pip install pyyaml` не удался (шаг `:38-47` заканчивается `|| echo 'INFO: ...'`) — пропускается и
yaml. Остаются shellcheck (не для всех файлов) и markdown. То есть «зелёный CI» может означать «ничего не
проверено», а комментарий в шапке (`ci.yml:1-2`: «Cheap, offline gate») читается как обещание проверки.

**Доказательство.** Три независимых SKIP-ветки, каждая из которых возвращает `0`: `check-repo.sh:134-136`,
`:198-201`, `ci.yml:68-71`. Ни одна не влияет на `FAILED`/exit code.

**Как исправить.** Ставить `ansible-core` закреплённой версии и коллекции из `requirements.yml`; в CI включить
режим «SKIP = FAIL» (`--strict-skips`), оставив мягкий режим только для локальной разработки; убрать
`|| echo`-фолбэк, чтобы отсутствие PyYAML валило сборку.

### S18. medium — сторонние actions по плавающим тегам и установка из PyPI без версии

**Где.** `ci.yml:28` (`actions/checkout@v4`), `:34` (`hashicorp/setup-terraform@v3`), `:44-47`
(`python3 -m pip install ... pyyaml`, без версии, с `--break-system-packages`).

**Что не так.** Тег — не иммутабельная ссылка: `v4`/`v3` можно перевесить на другой коммит, и тогда код
третьей стороны исполняется с `GITHUB_TOKEN` (пусть и `contents: read`) до шага сканирования секретов
(`:75-76`) — то есть может править файлы в рабочем дереве и влиять на результат проверки. `pip install pyyaml`
без версии ставит то, что отдаст PyPI в момент запуска, и прямо противоречит комментарию `ci.yml:1-2`
(«no network calls except the action downloads themselves»).

**Что хорошо и подтвердилось:** `permissions: contents: read` (`:15-16`), `persist-credentials: false` (`:31`),
`pull_request` вместо `pull_request_target` (`:8`), секретов в workflow нет вообще:
`grep -n 'secrets\.' .github/workflows/ci.yml` даёт пустой вывод. Это стоит сохранить.

**Как исправить.** Пинить actions на commit SHA с комментарием версии; `pyyaml==6.0.2` (или
`pip install --require-hashes -r requirements-ci.txt`); сканирование секретов — первым шагом, до любых установок.

### S5 (повторно)

История git не сканируется, `fetch-depth: 1` — см. раздел 2.

---

## 6. Зависимости и целостность артефактов

### S19. low — `.deb` и ключ репозитория без проверки контрольной суммы/отпечатка

**Где.** `ansible/roles/proxysql/defaults/main.yml:9` (`proxysql_deb_sha256: ""`) → `proxysql/tasks/install.yml:14-26`;
`ansible/roles/cdc_plugin/defaults/main.yml:11` (`cdc_plugin_deb_sha256: ""`) → `cdc_plugin/tasks/install.yml:69-81`;
`ansible/roles/common/tasks/repo.yml:13-20` и `local/images/mariadb/Dockerfile:21-24` (ключ MariaDB скачивается
по HTTPS и импортируется без сверки отпечатка).

**Что не так.** `checksum:` подставляется только если переменная непустая (`install.yml:18`:
`... if proxysql_deb_sha256 | length > 0 else omit`) — по умолчанию проверки нет. `.deb` ставится как root.
Ключ apt ставится «доверяя URL»: компромисс mariadb.org даёт возможность подписать произвольные пакеты,
которые роль поставит на все узлы. Для сравнения: версии самих MariaDB-пакетов закреплены точно
(`group_vars/all.yml:10-11`, `mariadb/tasks/install.yml:20-30`) — это сделано правильно.

**Как исправить.** Вписать sha256 обоих `.deb` в defaults и сделать пустое значение ошибкой в production-плейбуках;
сверять отпечаток ключа MariaDB (`gpg --show-keys --with-fingerprint`) с опубликованным в документации;
для Dockerfile — `ARG` с ожидаемым отпечатком.

### S20. low — нет lock-файлов: диапазоны Ansible-коллекций и провайдера Terraform

**Где.** `ansible/requirements.yml:5-14` (`ansible.posix >=1.5.0`, `community.docker >=3.8.0`,
`community.general >=8.0.0`, `community.mysql >=3.9.0,<6.0.0`, `ansible.mysql >=5.0.0,<6.0.0`);
`terraform/.gitignore:9-11` — `.terraform.lock.hcl` игнорируется намеренно, диапазон провайдера
`~> 5.40` (`terraform/modules/bench-cluster/versions.tf:7`).

**Что не так.** Коллекции без верхних границ: мажорное обновление `community.general` меняет поведение модулей
(`community.general.archive` используется в `bench/tasks/publish.yml:3-7` и `collect/tasks/main.yml:55-59`),
и один и тот же коммит даёт разные результаты у разных людей. Для Terraform отказ от lock-файла означает, что
сборка провайдера не закреплена: `terraform init` на другой машине поставит другой бинарник в пределах
`~>5.40`. Это не уязвимость сама по себе, но это отсутствие воспроизводимости ровно там, где числа замеров
привязаны к версии пакета.

**Как исправить.** Зафиксировать коллекции точными версиями (или `requirements.lock.yml`, который CI ставит
как есть); коммитить `.terraform.lock.hcl` по env (в `terraform/.gitignore:9-10` комментарий объясняет отказ,
но аргумент «четыре копии» слабее, чем потеря pinning).

---

## 7. Прочее

### S21. info — `up.sh` печатает неверный пароль админки

**Где.** `local/up.sh:442`:
`"ProxySQL 3.0.13  127.0.0.1:16033  admin 16032 (admin/admin from local/.env)"`, при том что пароль —
`openssl rand -hex 16` (`up.sh:181`), то есть заведомо не `admin`.

**Риск.** Читатель либо решит, что пароль сломан, либо (хуже) приведёт `.env` к `admin/admin`, чтобы
соответствовать подсказке, — и админский интерфейс ProxySQL, опубликованный на LAN (S14), получит дефолтный пароль.

**Как исправить.** `admin 16032, пароль в local/.env (PROXYSQL_ADMIN_PASSWORD)`; значение не печатать.

### S22. info — `sh -c` и приём произвольных строк в root-конфиг в `drain_node.py`

**Где.** `ansible/roles/bench/files/drain_node.py:80` (`run(["sh", "-c", "cat " + args.datadir + ...])`),
`:73-77` (`cnf_lines.extend(line for line in args.extra_cnf.split(";"))` — пишется в `/etc/mysql/mariadb.conf.d/`)
при запуске от root (`bench/tasks/drain.yml:148-168`, `delegate_to: replica`).

**Что не так.** Путь склеивается в shell-команду без кавычек, а `bench_drain_extra_cnf` (`bench/defaults/main.yml:46`)
попадает в конфиг mysqld построчно. Оба входа приходят из ansible-переменных, то есть это не сетевой вектор, но
это root-примитив: опечатка или подставленное значение (`-e bench_drain_extra_cnf='...;plugin-load-add=/tmp/x.so'`)
даёт загрузку произвольного плагина или выполнение команды.

**Как исправить.** `subprocess.run(["cat", ...])` без `sh -c`; валидировать `--extra-cnf` регуляркой
`^[a-z0-9-]+=[A-Za-z0-9._/-]+$` и падать на несоответствии.

---

## 8. Что проверено и подтвердилось

Это не «всё хорошо», а «здесь проблемы не нашлось» — с указанием, чем проверено.

**Секреты в git.** История чистая: 7 коммитов, `git log --all --diff-filter=A --name-only` по маскам
`*.pem|*.key|*.env|secrets|id_rsa|*.tfstate|*.p12` даёт только `ansible/secrets.example.yml`, `local/.env.example`,
`ansible/playbooks/_secrets.yml` (промпты) и сам сканер — ни одного файла с реальным материалом; блоков
`BEGIN ... PRIVATE KEY` в истории нет (`git log --all -S`). `.env` и `secrets.yml` в рабочем дереве имеют режим
`0600` и оба в `.gitignore` (`local/.gitignore:1-6`, корневой `.gitignore:10-23`).

**Права в рабочем дереве.** `local/` — `755`, но секретные файлы `600`: `local/.env`, `local/secrets.yml`,
`local/runtime/tls/{ca-key,server-key}.pem`, `local/runtime/config/*.cnf`, `local/runtime/init/*.sql`,
`local/runtime/proxysql/*`; каталог `local/runtime` — `700`, `local/runtime/tls` — `700`; публичные
`ca.pem`/`server-cert.pem` — `644`. Для локального стенда это корректная модель (проверено `ls -la`/`stat`).

**Секреты не попадают в контейнеры через compose.** Пароли не фигурируют в `compose.yaml` вообще: в контейнеры
уходят только `MARIADB_VERSION`/`MARIADB_PACKAGE_VERSION`/`DUCKDB_PLUGIN_PACKAGE_VERSION` (`compose.yaml:10-12,42-45`),
а пароли приходят через файлы, смонтированные как `ro`, и через init-SQL, поданный на stdin
(`up.sh:325-327`). Это правильный выбор: в `docker inspect` и в env контейнера паролей нет.

**Ansible не печатает секреты.** `playbooks/_secrets.yml:14-30` — `vars_prompt` с `private: true`;
`set_fact` с `no_log: true` (`:46-52`); `assert` с `quiet: true` и текстом без значений (`:32-44`).
Шаблоны и копии с паролями закрыты `no_log: true`: `cdc_plugin/tasks/configure.yml:9`, `position.yml:7,24`,
`snapshot.yml:93,110`, `bench/tasks/setup.yml:50,59`, `proxysql/tasks/apply.yml:9,19,25,36`,
`mariadb/tasks/users.yml:29`. Обязательные переменные проверяются на длину (`_secrets.yml:34-38`).
В `ansible.cfg` нет `log_path`, поэтому файлового лога прогона с секретами не создаётся.

**Terraform: входящий трафик закрыт.** `terraform/modules/bench-cluster/main.tf:47-56` — SSH только из
`var.ssh_cidrs`; `:58-63` — всё только между узлами кластера; `0.0.0.0/0` отклоняется валидацией
(`variables.tf:46-55`).
IMDSv2 обязателен (`main.tf:82-85`). `ssh_cidrs` и `key_name` без дефолтов (`variables.tf:37,27`) — то есть
«открыть всем» нельзя по ошибке. Egress `0.0.0.0/0 -1` (`main.tf:65-70`) — единственное послабление, для
стенда оправдано (пакеты, NTP), но стоит помнить: из узла можно ходить куда угодно.

**CI: нет секретов и нет лишних прав.** `grep -n 'secrets\.' .github/workflows/ci.yml` — пусто;
`permissions: contents: read` (`ci.yml:15-16`); `persist-credentials: false` (`:31`); `pull_request` без
`_target` (`:8`); `concurrency` с `cancel-in-progress` (`:11-13`). Workflow ничего не публикует и не трогает
AWS (в шапке это заявлено, и это правда).

**Инструменты проверки.** `scripts/check-secrets.sh` сканирует и дерево, и индекс (`:279-285`), пишет во
`mktemp -d` с `trap` на удаление (`:107-111`), пропускает бинарники (`-I`), симлинки на каталоги отсекает
тест `-f` (`:251`),
`--path` не даёт случайно просканировать не тот каталог. `scripts/check-repo.sh` — `mktemp` + `trap`,
`terraform fmt -check`, `docker compose config -q`, markdown-баланс. Форма подачи (`SKIP` вместо `FAIL`) —
проблема (S17), но сам код аккуратный.

**Плейсхолдеры вместо значений.** `ansible/secrets.example.yml:8-11`, `local/.env.example:6-9`,
`local/config/*.tmpl` (`__BENCH_PASSWORD__` и т. п.) — везде явные заглушки, ни одного рабочего пароля.

**`local/config/proxysql-apply.sql.tmpl` и `runtime/proxysql/apply.sql`** содержат пароли, но рендерятся с
`chmod 600` (`up.sh:260-267`) и подаются на stdin, а не в argv (`up.sh:344-346`) — кроме `MYSQL_PWD` в argv
самого `docker compose exec` (это S2).

---

## 9. Как воспроизвести ключевые проверки

```bash
# 1. S4: сканер и его слепота (ничего не пишет в репозиторий)
rm -rf /tmp/secscan && mkdir -p /tmp/secscan && cd /tmp/secscan && git init -q .
printf '[client]\nuser=bench\npassword=hunter2secret\n' > client.cnf  <!-- secret-scan: allow: synthetic example in a review report -->
printf 'AWS_SECRET_ACCESS_KEY=abcd1234efgh5678\n' > aws.sh  <!-- secret-scan: allow: synthetic example in a review report -->
git add -A && git commit -qm t
bash <repo>/scripts/check-secrets.sh --path /tmp/secscan --quiet
# client.cnf не будет найден; aws.sh будет напечатан вместе со значением
```

```bash
# 2. S10 / S9: что именно выдано
grep -n 'GRANT' ansible/roles/mariadb/templates/users.sql.j2
grep -n 'GRANT' local/config/source-init.sql.tmpl local/config/replica-init.sql.tmpl
grep -n 'priv:' ansible/roles/mariadb/defaults/main.yml

# 3. S14: что опубликовано и на каком адресе
grep -nE '^\s+- "[0-9]+:' local/compose.yaml
grep -n '127.0.0.1' local/README.md

# 4. S1: откуда берутся сертификаты
grep -n 'common_tls' ansible/group_vars/all.yml ansible/roles/common/defaults/main.yml
grep -n 'std_data\|mariadb_test' docs/CDC_APPLY_SPEED_AWS_PLAN.md ansible/roles/common/tasks/tls.yml

# 5. S17/S18: из чего состоит CI
grep -n 'SKIP\|skipped' scripts/check-repo.sh
grep -n 'uses:\|pip install' .github/workflows/ci.yml
```

---

## 10. Ограничения этого обзора

* На homelab ничего не запускалось (запрет задания). Выводы о сети и правах сделаны по файлам конфигурации,
  а не по `ss -ltnp`/`SHOW GRANTS` на живом стенде: расхождение возможно, если стенд поднят со старым
  `runtime/` (он генерируется `up.sh`, а не ansible).
* Образы не собирались и `docker` не вызывался, поэтому реальное содержимое `/etc/mysql/tls` в контейнере и
  фактический `have_ssl` не проверены.
* Наличие/имена файлов в пакете `mariadb-test` (`/usr/share/mariadb/mariadb-test/std_data`) взяты из
  `common/defaults/main.yml:73-76` и `docs/CDC_APPLY_SPEED_AWS_PLAN.md:41`; пакет 13.2.1 на этой машине не
  установлен. Проверить на узле: `ls /usr/share/mariadb/mariadb-test/std_data | head` и
  `openssl x509 -in .../server-cert.pem -noout -subject`. Публичность тестового материала от версии не зависит.
* Kubernetes/облачные IAM-политики, AWS-ключи и состояние `~/.aws` не проверялись — вне репозитория.
* Проверялись только файлы в `main`; PR-ветки и `git stash` не смотрелись.
* Номера строк — по состоянию на момент разбора. `bench/lib/common.sh` в это время правил другой агент
  (в рабочем дереве он изменён), поэтому там я ссылаюсь на имена функций, а не на строки.

---

## Ссылки

* `mysql-test/std_data/cacert.pem` и `cakey.pem` в публичном дереве MariaDB:
  <https://github.com/oOKnops/mariadb-server/blob/main/mysql-test/std_data/cacert.pem>,
  <https://github.com/FebArch/mariadb-server/blob/main/mysql-test/std_data/cakey.pem>
* MariaDB: включение TLS (`ssl_cert`/`ssl_key`/`ssl_ca`):
  <https://mariadb.com/docs/server/security/encryption/data-in-transit-encryption/data-in-transit-encryption-enabling-tls-on-mariadb-server>
* MariaDB: `REQUIRE X509`/`ISSUER`/`SUBJECT` для учётных записей:
  <https://mariadb.com/kb/en/account-management-sql-commands/>

## Terraform: ревью

> Источник: `docs/reviews/terraform-review.md`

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
