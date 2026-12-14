# Локальный стенд (homelab)

Тот же стенд, что на AWS, но в Docker на одной машине: MariaDB 13.2.1 с
ROW/FULL/CRC32 binlog, реплика с движком DuckDB (и, при наличии артефактов,
CDC-плагином), ProxySQL 3.0.13 с маршрутизацией отчётных запросов в
hostgroup 30 и клиент с sysbench и mariadb-client. Стенд поднимается
командой `./local/up.sh`, CDC включается плейбуком `local.yml`, здоровье
проверяют `status.sh` и `check-routing.sh`; методика замеров и границы
применимости локальных чисел — в [bench-methodology.md](bench-methodology.md).

Документ описывает состояние `main` на 2026-12-14: цель `analytics-pair` в
`local/compose.yaml` и `local/images/mariadb/Dockerfile` и оба конфига
`local/config/99-local-*.cnf` лежат в git, поэтому свежий клон поднимает
стенд в режиме `analytics`. Каталог
`local/images/mariadb/duckdb-pair/` в git не входит — это артефакты сборки
пары, которые кладёт оператор (и `.gitignore` их пока не закрывает). Без
них режим пары не поднимется; режим `analytics` работает сразу.

## 1. Что поднимается

### 1.1 Четыре сервиса

Источник истины — `local/compose.yaml`. Идентичность стенда —
`COMPOSE_PROJECT_NAME` (по умолчанию `cdc-bench`): из неё получаются
контейнеры `<project>-source` и т. д., сеть `<project>-net` (по умолчанию
`cdc-bench-net`) и тома `<project>_source-data`. DNS-имена контейнеров равны
именам сервисов, поэтому роли Ansible и конфиги ProxySQL работают с
`source`, `replica`, `proxysql`, `client`, а не с адресами.

| Сервис | Контейнер | DNS | Порты на хосте | Данные и монтирования | Образ |
|---|---|---|---|---|---|
| `source` | `cdc-bench-source` | `source` | `127.0.0.1:13306` → 3306 | том `source-data` → `/var/lib/mysql`; `runtime/config/99-local-source.cnf` → `99-local.cnf`; `runtime/tls` → `/opt/local-tls` | `cdc-bench/mariadb:13.2.1`, target `base` |
| `replica` | `cdc-bench-replica` | `replica` | `127.0.0.1:13307` → 3306 | том `replica-data`; `runtime/config/99-local-replica.cnf` → `99-local.cnf`; `runtime/tls`; `./artifacts` → `/opt/cdc-artifacts` | `cdc-bench/mariadb:13.2.1-duckdb`, target `analytics` или `analytics-pair` |
| `client` | `cdc-bench-client` | `client` | нет | `runtime/client-work` → `/srv/cdc-bench` | `cdc-bench/client:local` (sysbench 1.0.20, mariadb-client, python3-pymysql) |
| `proxysql` | `cdc-bench-proxysql` | `proxysql` | `127.0.0.1:16033` → 6033, `127.0.0.1:16032` → 6032 | том `proxysql-data` → `/var/lib/proxysql`; `runtime/proxysql/proxysql.cnf` | `proxysql/proxysql:3.0.13` |

Имена в таблице — для дефолтного проекта; с `--name X` контейнеры
становятся `X-source`…, тома `X_source-data`…, сеть `X-net`.

Тома: `<project>_source-data`, `<project>_replica-data`,
`<project>_proxysql-data`. Healthcheck — это **readiness**, а не
`mariadb-admin ping`: у `source` и `replica` проба `healthcheck.sh` открывает
аутентифицированную сессию, читает каталог и проверяет требование роли
(ping возвращал 0 даже при неверном пароле); интервал 5 с, 40 попыток,
старт 30 с. У `proxysql` своя проба `config/proxysql-healthcheck.sh`:
admin-сессия и оба бэкенда в `ONLINE` (интервал 5 с, 20 попыток, старт
15 с), и он стартует после `service_healthy` обоих бэкендов.
`restart: unless-stopped` у всех четырёх.

Порты публикуются на loopback: `${LOCAL_BIND_ADDR:-127.0.0.1}:13306:3306` и
так же для остальных. `LOCAL_BIND_ADDR=0.0.0.0` в `local/.env` (или в
окружении) открывает стенд в LAN — вместе с admin-портом ProxySQL 16032,
поэтому это осознанное временное действие.

### 1.2 Почему образ MariaDB собирается, а не берётся с Docker Hub

`local/images/mariadb/Dockerfile` собирает `FROM ubuntu:24.04`, добавляет
ключ `mariadb.org/mariadb_release_signing_key.pgp` и репозиторий
`archive.mariadb.org/mariadb-13.2.1/repo/ubuntu noble main`, затем ставит
`mariadb-server`, `mariadb-client` и `mariadb-test` ровно версии
`1:13.2.1+maria~ubu2404`, плюс `libatomic1`.

Причина в комментарии Dockerfile и в `local/README.md`: официальный образ
`mariadb:13.2.1` собран на Ubuntu 26.04 (`ubu2604`) и является RC, а движок
`mariadb-plugin-duckdb` и прошлые замеры привязаны к пакетам Ubuntu 24.04
(noble). Пакеты `ubu2604` и `ubu2404` — разные сборки, и `ha_duckdb.so`
из архива не обязан загрузиться в RC-сервер. Сборка из `ubuntu:24.04`
воспроизводит AWS-хосты, где ровно те же пакеты ставятся из того же архива
(`ansible/roles/common`, `ansible/group_vars/all.yml`).

Что ещё делает образ:

- `policy-rc.d` с `exit 101`, чтобы postinst не пытался стартовать сервис
  во время сборки;
- `mariadb-install-db` только если `postinst` не инициализировал
  `/var/lib/mysql`, и проверка `test -d /var/lib/mysql/mysql` в любом случае;
- `python3-pymysql` (нужен `ansible.mysql`/`community.mysql` внутри
  контейнера), `sysstat`/`procps` (нужны роли `collect`), `tini`, `openssl`;
- `ENTRYPOINT /usr/local/bin/entrypoint.sh`: инициализирует datadir, если его
  нет, копирует все `*.so` из `/opt/cdc-artifacts` в каталог плагинов,
  раскладывает TLS из `/opt/local-tls` в `/etc/mysql/tls`, выставляет права и
  делает `exec mariadbd --user=mysql --bind-address=0.0.0.0`.

