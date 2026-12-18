# Ansible: стенд CDC / MariaDB 13.2.1 / DuckDB

Роли описывают один и тот же стенд для AWS и для homelab:

* `source` — MariaDB 13.2.1 с ROW/FULL/CRC32 binlog;
* `replica` — MariaDB 13.2.1 + DuckDB engine + `duckdb_cdc.so`;
* `client` — sysbench, mariadb-client, ProxySQL и сбор метрик.

Один и тот же набор ролей применяется к EC2 (SSH) и к Docker-контейнерам
homelab (плагин `community.docker.docker`). Отличаются только инвентарь и
переменные группы `local`.

## Структура

```
ansible/
  ansible.cfg
  requirements.yml
  .ansible-lint
  group_vars/all.yml          # общие версии и параметры
  group_vars/{source,replica,client,local}.yml
  inventories/aws/            # hosts.yml создаётся из terraform output
  inventories/local/          # Docker-контейнеры, создаются local/up.sh
  inventories/test/           # только для --syntax-check, не для запуска
  inventory/from_terraform.py # генератор инвентаря
  playbooks/                  # реальные плейбуки
  site.yml, engine.yml, ...   # тонкие обёртки для запуска из корня
  roles/
```

`playbooks/roles` и `playbooks/group_vars` — симлинки на `../roles` и
`../group_vars`: так плейбуки находят роли и переменные и при запуске из
корня репозитория, и из каталога `ansible/`.

## Быстрый старт

```bash
# один раз на control-хосте
ansible-galaxy collection install -r ansible/requirements.yml

# локальный Docker-стенд (см. local/README.md)
./local/up.sh

ANSIBLE_CONFIG=ansible/ansible.cfg \
  ansible-playbook -i ansible/inventories/local/hosts.yml \
  ansible/playbooks/local.yml

# AWS: сгенерировать инвентарь из terraform output
python3 ansible/inventory/from_terraform.py --env one-node

ANSIBLE_CONFIG=ansible/ansible.cfg \
  ansible-playbook -i ansible/inventories/aws/hosts.yml \
  ansible/playbooks/site.yml -e @ansible/secrets.yml
```

Тот же цикл одной обёрткой (preflight без вызовов AWS, `terraform apply`,
инвентарь, `site.yml`, замеры, `destroy`) — `bench/aws/stand.sh SHAPE WS …`,
порядок и длительности в [bench.md](../docs/bench.md) §7.

`ANSIBLE_CONFIG` нужен, чтобы подхватились `roles_path`, `stdout_callback`
и настройки SSH из `ansible/ansible.cfg`. Без него работают обёртки в
корне `ansible/`, потому что роли находятся через симлинк.

## Секреты

Паролей по умолчанию в ролях нет. `playbooks/_secrets.yml` либо спрашивает
их интерактивно (`vars_prompt`), либо принимает из `-e @ansible/secrets.yml`
или из ansible-vault. Пример: `ansible/secrets.example.yml`; реальные файлы
(`secrets.yml`, `*.vault.yml`, `*.pem`, `*.key`, `.env`) в `.gitignore`.

Пароли нужны как минимум: `bench_password`, `cdc_password`,
`monitor_password`, `proxy_admin_password`. `--check` **не** отключает
`vars_prompt`: Ansible спрашивает пароли и в check mode (проверено на
ansible-core 2.20.5), а при неинтерактивном stdin подставляет пустой
`default` и пишет «Not prompting as we are not in interactive mode».
Поэтому для `--check` в терминале секреты передавайте файлом:
`-e @ansible/secrets.yml` — assert на длину пароля в check mode пропускается.

## Инвентарь

`inventory/from_terraform.py` запускается из корня репозитория и вызывает
`terraform -chdir=terraform/envs/<env> output -json` (или `--workspace`).
Он предпочитает выход `ansible_hosts_yml` и пишет
`ansible/inventories/aws/hosts.yml`; `--stdout` печатает YAML, не записывая
файл. Если output ещё не появился, скрипт падает с понятной ошибкой, а не
создаёт пустой инвентарь.

Группы проверяются по разобранному YAML (`yaml.safe_load`), поэтому форма
`yamlencode` с кавычками (`"source":`) принимается; без PyYAML остаётся
текстовая проверка, которая тоже понимает кавычки.

Группы: `source` (один хост), `replica` (один), `client` (один).
IP-адреса нигде не захардкожены: `group_vars/all.yml` берёт
`private_ip`/`ansible_host` из `hostvars`.

