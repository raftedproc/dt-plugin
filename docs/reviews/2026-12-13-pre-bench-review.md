# Ревью инфраструктуры перед замерами (pre-bench)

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