Клиентский образ (`local/images/client/Dockerfile`) — `ubuntu:24.04` плюс
`sysbench`, `mariadb-client`, `jq`, `python3-pymysql`, `sysstat`; sysbench
здесь 1.0.20 из noble, и роль `bench` это проверяет (`setup.yml`).

### 1.3 Что делает `local/up.sh`

Один запуск — весь стенд:

1. Проверяет `openssl` и `docker`, берёт блокировку и читает флаги:
   `--pair`/`--analytics`, `--no-build`, `--reset-stats`, `--force`,
   `--name`, `--context`. Лок лежит **вне клона** —
   `${TMPDIR:-/tmp}/cdc-bench-stand-<project>-<context>.lock`; ключ включает
   проект и демон, поэтому два клона с одним именем сериализуются, а с
   разными — не мешают друг другу (старый per-clone `.up.lock.d` этого не
   давал).
2. Пишет `local/.env` **атомарно** (tmp + `mv`, `umask 077`):
   `MARIADB_VERSION`, `MARIADB_PACKAGE_VERSION`, `DUCKDB_PLUGIN_PACKAGE_VERSION`
   и четыре пароля (`openssl rand -hex 16`). Недостающие ключи добавляются,
   существующие пароли не трогаются; значения проверяются на каждом старте
   (все пароли есть, длинные и безопасны для `sed`).
3. Создаёт `runtime/{config,tls,init,proxysql,client-work}`, копирует
   `config/99-local-*.cnf` в `runtime/config` (это конфиг первого запуска,
   дальше полные файлы пишет Ansible).
4. Генерирует локальный CA (4096) и серверный сертификат (2048) с SAN
   `DNS:source,DNS:replica,DNS:cdc-src,DNS:localhost,IP:127.0.0.1` — именно
   поэтому CDC может подключаться к источнику по имени `source`.
5. Рендерит шаблоны через `sed` (пароли подставляются, файлы `chmod 600`):
   `runtime/init/source.sql`, `runtime/init/replica.sql`,
   `runtime/proxysql/proxysql.cnf`, `runtime/proxysql/apply.sql` и
   `runtime/proxysql/health.cnf` (учётка для readiness-пробы ProxySQL).
6. Собирает образы (кроме `--no-build`) и делает `compose up -d`, затем ждёт
   **readiness** `source` и `replica` (`docker inspect` → `healthy`), а не
   «процесс отвечает». Если пересоздан бэкенд, **перезапускает `proxysql`**
   (у бэкендов новые адреса в Docker DNS, а ProxySQL их кэширует) и сбрасывает
   отметку применённой конфигурации.
7. Применяет init SQL на source и replica. Пользователи заводятся
   `CREATE USER IF NOT EXISTS` + `ALTER USER`, поэтому смена пароля в `.env`
   подхватывается существующей учётной записью.
8. Пишет `local/secrets.yml` (ключи `bench_password`, `cdc_password`,
   `monitor_password`, `proxy_admin_password`, `chmod 600`) **до**
   маршрутного гейта: упавший гейт не должен оставить Ansible со старыми
   паролями.
9. Ждёт админский интерфейс ProxySQL по `health.cnf`, применяет `apply.sql`
   (переприменяется после каждого рестарта и при изменении `.env` или
   `proxysql*`-файлов; sha256 — в `runtime/proxysql/.applied`), ждёт
   `ONLINE` оба бэкенда и только затем запускает гейт: отчётный запрос
   `SELECT id,k FROM sbtest3 ORDER BY k LIMIT 1` через
   `client → proxysql:6033` пользователем `app` должен уйти в hostgroup 30, а
   OLTP — остаться в 10. Если нет — печатает фактическую строку digest и
   падает.
10. Сверяет sha256 модулей в контейнере с файлами сборки и печатает
    фактический режим (`analytics`/`pair`) — расхождение это ошибка.

Init SQL идемпотентен и применяется при каждом запуске, поэтому `up.sh` можно
повторять. Данные лежат в томах: `local/down.sh` их сохраняет,
`local/down.sh --volumes` удаляет, `local/down.sh --purge` ещё и снимает
образы стенда — оба тега, `<ver>-duckdb` и `<ver>-pair` (точный список — в
самом скрипте).
`local/reset.sh` = `down.sh --volumes` + `up.sh`; он **сохраняет** `.env`,
`secrets.yml` и `runtime/` (пароли, TLS, отрендеренные конфиги), поэтому это
пересоздание данных, а не «с нуля».
`local/reset.sh --full` — «с нуля»: `.env`, `secrets.yml` и `runtime/`
переносятся в `local/.reset-backup-<ts>/` и генерируются заново (новые
пароли, новый CA и сертификаты). Это единственный способ сменить пароли/TLS
и вылечиться от стенда, поднятого старым кодом.

### 1.4 Что нужно на хосте и на control-хосте

На хосте со стендом: Docker с Compose v2 (`docker compose`), `openssl`,
свободное место под фикстуру и тома (для 8×100 000 строк вместе с образами
хватает нескольких гигабайт; 8×10M строк — это уже десятки гигабайт и
отдельный разговор о железе, см. `docs/infra-review.md`, раздел 8.1).

Если стенд не на этой машине — либо клон репозитория на homelab, либо
настроенный Docker context и `./local/up.sh --context <имя>`. На машине, где
готовился документ, контекста `homelab` нет (`docker context ls` показывает
только `default` и `desktop-linux`), поэтому `--context homelab` заработает
только после `docker context create`.

С `--context` нужен `STAND_ROOT` — путь к `local/` **на том демоне** (его
разрешает демон, а не ваш хост):

```bash
STAND_ROOT=/srv/cdc-bench-infra/local ./local/up.sh --context homelab
```

up.sh проверяет его nonce-файлом `runtime/.stand-probe` и падает до запуска
контейнеров, если на демоне это не тот клон. Build context, наоборот,
передаёт CLI: он собирается на вашем хосте, поэтому `images/mariadb/duckdb-pair/`
должна быть и локально.

Стенд с нестандартным именем: `./local/up.sh --name cdc-bench-clone2`
(имя сохраняется в `local/.env`); `--force` нужен, чтобы принять проект,
поднятый из другого клона. Подробно — `local/README.md`, разделы «Два клона
на одном демоне» и «reset: что сохраняется и что сбрасывается».