Локальный инвентарь `inventories/local/hosts.yml` адресует **дефолтный**
compose-проект: `ansible_host` и `mariadb_container_name` —
`cdc-bench-source`, `cdc-bench-replica`, `cdc-bench-client`. Если стенд
поднят с `local/up.sh --name X`, скопируйте инвентарь и замените эти имена
на `X-source` и т. д. — иначе Ansible пойдёт в контейнеры чужого проекта или
не найдёт их.

Readiness-проба MariaDB (`healthcheck.sh`) запекается в свой образ, поэтому
после выкатки новых `local/images/*` образ надо пересобрать (`./local/up.sh`
без `--no-build`; с `--no-build` останется старая проба). Проба ProxySQL
(`config/proxysql-healthcheck.sh`) не запекается: она монтируется в контейнер
из `local/config/`, и достаточно обновить файл на демоне — пересборки нет.

## Плейбуки и теги

| Плейбук | Что делает | Теги |
|---|---|---|
| `site.yml` | common + source + replica + engine + CDC + fixture + snapshot + ProxySQL | `common,mariadb,engine,cdc,bench,proxysql,collect` |
| `engine.yml` | только replica: common, MariaDB, DuckDB engine | `common,mariadb,engine` |
| `cdc.yml` | source/replica + CDC, snapshot и enable | `common,mariadb,cdc` |
| `bench.yml` | подготовка/прогон sysbench, live/paced/drain, сбор | `bench,collect` |
| `teardown.yml` | остановить CDC/сервисы и удалить конфиги стенда | `teardown` |
| `local.yml` | те же роли для Docker-контейнеров | `common,mariadb,engine,cdc,bench` (на задачах ролей) |

У `local.yml` тегов на плейях нет: они стоят на задачах ролей
(`common`, `mariadb`, `engine`, `cdc`, `bench`), поэтому `--tags cdc`
отрабатывает CDC-задачи, но не гейт первого плея — его три задачи помечены
`always` и выполняются при любой выборке тегов. `ansible-playbook … local.yml
--list-tags` показывает фактический набор.

Порядок `site.yml`: common → source → replica (mariadb, engine, cdc) →
sysbench fixture → initial snapshot/CDC → ProxySQL с проверкой правила →
опциональный live. ProxySQL проверяется после snapshot, иначе отчётный
запрос уходит на пустую реплику.

`site_prepare_data=false` пропускает 80M-строчную фикстуру, snapshot и
проверку правила (ProxySQL всё равно ставится). `site_run_bench=true`
включает live-прогон и сбор метрик.

`site_prepare_data=false` не выключает уже работающий поток: плэй реплики
только рендерит конфиг CDC (`cdc_plugin_manage_switch: false`), а первый
запуск и остановку потока делает только snapshot-плей. Поэтому повторный
`site.yml` не даёт пары OFF/ON и не останавливает CDC на стенде, который
просто провижинится заново.

Конфиг запускает сервер с `duckdb-cdc-enabled=OFF`, поэтому после любого
рестарта MariaDB поток выключен. Плей реплики (`site.yml`, `demo.yml`,
`engine.yml`, в том числе с `--tags`) сам включает его обратно, если поток
на этом хосте уже был поднят: есть `cdc-snapshot.done`, конфиг CDC на месте
и сервер запущен с позицией binlog. После включения плей ждёт состояния
`RUNNING` с подключённым источником; ошибка потока или таймаут роняют плей
с текстом `Duckdb_cdc_error`. При `demo_manage_oltp=false` маркера нет,
и признаком служит строка потока в `_duckdb_cdc.checkpoints`
(`cdc_plugin_resume_from_checkpoint`). Отключается это
`-e cdc_plugin_resume_after_restart=false`. Рестарт вне плейбука (ребут
хоста) поток не включает: запустите плей реплики ещё раз или выполните
`SET GLOBAL duckdb_cdc_enabled=ON`.

Повторный snapshot (`-e cdc_plugin_force_snapshot=true` или нет
`cdc-snapshot.done`) сначала выключает поток и ждёт `STOPPED`, затем удаляет
строку потока из `_duckdb_cdc.checkpoints` (и журналов DDL) и очищает каталог
спула: позиция binlog входит в идентичность потока, и старый checkpoint дал
бы `stream identity or database mismatch`. Позиция источника читается до
остановки потока и после загрузки таблиц; если она сдвинулась, плей падает
с сообщением, что в источник писали во время snapshot, маркер не ставится
и CDC остаётся выключенным.

## Идемпотентность и check mode

Роли common/mariadb/duckdb_engine/cdc_plugin/proxysql спроектированы так,
что повторный прогон на настроенном хосте даёт `changed=0`. Проверено на
локальном стенде:

```
client  : ok=19 changed=0 failed=0
replica : ok=27 changed=0 failed=0
source  : ok=19 changed=0 failed=0
```

`--check` поддержан на уже подготовленных хостах: команды, которым нужен
запущенный MariaDB, пропускаются (`not ansible_check_mode`), поэтому
проверка не падает на пустом/работающем стенде. На совершенно новом хосте
`--check` не проверит установку пакетов и пользователей — это ограничение
модулей, а не ролей.

`teardown.yml` удаляет то, что пишут роли: `99-cdc-source.cnf`,
`97-replica-base.cnf`, `z90-duckdb-cdc.cnf`, `99-duckdb-tuning.cnf`,
`duckdb.cnf` (и лежащий рядом `50-duckdb.cnf`, который ставит пакет),
`source-ca.pem` на реплике и каталог спула CDC. `98-duckdb.cnf` из списка
убран: его не пишет ни одна роль.

## Артефакты

Пара по умолчанию (режим so, AWS и локально с `-e @inventories/local/pair.yml`):

```
local/artifacts/pair/<amd64|arm64>/{ha_duckdb.so,duckdb_cdc.so,SHA256SUMS,BUILD_INFO}
```

Архитектура выбирается по `ansible_architecture`. Роли сверяют sha256 с `SHA256SUMS`
на control-хосте и на узле и ищут строку `duckdb_pair_tag` (`2.0.1-3;duckdb-api=10`)
в обоих файлах; после рестарта `DUCKDB` и `DUCKDB_CDC` должны быть ACTIVE. Пару
собирают на Ubuntu 24.04 (`libssl.so.3`). Проверка заранее: `bench/aws/preflight.sh`.
Если каталога пары или `SHA256SUMS` на control-хосте нет, роли `duckdb_engine`,
`cdc_plugin` и `demo_dataset` останавливают плей до установки и называют путь,
которого не хватает (`roles/common/tasks/pair.yml`).

Размещение ProxySQL: `-e proxysql_placement=client|source|dedicated`
(по умолчанию `client`); `dedicated` требует узла группы `proxy`
(`enable_proxy = true` в terraform). Плей «Select the ProxySQL host» проверяет,
что узел выбран ровно один.

Отдельный файл одного модуля CDC используется только на локальном стенде
(`group_vars/local.yml`):

```
local/artifacts/duckdb_cdc.so                   # homelab
```

На AWS `cdc_plugin_so_src` по умолчанию указывает на `duckdb_cdc.so` из пары
(`{{ duckdb_pair_dir }}/duckdb_cdc.so`), а checksum берётся из `SHA256SUMS`.
Свой файл задаётся парой `-e cdc_plugin_so_src=… -e cdc_plugin_so_sha256=…`.
Без локального файла `local.yml` работает в режиме «только движок».

## Проверки и линт

```bash
# YAML/синтаксис всех плейбуков
for pb in site engine cdc bench teardown local; do
  ANSIBLE_CONFIG=ansible/ansible.cfg \
    ansible-playbook -i ansible/inventories/test/hosts.yml \
    ansible/playbooks/$pb.yml --syntax-check;
done

# production-профиль; ansible-lint не ставится глобально
cd ansible && uvx --from ansible-lint ansible-lint

# генератор AWS-инвентаря: форма terraform yamlencode с кавычками и fallback
python3 -B -m unittest discover -s ansible/inventory/tests -v
```

Тесты генератора не требуют PyYAML: без него проверяется текстовый fallback,
с ним — разбор `all.children`. Остальные проверки — `tests/ansible.sh`
(`--syntax-check`, раскладка ролей, отсутствие хардкода IP/паролей).

Локальный стенд проверяет также ProxySQL: `local/up.sh` применяет runtime
SQL и требует, чтобы `SELECT id,k FROM sbtest3 ORDER BY k` попал в
`stats_mysql_query_digest` с `hostgroup=30`.

## Ограничения

* AWS-прогон не выполнялся в этом окружении (нет EC2/платных ресурсов).
* Проверен локальный Docker-стенд на arm64 (macOS, Docker Desktop):
  MariaDB 13.2.1, DuckDB YES, ProxySQL 3.0.13, идемпотентный повтор и
  `--check`. Движок брался из пакета архива MariaDB, у которого есть
  arm64-сборки; релизный `.deb` движка из GitHub release — только amd64,
  поэтому CDC-пара на arm64 собирается на homelab и запускается через
  Docker-контекст (см. «Ограничения» в [local/README.md](../local/README.md)).
* Для локального Docker-плагина нужны Python-пакеты `requests` и `docker`
  в окружении Ansible (например, `pipx inject ansible-core requests docker`).