Для Ansible: `ansible-core` и коллекции из `ansible/requirements.yml`
(`ansible.posix`, `community.docker`, `community.general`, `community.mysql`,
`ansible.mysql`), плюс Python-пакеты `requests` и `docker` в окружении
Ansible — их требует подключение `community.docker.docker` (в README
репозитория: `pipx inject ansible-core requests docker`). Инвентарь
`ansible/inventories/local/hosts.yml` соединяется именно так:
`ansible_connection: community.docker.docker`, `ansible_user: root`,
`ansible_become: false`. Плейбук `ansible/playbooks/local.yml` читает
`../../local/secrets.yml`, то есть запускать его надо из клона репозитория,
где `local/up.sh` уже отработал.

## 2. Два варианта реплики

Оба собираются из одного `local/images/mariadb/Dockerfile`, различаются целью
сборки (`target`) и тем, откуда берутся плагины DuckDB.

### 2.1 `analytics` — пакет релиза (по умолчанию)

`target: analytics` (в compose это `${REPLICA_TARGET:-analytics}`), ставит
`mariadb-plugin-duckdb=1:13.2.1-2.0.1+maria~ubu2404` из архива MariaDB.
Внутри: `ha_duckdb.so` и `duckdb.cnf` от пакета. `duckdb_cdc.so` в релизе
нет — плагин CDC поставляется только сборкой из ветки, поэтому стенд в этом
режиме работает «только движок»:

- `SHOW ENGINES` → `DuckDB YES`;
- ProxySQL маршрутизирует отчётный запрос в hostgroup 30, и отчёты реально
  считаются движком;
- CDC не включается: `DUCKDB_CDC` в `information_schema.PLUGINS` не появляется.

Этого достаточно для проверки маршрутизации, отчётов и регрессий движка.
Для CDC этот вариант годится только вместе с `.so`, собранным из того же
дерева, что и `ha_duckdb.so`, — иначе версии plugin API не совпадут
(см. раздел 5.2).

### 2.2 `analytics-pair` — локально собранная пара из одного дерева

`target: analytics-pair` копирует в образ четыре файла из
`local/images/mariadb/duckdb-pair/`:

| Файл в контексте сборки | Куда попадает |
|---|---|
| `ha_duckdb.so` | `/usr/lib/mysql/plugin/ha_duckdb.so` |
| `duckdb_cdc.so` | `/usr/lib/mysql/plugin/duckdb_cdc.so` |
| `duckdb.cnf` | `/etc/mysql/mariadb.conf.d/50-duckdb.cnf` |
| `z90-duckdb-cdc.cnf` | `/etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf` |

Смысл: движок и CDC собраны из одного дерева исходников и поэтому всегда
согласны насчёт `DUCKDB_PLUGIN_API_VERSION` (комментарий в Dockerfile:
«Installing them together is the only supported way to test the CDC path»).
`COPY` падает на сборке, если файла нет, — стенд не поднимется полуживым.

Выбор варианта — переменная `REPLICA_TARGET` в `local/.env` (compose читает
её сам) или в окружении:

```bash
echo 'REPLICA_TARGET=analytics-pair' >> local/.env
./local/up.sh                 # пересоберёт слой analytics-pair
./local/up.sh --no-build      # только перезапуск, если образ уже собран
```

`z90-duckdb-cdc.cnf` в образе — это заглушка: Ansible рендерит одноимённый
файл из `ansible/roles/cdc_plugin/templates/z90-duckdb-cdc.cnf.j2` уже с
настоящим паролем и перезаписывает его. Класть в образ файл с реальным
паролем нельзя: он останется в слое образа. Каталог `local/images/mariadb/duckdb-pair/`
сейчас **не** перечислен в `local/.gitignore` — добавляйте его туда, иначе
`.so` и конфиг легко уедут в коммит.

### 2.3 Как собрать пару

Сборка идёт в дереве `fancy-duckdb-engine` (ветка `cdc-apply-speed`), не в
этом репозитории; на homelab она выполняется в отдельном контейнере
`cdc-pair-builder`, и этот документ не требует повторять её без нужды.
Порядок из `docs/CDC_APPLY_SPEED_AWS_PLAN.md` (раздел 1):

1. `git submodule update --init` в дереве (там же лежат подмодули DuckDB и
   `duckdb-quack`).
2. Собрать оба модуля одной сборкой: `./build.sh -D`, затем
   `./build.sh -t RelWithDebInfo -c`. SDK должен быть 13.2.1 из того же архива,
   что и сервер.
3. Забрать артефакты: `build/ha_duckdb.so` и `build-cdc/duckdb_cdc.so`
   (именно эти пути использует `drain.py` из дерева; если сборка устроена
   иначе — уточните пути по факту).
4. Положить их в `local/images/mariadb/duckdb-pair/` вместе с `duckdb.cnf` и
   `z90-duckdb-cdc.cnf` из дерева, зафиксировать checksum:

```bash
sha256sum local/images/mariadb/duckdb-pair/ha_duckdb.so \
          local/images/mariadb/duckdb-pair/duckdb_cdc.so
```

`RelWithDebInfo` — не случайность: Debug-сборка заметно медленнее, и любые
числа с ней несравнимы ни между собой, ни с релизом.

### 2.4 Третий путь: `local/artifacts/`

`replica` монтирует `./artifacts` в `/opt/cdc-artifacts:ro`, а entrypoint при
каждом старте контейнера копирует все `*.so` оттуда в каталог плагинов.
Это позволяет добавить CDC в вариант `analytics` без пересборки образа:

```bash
cp /path/to/duckdb_cdc.so local/artifacts/duckdb_cdc.so
./local/up.sh --no-build      # или docker restart cdc-bench-replica
```

Плата за удобство: `.so` приезжает из другого дерева, чем `ha_duckdb.so` из
пакета, и пара может не сойтись по plugin API. Если пользуетесь этим путём,
кладите туда `.so` из той же сборки, что и движок, и сверяйте sha256.

### 2.5 Что видит Ansible

Переменные, которые связывают образ и роли, — в
`ansible/group_vars/local.yml`:

| Переменная | Значение локально | Что делает |
|---|---|---|
| `duckdb_engine_install_mode` | `repo` (в `ansible/group_vars/{all,replica,local}.yml`) | режим роли `duckdb_engine`; `repo`/`deb` требуют наличия `duckdb.cnf` от пакета — в образе `analytics-pair` он есть |
| `duckdb_engine_install_packages` | `false` | роль не ставит пакеты, только проверяет |
| `cdc_plugin_install_mode` | `so` | режим установки CDC |
| `cdc_plugin_install_artifact` | `false` | роль не копирует `.so`, а только требует, чтобы он уже лежал в каталоге плагинов (это и есть случай `analytics-pair`) |
| `cdc_plugin_so_src` | `{{ repo_root }}/local/artifacts/duckdb_cdc.so` | путь, который используется, если `install_artifact: true` |
| `mariadb_manage_service` | `false` | вместо systemd хендлер перезапускает контейнер через `community.docker.docker_container` (`mariadb_container_name`) |
| `mariadb_container_name` | `cdc-bench-replica` / `cdc-bench-source` (в инвентаре) | контейнер для перезапуска |
| `cdc_plugin_manage_etc_hosts` | `false` | не правим `/etc/hosts`: имя `source` резолвит Docker DNS |
| `cdc_source_hostname`, `cdc_source_address` | `source`, `source` | имя источника в конфиге CDC и в SAN сертификата |
| `mariadb_cdc_user_host` | `%` | пользователь `duckdb_cdc` принимается с любого адреса контейнерной сети (на AWS — private IP реплики) |
| `duckdb_engine_memory_limit` / `_checkpoint_threshold` | `1G` / `1G` | настройки движка под ноутбук, а не под AWS-профиль |

Отдельно про гейт: первый плэй `ansible/playbooks/local.yml` проверяет
наличие `local/artifacts/duckdb_cdc.so` и запоминает результат в факт
`local_cdc_available`; от этого факта зависят и настройка роли `cdc_plugin`
на реплике, и плэй со snapshot/enable. Гейт обходится ключом
`-e local_cdc_available=true`: extra vars имеют приоритет над `set_fact`
(проверено на ansible-core, в том числе при чтении через
`hostvars['localhost']`). Так CDC включается для образа `analytics-pair` без
копирования файла. Если копия в `local/artifacts/` всё же есть, она должна
быть байт-в-байт равна `duckdb-pair/duckdb_cdc.so`: entrypoint копирует её
поверх собранного модуля при каждом старте контейнера, и разные файлы
означают, что движок и CDC снова из разных деревьев.

## 3. Как включить CDC

### 3.1 Порядок

```bash
./local/up.sh
ANSIBLE_CONFIG=ansible/ansible.cfg \
  ansible-playbook -i ansible/inventories/local/hosts.yml \
  ansible/playbooks/local.yml
```

`local.yml` делает по порядку: `common` в трёх контейнерах; `mariadb` на
source; `mariadb` + `duckdb_engine` + `cdc_plugin` (`cdc_plugin_enable: false`)
на реплике; `bench` с `bench_action: prepare` на клиенте (8 таблиц по 100 000
строк, 4 потока — значения заданы прямо в плейбуке); затем, если CDC-артефакт
найден, `cdc_plugin` с `cdc_plugin_bootstrap_snapshot: true`,
`cdc_plugin_capture_position: true`, `cdc_plugin_enable: true`. Флаг
`local_prepare_data` (по умолчанию `true`) выключает и фикстуру, и snapshot, и
включение CDC.

### 3.2 Что попадает в конфиги

**Source** — `ansible/roles/mariadb/templates/99-cdc-source.cnf.j2`:
`server-id=101`, `log-bin=/var/lib/mysql/source-bin`, `binlog-format=ROW`,
`binlog-row-image=FULL`, `binlog-checksum=CRC32`, `max-binlog-size=1G`,
`binlog-expire-logs-seconds=86400`, `binlog-space-limit=2G` (локальное
переопределение), `binlog-commit-wait-count=16` и `-usec=1000`,
`sync-binlog=0`, `innodb-flush-log-at-trx-commit=2`, `innodb-io-capacity=400` /
`-max=800`, buffer pool 512M, `ssl-cert`/`ssl-key`/`ssl-ca` из `/etc/mysql/tls`.

**Replica** — `97-replica-base.cnf.j2`: `server-id=3`, buffer pool 512M,
`max-connections=300`, `plugin-maturity=gamma`.

**Engine** — `duckdb.cnf` от пакета или пары (`plugin-load-add=ha_duckdb.so`,
`plugin-maturity=gamma`) и `99-duckdb-tuning.cnf` от роли `duckdb_engine`
(`duckdb-dml-in-batch=ON`, `duckdb-memory-limit=1G`,
`duckdb-checkpoint-threshold=1G`).

**CDC** — `z90-duckdb-cdc.cnf` из
`ansible/roles/cdc_plugin/templates/z90-duckdb-cdc.cnf.j2`; значения по
умолчанию собраны в `ansible/roles/cdc_plugin/defaults/main.yml`:

| Опция в `z90-duckdb-cdc.cnf` | Переменная роли | Значение локально |
|---|---|---|
| `plugin-load-add=DUCKDB_CDC=duckdb_cdc.so` | — | фиксировано шаблоном |
| `duckdb-cdc-enabled` | — | `OFF` в файле; включается только `SET GLOBAL` |
| `duckdb-cdc-source-host` / `-port` / `-user` | `cdc_plugin_source_host` и т. д. | `source` / `3306` / `duckdb_cdc` |
| `duckdb-cdc-source-password` | `cdc_password` | из `local/secrets.yml` |
| `duckdb-cdc-source-tls-ca` | `cdc_plugin_source_tls_ca` | `/etc/mysql/tls/source-ca.pem` |
| `duckdb-cdc-server-id` | `cdc_plugin_server_id` | `112405` |
| `duckdb-cdc-database` / `-stream` | `cdc_plugin_database` / `cdc_plugin_stream` | `cdc_bench` / `cdc-bench` |
| `duckdb-cdc-source-file` / `-position` | `cdc_plugin_source_file` / `_position` | пусто, пока не снята позиция |
| `duckdb-cdc-spool-directory` | `cdc_plugin_spool_directory` | `/var/lib/mysql/duckdb_cdc` |
| `duckdb-cdc-spool-bytes` | `cdc_plugin_spool_bytes` | `8589934592` (8G) |
| `duckdb-cdc-spool-group-timeout-ms` / `-group-bytes` | `_spool_group_*` | `1000` / `33554432` |
| `duckdb-cdc-batch-timeout-ms` / `-bytes` | `_batch_*` | `200` / `33554432` |
| `duckdb-cdc-inject-workers` | `cdc_plugin_inject_workers` | `4` |
| `duckdb-cdc-apply-pipeline` / `-accumulate` / `-native-decode` | `_apply_*`, `_native_decode` | `ON` / `ON` / `ON` |
| `duckdb-cdc-checkpoint-wal-bytes` | `cdc_plugin_checkpoint_wal_bytes` | `268435456` (256M) |
| `duckdb-cdc-vacuum-swap` / `-every` / `-online` | `_vacuum_*` | `ON` / `4` / `ON` |

`cdc_plugin_extra_cnf` дописывается в конец файла — так добавляют настройки
эксперимента, не меняя роль. Полный список опций плагина — в документации
самого плагина; здесь перечислено только то, что рендерит роль.

### 3.3 TLS

`up.sh` генерирует CA и серверный сертификат, entrypoint раскладывает их в
`/etc/mysql/tls` обоих контейнеров. Дальше:

- entrypoint раскладывает TLS с правами `root:mysql` (сертификат и CA
  `0644`, ключ `0640`), поэтому `mariadbd` под пользователем `mysql` читает
  ключ и source отвечает `have_ssl=YES`. В Ansible-роли
  `common/tasks/tls.yml` ключ сейчас кладётся как `0600 root:root` — для AWS
  это отдельный открытый вопрос (`docs/reviews/2026-12-13-pre-bench-review.md`,
  A2), а не свойство Docker-стенда;
- пользователь `duckdb_cdc` создан с `REQUIRE SSL`
  (`local/config/source-init.sql.tmpl`, та же политика в
  `ansible/roles/mariadb/defaults/main.yml`, `tls_requires: ssl: true`);
- роль `cdc_plugin` копирует `ca.pem` в `source-ca.pem` и передаёт путь
  плагину, поэтому CDC-клиент проверяет сертификат источника по этому CA;
- имя в SAN — `source`, `replica`, `cdc-src`, `localhost` и `127.0.0.1`.
  Подключаться к source по IP контейнера бессмысленно: такого имени в
  сертификате нет, проверка не пройдёт.

Проверка: `SHOW VARIABLES LIKE 'have_ssl'` на source и `REQUIRE SSL` в
`SHOW GRANTS FOR 'duckdb_cdc'@'%'`. Если TLS сломан, CDC встаёт в
`Duckdb_cdc_state=ERROR` с ошибкой соединения, а не молча.

### 3.4 server-id

На стенде три разных идентификатора, и они обязаны различаться:

| Кто | Где задан | Значение |
|---|---|---|
| source (binlog) | `mariadb_source_server_id` | `101` |
| replica (сам сервер) | `mariadb_replica_server_id` | `3` |
| CDC-читатель | `cdc_plugin_server_id` | `112405` |

`112405` — это идентификатор, под которым CDC представляется источнику как
реплика. Если он совпадёт с id другой реплики (или с id самого source),
источник оборвёт соединение; на одном стенде двух CDC с одним id быть не
должно.

### 3.5 Snapshot и позиция binlog

Логика — `ansible/roles/cdc_plugin/tasks/{position,snapshot,enable}.yml`:

1. **Позиция.** Если `cdc_plugin_source_file`/`_position` заданы — берутся они.
   Иначе роль пытается переиспользовать позицию из уже существующего
   `z90-duckdb-cdc.cnf`. Иначе при `cdc_plugin_capture_position: true` делает
   два `SHOW MASTER STATUS` с паузой 5 с и **требует, чтобы файл и позиция
   совпали**: если источник пишет, плэй падает с обоими значениями в
   сообщении. Это защита от снимка «на плывущей позиции» — источник на время
   снятия позиции должен быть пуст.
2. **Таблицы.** Для каждой таблицы из `cdc_plugin_tables` (по умолчанию
   `sbtest1..sbtestN`, N = `bench_tables`) берётся `SHOW CREATE TABLE`,
   `ENGINE=InnoDB` заменяется на `ENGINE=DuckDB` скриптом
   `ansible/roles/cdc_plugin/files/snapshot_create.sh`, таблица пересоздаётся
   (`DROP TABLE IF EXISTS` + DDL).
3. **Данные.** Клиент (`cdc_plugin_snapshot_client`, по умолчанию `client`)
   гоняет `mariadb-dump --single-transaction --quick --no-create-info` из
   source в replica построчно-потоково (`snapshot_load.sh`), параллельность —
   `cdc_plugin_snapshot_parallel` (1).
4. **Сверка.** `verify_counts.sh` сравнивает `COUNT(*)` по каждой таблице и
   падает на расхождении. Это единственный гейт целостности в ролях: sha256
   таблиц из legacy-скриптов сюда не перенесён.
5. **Маркер.** На реплике создаётся `cdc_plugin_snapshot_done_file`
   (`/srv/cdc-bench/cdc-snapshot.done`); пока он есть, повторный snapshot
   пропускается. Маркер лежит в контейнере, а не в томе: после пересоздания
   контейнера snapshot выполнится заново.
6. **Включение.** `enable.yml` проверяет, что плагин загружен и позиция
   непустая, делает `SET GLOBAL duckdb_cdc_enabled=ON`, ждёт (до 600 с), пока
   в `Duckdb_cdc_*` появится одно из `RUNNING`/`STOPPED`/`ERROR`, падает на
   `ERROR` и отдельно требует `DUCKDB_CDC` в состоянии `ACTIVE`. Именно
   `RUNNING` роль не требует: `STOPPED` её формально устраивает, поэтому
   состояние надо смотреть глазами (`local/status.sh`).

Осторожно с повторным snapshot: если таблицы пересоздаются, а позиция в
`z90` осталась старой, плагин применит к свежезалитым данным часть binlog
повторно. Либо снимайте новую позицию, либо гасите поток и чистите spool
перед повторной заливкой.

### 3.6 Runtime-переключатели и их персистентность

| Что | Как задаётся | Переживает рестарт MariaDB |
|---|---|---|
| `duckdb_cdc_enabled` | `SET GLOBAL` (роль `enable.yml`) | нет — в `z90` стоит `OFF`, после рестарта CDC выключен |
| `duckdb_cdc_apply_hold` | `SET GLOBAL` (`drain`/`paced`) | нет |
| `duckdb_cdc_reader_max_tps` | `SET GLOBAL` (`paced`), `0` = без лимита | нет |
| `duckdb_max_threads` | `SET GLOBAL` (`paced`) | нет |
| `duckdb-memory-limit`, `duckdb-checkpoint-threshold` | `99-duckdb-tuning.cnf` | да |

Практический вывод: после любого `docker restart`/пересоздания реплики CDC
надо включать снова — либо повторным прогоном `local.yml`, либо вручную
`SET GLOBAL duckdb_cdc_enabled=ON`.

## 4. Проверки здоровья

### 4.1 `local/status.sh`

Печатает `compose ps` и три блока:

- **source**: `@@version`, `@@log_bin`, `@@binlog_format`,
  `@@binlog_row_image`, `@@binlog_checksum`, `@@have_ssl`;
- **replica**: `@@version`, `@@have_ssl`; строка `DuckDB` из
  `information_schema.ENGINES`; плагины `DUCKDB%` из
  `information_schema.PLUGINS` (статус, версия и вычисленный `plugin API: N`);
  затем блок `== CDC state`: `Duckdb_cdc_state`, `Duckdb_cdc_source_connected`,
  `Duckdb_cdc_applied`, `Duckdb_cdc_received`, `Duckdb_cdc_pending_records`,
  `Duckdb_cdc_apply_lag_seconds`, `Duckdb_cdc_error` и `duckdb_cdc_enabled`.
  На сборке 2.0.1-3 счётчик очереди называется `Duckdb_cdc_backlog_records`,
  поэтому `pending_records` печатается как `<unset>` — оба имени умеет
  `bench/` (`bench/README.md`, таблица метрик);
- **proxysql**: версия, `runtime_mysql_servers` (hostgroup, host, port,
  status) и `runtime_mysql_query_rules` (rule_id, match_pattern,
  destination_hostgroup).

Чего он не проверяет: маршрутизацию (это `check-routing.sh`), значения
счётчиков CDC (он их печатает, но не валидирует) и свежесть позиции binlog.
`Duckdb_cdc_error` он показывает, но ненулевое значение не делает вывод
скрипта провальным: это диагностика, а не гейт. Гейт по ошибке CDC —
`enable.yml` роли, он падает на `state=ERROR`.

### 4.2 `local/check-routing.sh`

Делает ровно то, что обещает:

1. `client → proxysql:6033` пользователем `app` выполняет
   `SELECT id,k FROM sbtest3 ORDER BY k LIMIT 1`;
2. ждёт секунду (ProxySQL агрегирует digest);
3. в `stats_mysql_query_digest` ищет строку с
   `digest_text LIKE 'SELECT id,k FROM sbtest3 ORDER BY k%'`;
4. если строки нет — ошибка «no digest row»; если `hostgroup` не `30` —
   ошибка с фактической строкой; иначе печатает `hostgroup=30` и строку
   digest целиком.

Тот же гейт вызывает `local/up.sh` — но печатает только hostgroup, а
`secrets.yml` пишется **раньше** гейта, чтобы упавшая проверка не оставила
Ansible со старыми паролями. Таблица `sbtest3` для этой проверки создаётся
идемпотентно в `local/config/replica-init.sql.tmpl` (1 строка,
`ENGINE=DuckDB`), а snapshot позже пересоздаёт её из source.

### 4.3 Что проверяют роли

| Где | Что требует |
|---|---|
| `ansible/roles/mariadb/tasks/verify.yml` | source: версия содержит `13.2.1`, `log_bin=1`, `ROW`, `FULL`, `CRC32`, `have_ssl=YES`; replica: версия и `server_id` |
| `ansible/roles/duckdb_engine/tasks/verify.yml` | `information_schema.ENGINES` → `DuckDB=YES` (иначе подсказка про `libatomic1`, путь к `ha_duckdb.so` и лог) |
| `ansible/roles/cdc_plugin/tasks/enable.yml` | `@@global.duckdb_cdc_enabled` читается (плагин загружен), позиция непустая, в `Duckdb_cdc_*` появился один из `RUNNING`/`STOPPED`/`ERROR`, `ERROR` запрещён, `DUCKDB_CDC` = `ACTIVE` |
| `ansible/roles/cdc_plugin/tasks/snapshot.yml` | позиция есть, список таблиц и клиент есть, `COUNT(*)` совпал |
| `ansible/roles/proxysql/tasks/verify.yml` | оба бэкенда в `runtime_mysql_servers`, `SELECT 1` через `:6033`, отчётный запрос в `stats_mysql_query_digest` с `hostgroup=30` |

### 4.4 Минимальный чек-лист здорового стенда

```bash
./local/up.sh
./local/status.sh
./local/check-routing.sh

# 1. source готов к CDC
docker compose -f local/compose.yaml exec -T source mariadb -N -e \
  "SELECT @@version, @@log_bin, @@binlog_format, @@binlog_row_image, @@binlog_checksum, @@have_ssl"

# 2. движок загружен
docker compose -f local/compose.yaml exec -T replica mariadb -N -e \
  "SELECT ENGINE, SUPPORT FROM information_schema.ENGINES WHERE ENGINE='DuckDB'"

# 3. CDC-модуль загружен и работает
docker compose -f local/compose.yaml exec -T replica mariadb -N -e \
  "SELECT PLUGIN_NAME, PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME LIKE 'DUCKDB%';"
docker compose -f local/compose.yaml exec -T replica mariadb -N -e \
  "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'"
```

Ожидаемо: `13.2.1 … 1 ROW FULL CRC32 YES`; `DuckDB YES`;
`DUCKDB ACTIVE` и (после включения CDC) `DUCKDB_CDC ACTIVE`;
`Duckdb_cdc_state RUNNING`, `Duckdb_cdc_pending_records 0` в покое.

## 5. Типичные ошибки

| Симптом | Причина | Как проверить | Лечение |
|---|---|---|---|
| `DuckDB=NO` после старта | нет `libatomic1`; `ha_duckdb.so` не на месте; `plugin-maturity` не `gamma` | `SHOW ENGINES`; лог `/var/log/mysql/error.log`; `ldd /usr/lib/mysql/plugin/ha_duckdb.so \| grep atomic` | доставить `libatomic1` (в базовом образе он есть), проверить путь и `99-duckdb-tuning.cnf` |
| `DUCKDB_CDC` нет в `information_schema.PLUGINS` | `duckdb_cdc.so` не загрузился: не тот plugin API, нет файла, опечатка в `plugin-load-add` | лог сервера, `SELECT PLUGIN_NAME…LIKE 'DUCKDB%'`, sha256 обоих `.so` | собрать пару из одного дерева (`analytics-pair`) или положить совместимый `.so` для того же API |
| Правило ProxySQL «мертвое»: отчёт уходит в 10 | паттерн не совпал с **сырым текстом** запроса (правило 1 — `match_pattern`, а не `match_digest`); правило не загружено в runtime | `SELECT rule_id, match_pattern, destination_hostgroup FROM runtime_mysql_query_rules`; `stats_mysql_query_digest` | паттерн без пробелов после запятых (`id,k`), `LOAD … TO RUNTIME` + `SAVE … TO DISK`, повторить `check-routing.sh` |
| `COUNT(*)` на реплике меньше | snapshot не догнал источник, или DDL после snapshot не приехал | `verify_counts.sh`; `SHOW CREATE TABLE` на обеих сторонах | пересоздать snapshot с новой позицией; помнить, что CDC переносит только строки, не схему |
| `Duckdb_cdc_state=ERROR`, в `Duckdb_cdc_error` жалоба на отсутствующий файл binlog | binlog на source истёк: локально `binlog-space-limit=2G` | `SHOW BINARY LOGS` на source, позиция в `z90` | включить CDC заново с новой позицией (и новым snapshot, если данные уже разъехались) |
| После `down`/`up` пропали настройки, которые писал Ansible | файлы легли в файловую систему контейнера, а не в том | сравнить `/etc/mysql/mariadb.conf.d` в контейнере | повторить `ansible-playbook … local.yml`; помнить, что тома хранят только данные |
| CDC «сам выключился» | `duckdb-cdc-enabled=OFF` в `z90`, включение живёт только в runtime | `SELECT @@global.duckdb_cdc_enabled` | включать после каждого рестарта: `SET GLOBAL duckdb_cdc_enabled=ON` или прогон `local.yml` |
| `mariadb` через TLS падает на проверке сертификата | подключение по имени/IP, которого нет в SAN | `openssl x509 -in … -noout -text \| grep -A1 'Subject Alternative Name'` | подключаться по `source`/`replica`/`localhost`/`127.0.0.1` |
| `bench` не видит ProxySQL | в `ansible/roles/bench/defaults/main.yml` для `bench_use_proxysql=true` хост жёстко `127.0.0.1`, а в контейнере `client` ProxySQL нет | `grep bench_target_host ansible/roles/bench/defaults/main.yml` | передать `-e bench_target_host=proxysql -e bench_target_port=6033 -e bench_target_user=app` |

### 5.1 `libatomic1`

`ha_duckdb.so` (и CDC-модуль) линкуются с `libatomic`. В образе
`local/images/mariadb/Dockerfile` пакет ставится в базовом слое, поэтому
проблема проявляется не на стенде, а когда `.so` копируют в другой, более
тонкий образ, или когда базовый слой пересобрали без пакета. Симптом ровно
один: движок не грузится, `SHOW ENGINES` без `DuckDB`. `ldd` по плагину
показывает `libatomic.so.1 => not found`.

### 5.2 Несовпадение plugin API

Движок и CDC — два модуля, которые проверяют друг друга по
`DUCKDB_PLUGIN_API_VERSION`. Релизный пакет
`1:13.2.1-2.0.1+maria~ubu2404` приносит `ha_duckdb.so` версии 2.0.1 (API 8),
а CDC-модуль собирается из ветки и проверяет API движка. Смешивать пакетный
движок с веточным CDC можно только зная, что номера API совпали. Именно
поэтому и появился `analytics-pair`: оба модуля из одной сборки одного
дерева. На 2026-12-14 ветка `cdc-apply-speed` зафиксирована так: файл
`VERSIONS` даёт версию `2.0.1-3`, `duckdb_plugin_api.h` —
`DUCKDB_PLUGIN_API_VERSION 10U`, то есть пара печатает
`2.0.1-3;duckdb-api=10` (подробности и проверка — в
[local/README.md](../local/README.md), «Какие версии должны совпадать»).
Всё равно сверяйте `information_schema.PLUGINS` на своём стенде: чужие
числа — не аргумент.

Диагностика: `information_schema.PLUGINS` не содержит `DUCKDB_CDC ACTIVE`, в
`error.log` — ошибка загрузки плагина. Проверять надо оба файла сразу, в
контейнере, и сверять с checksum пары в `local/images/mariadb/duckdb-pair/`:

```bash
docker compose -f local/compose.yaml exec -T replica \
  sha256sum /usr/lib/mysql/plugin/ha_duckdb.so /usr/lib/mysql/plugin/duckdb_cdc.so
```

### 5.3 Мёртвое правило ProxySQL: `match_pattern` против `match_digest`

Правило стенда использует `match_pattern` — это PCRE по **сырому тексту**
запроса. Поэтому правило `SELECT id, k FROM sbtest3 ORDER BY k` с пробелом
после запятой не совпадёт с запросом, который придёт как
`SELECT id,k FROM …`, и наоборот. Нормализация (литералы → `?`, сжатые
пробелы) действует только у `match_digest` и у `digest_text` в
`stats_mysql_query_digest`, по которому проверяется маршрут: `match_pattern`
и `match_digest` — разные поля, и путать их нельзя. В
`local/config/proxysql.cnf.tmpl` и `local/config/proxysql-apply.sql.tmpl`
паттерн записан в той форме, в какой уходят запросы:

```text
^SELECT (k % 100 AS bucket|k % 1000 AS b,|id,k FROM sbtest[0-9]+ ORDER BY k)
```

Три ветки покрывают три реальных запроса: агрегат по `k % 100`, отчётный
`bench_query_sql` (`SELECT k % 1000 AS b, …`) и проверочный
`SELECT id,k … ORDER BY k`. Отсюда три правила эксплуатации. Первое —
паттерн пишется под сырой текст, а не под digest (см. выше). Второе —
применять правило не только через `proxysql.cnf`, но и админским SQL: у
ProxySQL есть собственное состояние в `/var/lib/proxysql`, и после рестарта
может вернуться старое правило из диска. Третье — проверять, что бэкенды
hostgroup 30 вообще есть в `runtime_mysql_servers`: правило на
несуществующий hostgroup молча не сработает.

### 5.4 Рассинхрон схем

CDC переносит строки, а не DDL. Всё, что сделано на source после snapshot
(новые колонки, индексы, `ALTER`), на реплике не появится, а строка с новым
набором колонок может не примениться. Симптомы: расхождение `COUNT(*)`,
ошибки применения, «лишние» колонки в `SHOW CREATE TABLE` на source.
Лечение: пересоздать таблицы и залить данные заново (snapshot), затем
включить CDC с новой позиции. Помните, что `replica-init.sql` создаёт
`sbtest3`, а snapshot её пересоздаёт — данные не смешиваются, но схема
приезжает из source.

## 6. Ограничения и известные расхождения

- **Нет лимитов CPU/памяти у контейнеров**: в `local/compose.yaml` нет
  `cpus`/`mem_limit`/`deploy.resources`, все четыре сервиса делят ядра хоста.
  Числа стенда зависят от фоновой нагрузки на homelab (например, от сборки
  пары), см. [bench-methodology.md](bench-methodology.md).
- **`drain`/`paced` роли `ansible/roles/bench` в Docker не проходят, а
  одноимённые сценарии харнесса — проходят.** Роль останавливает MariaDB
  через `service`, а `drain_node.py` вызывает `systemctl stop/start` и
  `echo 3 > /proc/sys/vm/drop_caches` — в контейнере этого нет. Локальные
  `drain` и `paced` делает `bench/run_cdc_apply.sh`: `apply_hold=ON`
  замораживает применение, hold снимается — сервер не останавливается,
  datadir не копируется. Эти прогоны и дали числа в
  [measurements-local.md](measurements-local.md) §2; подробности —
  [bench/README.md](../bench/README.md), «Набор 1».
- **`results/` не в `.gitignore`**: `bench_controller_results` по умолчанию
  `{{ repo_root }}/results`, и после прогона каталог появится в рабочем
  дереве репозитория.
- **`local/images/mariadb/duckdb-pair/` не в `.gitignore`** — артефакты и
  конфиг с паролем легко закоммитить.
- **Гейт CDC смотрит только на `local/artifacts/duckdb_cdc.so`** (раздел 2.5),
  а не на образ `analytics-pair`; открывается ключом
  `-e local_cdc_available=true`.
- **Фикстура локально маленькая**: `ansible/playbooks/local.yml` задаёт
  `bench_table_size: 100000`, `bench_tables: 8`, `bench_threads: 4`, тогда как
  дефолты роли — 10 000 000 строк. Часть прогонов в
  [measurements-local.md](measurements-local.md) снята на
  `--create-fixture --table-size 1000000`, поэтому перед сравнением чисел
  проверяйте фактический `COUNT(*)`: харнесс пишет `table_size_requested` и
  `table_size_measured` в `meta.json`. Локальные прогоны — про корректность,
  не про пропускную способность.
- **Гейт целостности — только `COUNT(*)`** (`verify_counts.sh`); sha256 по
  таблицам в ролях нет.
- **arm64**: пакет движка из архива MariaDB ставится и на arm64 (локальный
  стенд проверен на macOS/arm64), а релизный `.deb` из GitHub release —
  только amd64; пара `.so` собирается под архитектуру сборки, поэтому на
  macOS/arm64 её берут с homelab через `--context` (`local/README.md`,
  «Ограничения»).
- **`local/artifacts/` пустой по умолчанию**, поэтому свежий `local.yml`
  поднимает стенд «только движок» и честно об этом пишет.
- **Старый образ — старая проба.** Readiness-проба MariaDB (`healthcheck.sh`)
  запекается в образ: после обновления `local/images/*` нужен
  `./local/up.sh` без `--no-build`. Проба ProxySQL
  (`config/proxysql-healthcheck.sh`) монтируется в контейнер и пересборки не
  требует.

## 7. Повторить с нуля

```bash
# 1. окружение
ansible-galaxy collection install -r ansible/requirements.yml
pipx inject ansible-core requests docker        # если Ansible в pipx

# 2. стенд
cd <клон репозитория>
./local/up.sh                      # первый раз собирает образы
./local/status.sh                  # движок и версии
./local/check-routing.sh           # правило ProxySQL живое

# 3. конфигурация теми же ролями, что на AWS
ANSIBLE_CONFIG=ansible/ansible.cfg \
  ansible-playbook -i ansible/inventories/local/hosts.yml \
  ansible/playbooks/local.yml

# 4. CDC (нужен артефакт: пара в образе или local/artifacts/duckdb_cdc.so)
docker compose -f local/compose.yaml exec -T replica mariadb -N -e \
  "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state'"
```

Остановка и уборка: `./local/down.sh` (данные в томах остаются),
`./local/down.sh --volumes` (данные удаляются),
`./local/down.sh --purge` (плюс образы, включая тег `-pair`),
`./local/reset.sh` (down + up; `.env`, `secrets.yml` и `runtime/` с паролями
и TLS сохраняются) и `./local/reset.sh --full` (они уходят в
`local/.reset-backup-<ts>/` и генерируются заново — это и есть «с нуля»).

## 8. Что проверено, а что нет

Проверено статически по `main` на 2026-12-14: все упомянутые пути
существуют, кроме `local/images/mariadb/duckdb-pair/` (каталог создаёт
оператор, в git его нет — см. §2.2); переменные, цели сборки (`base`,
`analytics`, `analytics-pair`), порты, тома и имена счётчиков совпадают с
кодом (grep по репозиторию); `bash scripts/check-repo.sh --only markdown`
проходит; `docker context ls` на этой машине не содержит контекста
`homelab`.

Не проверено: живой прогон `up.sh`, сборка `analytics-pair` и включение CDC
на homelab — машина занята сборкой пары, тяжёлые прогоны в этой задаче
запрещены. Первый живой прогон должен подтвердить: (1) `up.sh` проходит
проверку маршрута, (2) `analytics-pair` грузит оба модуля и
`DUCKDB_CDC ACTIVE`, (3) `local.yml` доводит snapshot до `RUNNING` и
`pending_records=0`.
