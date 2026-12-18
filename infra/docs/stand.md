# Стенд и legacy-инфраструктура: как собрать сейчас и что было раньше

Две части: часть 1 (§1) — как собрать локальный стенд и что проверять; часть 2 (§2) — ревизия legacy-инфраструктуры на коммит `28cbcee` (2026-12-13), исторический документ. Методика замеров и границы применимости локальных чисел — [bench.md](bench.md) §1; бранчинг — [branching.md](branching.md).

## Оглавление

1. Стенд с нуля
   1.1 Что поднимается
   1.2 Два варианта реплики
   1.3 Как включить CDC
   1.4 Проверки здоровья
   1.5 Типичные ошибки
   1.6 Ограничения и известные расхождения
   1.7 Повторить с нуля
   1.8 Что проверено, а что нет
   1.9 AWS: запуск стенда одной последовательностью
   1.10 AWS: демо-стенд одной командой
2. Ревизия legacy-инфраструктуры
   2.1 Как читать отчёт
   2.2 Короткий вывод
   2.3 Метод и границы
   2.4 deploy/: карта 48 файлов
   2.5 Terraform: main.tf и 20 tfvars
   2.6 Замеры: что уже сделано, что осталось, какие скрипты нужны
   2.7 Сравнение со стендом статьи DBTrail
   2.8 Карта миграции: bash -> Ansible
   2.9 Локальный стенд (homelab) и каталог local/
   2.10 Следы старого Ansible
   2.11 Секреты
   2.12 Опасное наследие: что нельзя переиспользовать как есть
   2.13 Что проверено, что нет, что осталось
   2.14 Приложение A. Быстрый справочник
   2.15 Приложение B. Внешние зависимости
   2.16 Приложение C. Где что искать в репозитории

## 1. Стенд с нуля

Тот же стенд, что на AWS, но в Docker на одной машине: MariaDB 13.2.1 с
ROW/FULL/CRC32 binlog, реплика с движком DuckDB (и, при наличии артефактов,
CDC-плагином), ProxySQL 3.0.13 с маршрутизацией отчётных запросов в
hostgroup 30 и клиент с sysbench и mariadb-client. Стенд поднимается
командой `./local/up.sh`, CDC включается плейбуком `local.yml`, здоровье
проверяют `status.sh` и `check-routing.sh`; методика замеров и границы
применимости локальных чисел — в [bench.md](bench.md) §1.

Часть 1 описывает состояние `main` на 2026-12-14: цель `analytics-pair` в
`local/compose.yaml` и `local/images/mariadb/Dockerfile` и оба конфига
`local/config/99-local-*.cnf` лежат в git, поэтому свежий клон поднимает
стенд в режиме `analytics`. Каталог
`local/images/mariadb/duckdb-pair/` в git не входит — это артефакты сборки
пары, которые кладёт оператор (и `.gitignore` их пока не закрывает). Без
них режим пары не поднимется; режим `analytics` работает сразу.

### 1.1 Что поднимается

#### 1.1.1 Четыре сервиса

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

#### 1.1.2 Почему образ MariaDB собирается, а не берётся с Docker Hub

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

#### 1.1.3 Что делает `local/up.sh`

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

#### 1.1.4 Что нужно на хосте и на control-хосте

На хосте со стендом: Docker с Compose v2 (`docker compose`), `openssl`,
свободное место под фикстуру и тома (для 8×100 000 строк вместе с образами
хватает нескольких гигабайт; 8×10M строк — это уже десятки гигабайт и
отдельный разговор о железе, см. §2.9.1).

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

### 1.2 Два варианта реплики

Оба собираются из одного `local/images/mariadb/Dockerfile`, различаются целью
сборки (`target`) и тем, откуда берутся плагины DuckDB.

#### 1.2.1 `analytics` — пакет релиза (по умолчанию)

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
(см. §1.5.2).

#### 1.2.2 `analytics-pair` — локально собранная пара из одного дерева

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

#### 1.2.3 Как собрать пару

Сборка идёт в дереве `fancy-duckdb-engine` (ветка `cdc-apply-speed`), не в
этом репозитории; на homelab она выполняется в отдельном контейнере
`cdc-pair-builder`, и этот документ не требует повторять её без нужды.
Порядок из [bench.md](bench.md) §7.1:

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

#### 1.2.4 Третий путь: `local/artifacts/`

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

#### 1.2.5 Что видит Ansible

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

### 1.3 Как включить CDC

#### 1.3.1 Порядок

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

#### 1.3.2 Что попадает в конфиги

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

#### 1.3.3 TLS

`up.sh` генерирует CA и серверный сертификат, entrypoint раскладывает их в
`/etc/mysql/tls` обоих контейнеров. Дальше:

- entrypoint раскладывает TLS с правами `root:mysql` (сертификат и CA
  `0644`, ключ `0640`), поэтому `mariadbd` под пользователем `mysql` читает
  ключ и source отвечает `have_ssl=YES`. В Ansible-роли
  `common/tasks/tls.yml` серверный ключ получает группу пользователя базы
  (`0640 root:mysql`), если такая группа есть, и `0600 root:root` иначе;
  первый прогон на AWS 16.12 показал, что без этого `mariadbd` не стартует
  с TLS на повторном запуске;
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

#### 1.3.4 server-id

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

#### 1.3.5 Snapshot и позиция binlog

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
   `cdc_plugin_snapshot_parallel` (1). Быстрый вариант (`-e @vars/fixture_fast.yml`,
   в кампаниях передаётся всегда; роль сама берёт `dump` для таблиц с NULL-, невидимыми и вычисляемыми колонками):
   `cdc_plugin_snapshot_method=load_data` и 8 таблиц параллельно; подробности и
   замеры в `bench.md` 7.14.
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

#### 1.3.6 Runtime-переключатели и их персистентность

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

### 1.4 Проверки здоровья

#### 1.4.1 `local/status.sh`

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

#### 1.4.2 `local/check-routing.sh`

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

#### 1.4.3 Что проверяют роли

| Где | Что требует |
|---|---|
| `ansible/roles/mariadb/tasks/verify.yml` | source: версия содержит `13.2.1`, `log_bin=1`, `ROW`, `FULL`, `CRC32`, `have_ssl=YES`; replica: версия и `server_id` |
| `ansible/roles/duckdb_engine/tasks/verify.yml` | `information_schema.ENGINES` → `DuckDB=YES` (иначе подсказка про `libatomic1`, путь к `ha_duckdb.so` и лог) |
| `ansible/roles/cdc_plugin/tasks/enable.yml` | `@@global.duckdb_cdc_enabled` читается (плагин загружен), позиция непустая, в `Duckdb_cdc_*` появился один из `RUNNING`/`STOPPED`/`ERROR`, `ERROR` запрещён, `DUCKDB_CDC` = `ACTIVE` |
| `ansible/roles/cdc_plugin/tasks/snapshot.yml` | позиция есть, список таблиц и клиент есть, `COUNT(*)` совпал |
| `ansible/roles/proxysql/tasks/verify.yml` | оба бэкенда в `runtime_mysql_servers`, `SELECT 1` через `:6033`, отчётный запрос в `stats_mysql_query_digest` с `hostgroup=30` |

#### 1.4.4 Минимальный чек-лист здорового стенда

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

### 1.5 Типичные ошибки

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

#### 1.5.1 `libatomic1`

`ha_duckdb.so` (и CDC-модуль) линкуются с `libatomic`. В образе
`local/images/mariadb/Dockerfile` пакет ставится в базовом слое, поэтому
проблема проявляется не на стенде, а когда `.so` копируют в другой, более
тонкий образ, или когда базовый слой пересобрали без пакета. Симптом ровно
один: движок не грузится, `SHOW ENGINES` без `DuckDB`. `ldd` по плагину
показывает `libatomic.so.1 => not found`.

#### 1.5.2 Несовпадение plugin API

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

#### 1.5.3 Мёртвое правило ProxySQL: `match_pattern` против `match_digest`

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

#### 1.5.4 Рассинхрон схем

CDC переносит строки, а не DDL. Всё, что сделано на source после snapshot
(новые колонки, индексы, `ALTER`), на реплике не появится, а строка с новым
набором колонок может не примениться. Симптомы: расхождение `COUNT(*)`,
ошибки применения, «лишние» колонки в `SHOW CREATE TABLE` на source.
Лечение: пересоздать таблицы и залить данные заново (snapshot), затем
включить CDC с новой позиции. Помните, что `replica-init.sql` создаёт
`sbtest3`, а snapshot её пересоздаёт — данные не смешиваются, но схема
приезжает из source.

### 1.6 Ограничения и известные расхождения

- **Нет лимитов CPU/памяти у контейнеров**: в `local/compose.yaml` нет
  `cpus`/`mem_limit`/`deploy.resources`, все четыре сервиса делят ядра хоста.
  Числа стенда зависят от фоновой нагрузки на homelab (например, от сборки
  пары), см. [bench.md](bench.md), §1.7.
- **`drain`/`paced` роли `ansible/roles/bench` в Docker не проходят, а
  одноимённые сценарии харнесса — проходят.** Роль останавливает MariaDB
  через `service`, а `drain_node.py` вызывает `systemctl stop/start` и
  `echo 3 > /proc/sys/vm/drop_caches` — в контейнере этого нет. Локальные
  `drain` и `paced` делает `bench/run_cdc_apply.sh`: `apply_hold=ON`
  замораживает применение, hold снимается — сервер не останавливается,
  datadir не копируется. Эти прогоны и дали числа в
  [bench.md](bench.md), §5.2; подробности —
  [bench/README.md](../bench/README.md), «Набор 1».
- **`results/` не в `.gitignore`**: `bench_controller_results` по умолчанию
  `{{ repo_root }}/results`, и после прогона каталог появится в рабочем
  дереве репозитория.
- **`local/images/mariadb/duckdb-pair/` не в `.gitignore`** — артефакты и
  конфиг с паролем легко закоммитить.
- **Гейт CDC смотрит только на `local/artifacts/duckdb_cdc.so`** (§1.2.5),
  а не на образ `analytics-pair`; открывается ключом
  `-e local_cdc_available=true`.
- **Фикстура локально маленькая**: `ansible/playbooks/local.yml` задаёт
  `bench_table_size: 100000`, `bench_tables: 8`, `bench_threads: 4`, тогда как
  дефолты роли — 10 000 000 строк. Часть прогонов в
  [bench.md](bench.md), §5.1, снята на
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

### 1.7 Повторить с нуля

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

### 1.8 Что проверено, а что нет

Проверено статически по `main` на 2026-12-14: все упомянутые пути
существуют, кроме `local/images/mariadb/duckdb-pair/` (каталог создаёт
оператор, в git его нет — см. §1.2.2); переменные, цели сборки (`base`,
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

### 1.9 AWS: запуск стенда одной последовательностью

Текущий путь на AWS не использует legacy-скрипты `deploy/` и `measure/` (удалены из дерева, см. §2); полный порядок, длительности
и матрица экспериментов — [bench.md](bench.md) §7. Коротко:

```bash
bench/aws/stand.sh SHAPE WS preflight   # управляющая машина: terraform, ansible, пара, секреты, ssh_cidrs; без вызовов AWS
bench/aws/stand.sh SHAPE WS up          # plan, подтверждение, apply, инвентарь, проверка ssh
bench/aws/stand.sh SHAPE WS provision   # playbooks/site.yml с ansible/secrets.yml
bench/aws/stand.sh SHAPE WS down        # destroy и проверка пустого состояния
```

- `SHAPE` — `arm-article`, `fast-x86`, `one-node`, `build` (`terraform/envs/`).
- Движок и CDC ставятся парой `.so` из `local/artifacts/pair/<amd64|arm64>/` в режиме so
  (sha256 и строка версии проверяются; `DUCKDB` и `DUCKDB_CDC` должны стать ACTIVE).
- ProxySQL: `-e proxysql_placement=client|source|dedicated`; `dedicated` требует `up --proxy`.
- `ssh_cidrs` и `key_name` обязательны и значений по умолчанию не имеют; прежний адрес
  `<личный адрес>/32` и ключ `orthus-bench-20260728T1639Z` относятся к legacy-конфигу (§2.5).
- Состояние terraform лежит на управляющей машине (local backend) либо в S3 —
  [terraform/README.md](../terraform/README.md).
- Локально то же самое с docker: `local/up.sh --name NAME`, затем
  `ansible-playbook -i inventories/local/hosts.yml playbooks/local.yml -e local_stand=NAME`
  (порты задаются `LOCAL_*_PORT` в `local/.env`, см. [local/README.md](../local/README.md)).

### 1.10 AWS: демо-стенд одной командой

Демо-стенд — это три машины на AWS (OLTP-сервер, реплика с DuckDB и клиент с
ProxySQL и Grafana), которые поднимаются под показ и удаляются после него.
Между показами живёт только сохранённый набор данных в S3. Всё делает
`bench/aws/demo.sh`; бенчмарк-путь (`stand.sh provision`, `campaign.sh`,
роль `bench`) он не трогает.

Что видит зритель: в Grafana идут живые графики. Клиент непрерывно пишет
в OLTP-сервер (sysbench `oltp_write_only`, 200 транзакций/с, через ProxySQL),
CDC переносит изменения в DuckDB на реплике, а поток аналитических запросов
через тот же ProxySQL уходит на реплику (hostgroup 30). На панелях видно
скорость применения CDC, лаг, TPS и маршрутизацию запросов.

#### 1.10.1 Что где лежит

| Что | Где | Живёт |
|---|---|---|
| Машины стенда, диски, security group | `terraform/envs/demo`, кластер `htap-demo` | от `up` до `down` или до таймера |
| Бакет с данными и роль для машин | `terraform/envs/demo-data`, кластер `htap-demo-data` | постоянно, удаляется только `data-destroy` |
| Настройки демо (размер данных, нагрузка) | `ansible/vars/demo_aws.yml` | в git |
| Пароли | `ansible/secrets.yml` | только на управляющей машине, не в git |
| Состояние стенда | `local/artifacts/aws/htap-demo/` | на управляющей машине |

Все ресурсы помечены тегами `project=cdc-bench` и `cluster=htap-demo` или
`cluster=htap-demo-data`. Скрипты ищут и удаляют только по этим точным
тегам; чужие ресурсы в аккаунте (`twin-y` и другие) не затрагиваются, имя с
`twin-y` скрипт отвергает.

#### 1.10.2 Подготовка (один раз)

1. `terraform/envs/demo/local.auto.tfvars` с `ssh_cidrs` и `key_name`. Если
   файла нет, `demo.sh` копирует его из `envs/arm-article`. Закрытый ключ
   этой пары нужен ssh: он должен быть в ssh-agent или его путь задают в
   `BENCH_SSH_KEY`. Без ключа `extend` продлит сторожа на этом компьютере,
   но не сможет перевести таймеры выключения на самих машинах.
2. В `ansible/secrets.yml` (образец — `secrets.example.yml`) нужны, кроме
   паролей бенчмарка:
   - `demo_password` — не короче 12 символов;
   - `grafana_admin_password` — не короче 10, администратор Grafana, его
     зрителям не дают;
   - `grafana_viewer_password` — не короче 10, вход только на чтение для
     пользователя `demo`; этот пароль можно отдать Александру.
3. Создать хранилище данных: пустой закрытый бакет и роль для машин. Стоит
   ноль, пока в бакете нет данных.

```bash
bench/aws/demo.sh data-init
```

Бакет закрыт от публичного доступа, шифруется, пускает только по TLS.
Роль машин может читать и писать только префикс `datasets/` этого бакета.

#### 1.10.3 Показ

```bash
bench/aws/demo.sh up                          # поднять, восстановить данные, запустить нагрузку
bench/aws/demo.sh tunnel                      # ssh-туннель, Grafana на http://localhost:3000
bench/aws/demo.sh down                        # всё удалить, данные в S3 остаются
```

- `up` спрашивает подтверждение плана terraform (`--yes` — без вопроса).
  Если в S3 есть сохранённый набор, он восстанавливается за минуты. Если
  набора нет (первый раз) или указан `--fresh`, данные грузятся с нуля, это
  намного дольше; в конце скрипт напомнит сделать `save`.
- До запуска машин `up` проверяет: в AWS нет машин демо, о которых этот
  компьютер не знает (иначе демо уже кто-то поднял); сохранённый набор
  подходит к текущим версиям MariaDB и пары; S3 отвечает. Любая ошибка S3,
  кроме «набора нет», останавливает `up`, а не запускает загрузку с нуля.
- `provision` повторяет настройку на живом стенде и не трогает уже
  загруженные данные (`--restore` или `--fresh` — только явно; `--fresh`
  на восстановленном стенде запрещён).
- В конце `up` печатает адрес Grafana, логин `demo`, команду туннеля и время,
  когда стенд удалит себя сам. Повторно это показывает `demo.sh url`,
  общее состояние — `demo.sh status`.
- Grafana работает по обычному HTTP. По умолчанию порт 3000 снаружи закрыт,
  и смотреть можно только через ssh-туннель (`demo.sh tunnel` или напечатанная
  команда `ssh -N -L ...`). Это самый безопасный вариант.
- Если Александру нужно открыть Grafana у себя без ssh, при подъёме даётся
  его адрес: `up --grafana-cidr 203.0.113.7` (одиночный адрес станет `/32`,
  можно несколько флагов, шире `/8` нельзя). Порт откроется только для этих
  адресов. Пароль при этом идёт открытым текстом, поэтому давайте узкие адреса
  и только пароль зрителя.
- Анонимного входа нет. Пользователь `demo` имеет роль Viewer: смотрит
  дашборды, ничего не меняет. Сразу после входа он видит демо-дашборд
  `cdc-demo-story`; инженерный `cdc-demo` открывается из списка дашбордов.
  Администратор — `admin` с паролем `grafana_admin_password`.

Нагрузку можно остановить и запустить снова, не трогая данные:

```bash
bench/aws/demo.sh provision --tags load -e demo_load_action=stop
bench/aws/demo.sh provision --tags load -e demo_load_action=start
```

Всплеск записи на 3 минуты (2000 транзакций/с, потом сам выключается):
зайти на клиент по ssh (адрес и ключ — в выводе `demo.sh url`) и выполнить
`sudo systemctl start cdc-demo-spike`.

Запросы руками на клиенте, через тот же ProxySQL, что и поток отчётов:

```bash
# отчёт из bench/queries: уходит на реплику DuckDB (hostgroup 30)
sudo sh -c 'mariadb --defaults-file=/etc/cdc-demo/report-proxysql.cnf -t < /etc/cdc-demo/queries/report/01_group_by_bucket.sql'
# поиск по индексу: остаётся на OLTP-сервере InnoDB (hostgroup 10)
sudo sh -c 'mariadb --defaults-file=/etc/cdc-demo/app-proxysql.cnf -t < /etc/cdc-demo/queries/app/03_order_by_k.sql'
# куда ProxySQL отправил запросы
sudo mariadb --defaults-file=/root/.cdc-bench-proxysql.cnf -t -e "SELECT hostgroup, username, count_star, SUBSTR(digest_text,1,60) AS query FROM stats_mysql_query_digest ORDER BY hostgroup"
```

Остальные отчёты лежат рядом в `/etc/cdc-demo/queries/report/`.

#### 1.10.4 Таймер: стенд не останется включённым случайно

- По умолчанию стенд живёт 4 часа от `up`, затем сторож удаляет его сам.
  Срок при подъёме: `up --hours 6`.
- Продлить на ходу: `demo.sh extend 2` — стенд проживёт не меньше 2 часов
  от текущего момента; уже назначенный срок `extend` никогда не сокращает.
  Предел — 12 часов от подъёма (`DEMO_MAX_HOURS`), дальше `extend` откажет.
- Страховка на самих машинах: каждая выключается через 2 часа после срока
  сторожа, даже если управляющая машина недоступна, и при выключении AWS
  удаляет её вместе с диском. Остаётся только security group (она бесплатна)
  и запись в состоянии terraform, поэтому `down` всё равно нужен.
- Если `up` упал на середине (при запуске машин или при настройке), стенд
  не остаётся висеть на 4 часа: срок сокращается до 90 минут от момента
  сбоя. Успешный `provision` после исправления возвращает обычный срок.
- `demo.sh status` показывает срок, жив ли сторож на этом компьютере и
  сколько машин и дисков демо видит AWS.
- `down` удаляет все машины, диски и security group и проверяет, что
  в состоянии terraform ничего не осталось. Бакет с данными и роль `down` не
  трогает. Сторожа удалённого стенда `down` тоже останавливает, поэтому
  `up` сразу после `down` безопасен.

#### 1.10.5 Набор данных: создать и обновить

```bash
bench/aws/demo.sh up --fresh                  # первый раз: данные с нуля
bench/aws/demo.sh save                        # сохранить их в S3
bench/aws/demo.sh data-status                 # что сохранено, размер, цена в месяц
```

`save` на работающем стенде:

1. останавливает нагрузку;
2. ждёт, пока CDC применит все транзакции OLTP-сервера (после позиции CDC
   в binlog не должно остаться ни одной транзакции), и сверяет число строк
   во всех таблицах на обеих сторонах;
3. выключает CDC, запоминает его контрольную точку, удаляет на OLTP-сервере
   binlog до файла этой точки, выключает MariaDB на обоих серверах и
   упаковывает каталоги данных (`tar` + `zstd`) прямо в S3;
4. снова запускает MariaDB и CDC, даже если упаковка не удалась;
5. проверяет, что обе части лежат в S3 и не пустые, и только тогда пишет
   манифест (версии MariaDB и пары, sha256 модулей, контрольная точка CDC,
   число строк) и переключает `current.json` на новый набор; предыдущий набор
   остаётся запасным, более старые удаляются;
6. снова запускает нагрузку, в том числе после неудачного сохранения.

Демо стоит на паузе несколько минут. Если до самоудаления стенда меньше
часа, `save` откажет и попросит сначала `extend`. Обновлять набор нужно после смены версии
MariaDB, пары движок+CDC или размера данных: `up` сверяет манифест с текущими
версиями и откажется восстанавливать несовместимый набор, а сообщение
подскажет `up --fresh` и `save`.

Удалить набор, бакет и роль совсем (стенд при этом должен быть удалён):

```bash
bench/aws/demo.sh data-destroy --yes
```

#### 1.10.6 Почему архив в S3, а не снимки EBS

Рассматривали три способа: грузить данные каждый раз заново, снимки дисков
EBS и архив каталогов данных в S3. Выбран архив в S3:

- Снимок EBS восстанавливается «лениво»: диск появляется сразу, но блоки
  подтягиваются из S3 при первом чтении. Первые минуты демо шли бы на
  медленном диске, а CDC и DuckDB как раз читают всё. Чтобы этого не было,
  нужен платный Fast Snapshot Restore или полное прогревание диска, что
  занимает столько же, сколько распаковка архива.
- Для снимков пришлось бы вынести каталог данных на отдельный диск и менять
  роли `common`/`mariadb`, которыми сейчас пользуется бенчмарк. Архив ничего
  в этих ролях не меняет.
- Архив в S3 стоит дешевле снимков ($0.023 против $0.05 за ГБ в месяц),
  сжат zstd и не зависит от зоны и типа диска.

Почему восстановленная реплика продолжает CDC без снапшота: при `save` CDC
останавливается штатно, его контрольная точка лежит внутри DuckDB в каталоге
данных реплики. При восстановлении в конфиг CDC пишется исходная позиция
bootstrap из манифеста (она входит в «паспорт» потока, менять её нельзя, см.
`docs/cdc-replica-setup.md` в dt-plugin), и плагин продолжает с контрольной
точки. Сам файл bootstrap плагину не нужен, поэтому binlog удаляются до файла
контрольной точки и архив не растёт от сохранения к сохранению. Перед
включением CDC восстановление сверяет контрольную точку и паспорт потока
с манифестом и проверяет, что нужный binlog есть на OLTP-сервере; после
запуска нагрузки — что CDC подключён и позиция ушла дальше сохранённой.
Доступ к бакету есть только у OLTP-сервера и реплики, у клиента с Grafana
его нет.

#### 1.10.7 Сколько это стоит

- Хранение набора: S3 Standard, $0.023 за ГБ в месяц. 8 таблиц по 10 млн
  строк после сжатия занимают 19,6 ГБ на обе машины (реплика 7,5 ГиБ,
  OLTP-сервер 10,7 ГиБ), около $0.45 в месяц. Точная цифра —
  в `demo.sh data-status`.
- Скачивание из S3 на машины в том же регионе (us-east-1) бесплатно,
  запросы к S3 стоят центы.
- Стенд во время показа: две m7g.2xlarge и одна m7g.xlarge с дисками gp3,
  около $0.92 в час по прайсу AWS для us-east-1: машины $0.816, диски
  (440 ГБ gp3 и оплачиваемая скорость сверх 125 МБ/с) $0.089, три публичных
  IPv4 $0.015.

#### 1.10.8 Сколько ждать от `up` до живой Grafana

Замерено на AWS (m7g, us-east-1), каждый вариант одним запуском:

| Этап | С набором из S3 | С нуля (`--fresh`) |
|---|---|---|
| Машины, ssh, cloud-init | 1 мин | 1 мин |
| Данные | 1 мин распаковки | 7 мин sysbench prepare и 9,4 мин копии в DuckDB |
| Всё вместе до живой Grafana | **13,9 мин** | **30 мин** |

`save` занимает 5–6 минут, из них около 3 минут MariaDB остановлена и
демо стоит; `down` — около минуты.

#### 1.10.9 Что проверено на AWS

Проверено на реальном стенде:

- `data-init` и `data-destroy --yes`: бакет, роль и instance profile
  создаются и удаляются целиком; после удаления `data-status` и `up`
  просят сначала `data-init`;
- `up` с нуля одним запуском на итоговом коде и `up` с восстановлением
  из S3, оба до живой Grafana;
- после восстановления CDC продолжает с сохранённой контрольной точки, хотя
  binlog до неё удалены; строки на обеих машинах сходятся (8 × 10 млн);
- `save` после подъёма с нуля и после настройки в режиме
  `demo_manage_oltp=false`: проверка «CDC догнал», сверка строк, выгрузка
  в S3, повторный запуск MariaDB, CDC и нагрузки; неудачный `save`
  возвращает стенд в рабочее состояние и не трогает сохранённый набор;
- нагрузка держит 200 транзакций/с (p95 около 4,5 мс), всплеск 2000
  транзакций/с CDC применяет с отставанием около секунды;
- ProxySQL: все отчёты Q1, Q2, Q4–Q8 уходят на реплику DuckDB, поиск по
  индексу Q3 остаётся на OLTP-сервере;
- Grafana 13.3.3: вход `demo` с ролью Viewer, демо-дашборд открывается
  первым, оба дашборда показывают живые данные, анонимного доступа нет;
  вход администратора;
- `status`, `url`, `tunnel`, `extend` (не сокращает срок, отказывает дальше
  12 часов), повторный `provision`, остановка и запуск нагрузки, `down`,
  `data-status`;
- режим `demo_manage_oltp=false` на машинах стенда, как на чужих серверах:
  у реплики удалены оба файла CA, плейбук взял CA с OLTP-хоста, и CDC после
  `SET GLOBAL duckdb_cdc_enabled=ON` подключился к источнику по TLS
  (пользователь `duckdb_cdc` пускается только по TLS) и догнал его;
- отказы: второй `up` при живом стенде, неверные `--hours` и
  `--grafana-cidr`, неизвестный ключ, `provision --fresh` на
  восстановленном стенде, `data-destroy` без `--yes` и при живом стенде;
- таймер: сторож сам удаляет стенд в назначенный срок, после этого AWS не
  видит ни машин, ни дисков `htap-demo`;
- страховка на самих машинах: тот же таймер выключения, поставленный
  с коротким сроком (`bench/aws/stand.sh demo htap-demo arm 1`), через час
  выключил все три машины, и AWS удалил их вместе с дисками раньше срока
  сторожа; после этого `down` убрал security group и состояние terraform.

Не проверено на AWS:

- 12 часов непрерывной нагрузки: binlog на OLTP-сервере ограничен 100 ГБ
  (`binlog_space_limit` в `ansible/vars/demo_aws.yml`) при диске 200 ГБ;
- установка на собственные машины Александра (`inventories/magento`)
  с новой, пустой репликой. В режиме `demo_manage_oltp=false` плейбук не
  создаёт таблицы DuckDB, не делает начальный снапшот и не включает CDC:
  это шаги внешней команды (`docs/demo-contract.md`, §9). На AWS этот режим
  проверен только на реплике, которую до этого настроил подъём с нуля.

## 2. Ревизия legacy-инфраструктуры

> Каталоги `deploy/` и `measure/`, которые разбирает этот раздел, удалены из дерева: в скриптах были зашиты адреса удалённых машин, ssh без проверки ключа хоста и очистка каталога данных. Раздел оставлен как карта того, откуда взята логика ролей; сами файлы — в истории Git (последний коммит с ними — `7713b3e`).

> **Рамка.** Часть 2 — отчёт от 2026-12-13 по коммиту `28cbcee` (ветка `infra/rework`). Всё, что ниже, — историческое состояние на ту дату: с тех пор репозиторий перестроен (`terraform/modules` + `envs`, роли `ansible/roles`, каталог `local/`). Актуальное устройство стенда — часть 1; ссылки внутри части 2 — на её же разделы (§2.N).

**Ревизия:** ветка `infra/rework`, коммит `28cbcee` (initial import), 135 файлов в git.
**Дата анализа:** 2026-12-13.
**Что это:** анализ существующего стенда перед переписыванием на Terraform-модули + Ansible-роли + `local/`. Ничего не удалялось, не переписывалось и не запускалось.

> Важно: пока шёл анализ, репозиторий уже перестраивали другие агенты. В рабочем дереве `terraform/main.tf` удалён, а tfvars перенесены в `terraform/envs/...` (staged, не закоммичено). Этот отчёт описывает **состояние коммита `28cbcee`** — именно его ревизовали; в §2.5 отмечено, что из legacy-структуры куда переезжает.

### 2.1 Как читать отчёт

Статусы скриптов:

| Статус | Значение |
|---|---|
| **живой** | Логику можно взять в Ansible/локальный стенд после замены хостов, секретов и путей; версия MariaDB/плагина соответствует цели или не влияет |
| **устаревший** | Работает только на старом стенде: MariaDB 11.4.14, один `ha_duckdb.so`, старые IP/пути; для 13.2.1 и пары `.so` не годится |
| **сломан** | Ссылается на отсутствующий файл или содержит синтаксическую ошибку; в текущем виде не запускается |
| **одноразовый / chaos** | Опасный эксперимент (kill -9, `rm -rf` datadir, tmpfs); допустим только на одноразовом стенде и только вручную |
| **дубль** | Повторяет другой файл почти построчно; оставить один параметризованный вариант |

Термины: **par** — пара модулей `ha_duckdb.so` + `duckdb_cdc.so`; **stand** — кластер src/rep/cli; **CKL** — серия экспериментов compaction-kill (по именам скриптов); **pr17** — повторение статьи DBTrail/ProxySQL.

### 2.2 Короткий вывод

1. **AWS-стенд восстановим, локального стенда в репозитории на ту дату не было.** Для AWS были 20 tfvars, `cdcas_deploy.sh` (13.2.1 + par + CDC), `cdcart_deploy.sh` (статья), `measure/` (HTAP, threads, CH-benCH). Для homelab не было ничего: ни `ansible/`, ни `local/`, ни compose, ни Dockerfile, ни одного скрипта, который поднимает стенд без ssh на AWS-хосты. Сейчас это не так — см. часть 1.
2. **Рабочая версия — только `cdcas_*` и `cdcart_deploy.sh`.** Все 24 файла `cdc2_*`/`cdc_drain_*` — стенд кластера 2 на MariaDB 11.4.14 с одним `.deb`-плагином; для 13.2.1 их надо переписывать, а не переиспользовать.
3. **Пять ссылок ведут на отсутствующие файлы**, ещё пять отсутствующих артефактов (`duckdb.cnf`, `env.sh`, `hosts_*.json`, `secrets.env`, `so_*`) нужны для запуска: см. §2.4.4.
4. **`libatomic1` не ставит ни один скрипт** — без него `ha_duckdb.so` не грузится; это блокер любого стенда, включая локальный.
5. **`cdcas_deploy.sh` не устанавливает MariaDB** и не вызывает `cdcas_s1_base.sh`; установка сервера 13.2.1 — отдельный ручной шаг. `cdcart_deploy.sh` не ставит ни MariaDB, ни sysbench, а ProxySQL качает только `arm64`.
6. **48 файлов в deploy — это 41 `.sh`, 5 `.py`, 2 `.lua`**, а не 48 bash-скриптов. Из них 7 пар почти точных дублей (плюс 18 точных дублей в `measure/`, см. §2.6.5).
7. **20 tfvars — это 12 кластеров, 4 полных дубля и несколько почти-дублей**; три формы делят workspace `htap-as2`, четыре — `htap-cdc2`. `main.tf` содержит захардкоженный backend-путь, `ssh_cidrs` одного IP, `key_name` и AMI; как модуль он не годится.
8. **Замеры в основном уже сняты** (подтверждение — docs движка: live ~80k tx/s, drain ~120k, статья DBTrail повторена, CH-benCH, часовой прогон, online compaction). В репозитории нет ни сырых данных, ни `REPORT.md`; часть плана (A/B шагов 2/4 на S1, точная saturation-лесенка, большая таблица 20M) в infra-скриптах не подтверждена.
9. **Статья DBTrail воспроизводится частично:** железо, ProxySQL 3.1.12, 8×10M, 400 tps, R1/R2/R3 и `match_pattern` совпадают; нет самого DBTrail, hop-теста, hostgroup 20 и согласованного пароля `monitor`; наш аналог — CDC-плагин вместо нативной репликации.
10. **Опасное наследие:** фиксированные seed (42299, 777), отсутствие локов во всех `cdcas_*` драйверах, `rm -rf /var/lib/mysql` с единственной копией в `/srv`, `kill -9` в chaos-скриптах, bind-mount datadir источника в `/dev/shm`. Всё это перечислено в §2.12 с рекомендациями.

### 2.3 Метод и границы

| Что | Сколько | Как смотрели |
|---|---|---|
| `deploy/` | 48 файлов (41 `.sh`, 5 `.py`, 2 `.lua`) | прочитаны целиком, построена таблица, посчитаны дубли (Jaccard по токенам), проверены ссылки на соседние файлы |
| `terraform/` | `main.tf` (181 строка) + 20 tfvars | прочитаны целиком, сверены машины/AMI/workspace, отмечены дефекты с номерами строк |
| `measure/` | 64 файла в 3 каталогах | прочитаны целиком, сгруппированы, найдены точные дубли |
| `docs/` | 1 файл, 121 строка | прочитан; сопоставлен с docs движка в локальном checkout |
| Git | 1 коммит, 135 tracked files, ветки `main` и `infra/rework` на одном коммите | `git log`, `git ls-files`, `git status` |

Внешние источники для §2.7: процедура статьи DBTrail ([docs/benchmarks/htap-mariadb-proxysql.md](https://github.com/dbtrail/dbtrail/blob/main/docs/benchmarks/htap-mariadb-proxysql.md)), анонс ([proxysql.com](https://proxysql.com/blog/htap-mariadb-proxysql)) и повторный замер ([proxysql.com](https://proxysql.com/blog/mariadb-htap-measured-again)).

Ограничения:

- в AWS не ходили, `terraform apply/plan` не запускали, скрипты не исполняли (правила задачи);
- `terraform validate` не делали: `main.tf` на момент проверки уже удалён другим агентом, а провайдеры требуют `init`;
- сырые результаты замеров лежат на прежнем AWS-хосте в `~/bench-artifacts/cdc-limits/`, в репозиторий не попали; выводы о снятых замерах — по docs движка и по плану, а не по сырым данным;
- homelab-сервер с этой машины недоступен, старый Ansible искали только на локальных дисках (§2.10).

### 2.4 deploy/: карта 48 файлов

#### 2.4.1 Семейства

| Семейство | Файлов | Версия и схема | Назначение | Вердикт |
|---|---|---|---|---|
| `cdc2_*` + `cdc_drain_node_fancy_kmb.sh` | 24 | MariaDB **11.4.14**, один `ha_duckdb.so` из `.deb`, ssh по IP из `cdc2_lib.sh` | кластер 2: deploy, drain/live-лесенки, compaction, kill-тесты | **устарело** целиком; годятся только идеи snapshot/gate/анализа |
| `cdcas_*` | 23 | ставит **13.2.1** только `cdcas_s1_base.sh`; par `.so`; стенды as2/as3; хосты из `hosts_$STAND.json` | замеры apply speed: live/drain/paced/source-only/collect | **живые**, но без локов, установки MariaDB и части файлов |
| `cdcart_deploy.sh` | 1 | 13.2.1 + par; статья DBTrail | повтор статьи: source + ProxySQL + DuckDB-реплика + R1/R2/R3 | **живой** и главный для статьи; ARM64-only, MariaDB/sysbench не ставит |

#### 2.4.2 Старый стенд кластера 2 (`cdc2_*`)

| Файл | Что делает | Статус | Связи, дубли | Захардкожено | Внешние зависимости |
|---|---|---|---|---|---|
| `cdc2_lib.sh` | Переменные стенда, ssh/scp-хелперы, `ssql`/`rsql`, путь лока | устаревший | база для всех `cdc2_*` | 3 public IP (адреса убраны), 3 private (172.31.x), `A=/home/ubuntu/bench-artifacts/cdc-limits/c2`, `PKG_DIR=/tmp/claude-1000/.../cdcpkg/114`, `cluster2.lock` | ssh, scp |
| `cdc2_01_setup.sh` | Базовый setup трёх хостов: пакеты, репозиторий MariaDB, sysctl, `/srv/cdc` | устаревший | частично `cdcas_s1_base.sh` | репозиторий `11.4.14`, `/srv/cdc`, hostname `cdc-src`, private IP | ssh, apt |
| `cdc2_02_db.sh` | TLS на 30 дней, `source.cnf`, пользователи, установка `mariadb-server` на src и `.deb` плагина на rep | устаревший | `cdcas_deploy.sh` (stages TLS/replica), `cdcart_deploy.sh` | server-id 101, BP 64G, redo 8G, io 8000/16000, max_connections 1000, `/etc/mysql/tls`, `/srv/cdc` | openssl, scp, ssh, apt |
| `cdc2_03_prepare.sh` | Генерит `workload.lua` и `client_env.sh`, запускает sysbench prepare 8×10M | устаревший | `cdcas_deploy.sh` stage prepare, `cdcart_deploy.sh` | 8 таблиц, 10M строк, threads 8, **seed 42299** (строка 25), `/srv/cdc`, БД `cdc_bench` | sysbench |
| `cdc2_04_snapshot.sh` | Ждёт 5 с стабильный binlog, пишет позицию, создаёт DuckDB-таблицы из `SHOW CREATE TABLE`, dump/load 8 таблиц | живой | snapshot в `cdcas_deploy.sh`, `cdcart_deploy.sh`, `resnap.sh` | 8 таблиц, `/srv/cdc`, `sbtestN`, ожидание 5 с | mariadb-dump, mysql, ssh, scp |
| `cdc2_05_enable.sh` | `z90-duckdb-cdc.cnf` со старым `plugin-load-add=DUCKDB_CDC=ha_duckdb.so`, spool 8G, batch 32M, restart и проверка | устаревший | enable в `cdcas_deploy.sh`, `cdcart_deploy.sh` | server-id 112405, stream `cdc-limits`, БД `cdc_bench`, spool 8G, batch 32M, `/var/lib/mysql/duckdb_cdc` | ssh, systemctl |
| `cdc2_05_ladder_v4.sh` | Live-лесенка: restart, catch-up, сбор метрик, sysbench с `--rate`, ожидание drain, sha-гейт | сломан | нет | 8 таблиц, `/srv/cdc`, `cdc_bench`, **seed = rate** (строка 85), drain 1200 с | sysbench, ssh, scp + **нет** `cdc_node_collect.sh` |
| `cdc2_age.py` | Считает возраст данных по `probe_1s.txt`, `timing.txt`, `source_rate.txt` | живой | только анализ | формат каталога `rate_*` | python3 |
| `cdc2_ckl_analyze2.py` | Разбор `samples.txt`: WAL, размер БД, CPU, возраст, longest stop, position compaction | живой | анализ CKL-сессий | поля `samples.txt`, `timing.txt`, `source_rate.txt` | python3 |
| `cdc2_ckl_drain_kmb.sh` | Drain-сессия: `apply_hold`, заливка N tx, снимок datadir, прогон node по spec, гейт | устаревший | 99 % совпадает с `cdc2_oc_drain.sh` | N=3M, **seed 777** (строка 69), `/srv/cdc`, spec-формат | sysbench, ssh, python3 + **нет** `cdc_drain_analyze.py` |
| `cdc2_ckl_node2.sh` | Сэмплер реплики раз в 1 с: `Duckdb_cdc_*`, WAL/DB, CPU, `pos_rows` | живой | `collect`-роль | `/var/lib/mysql`, `_duckdb_cdc.checkpoints` | mariadb, stat, `/proc` |
| `cdc2_ckl_session2.sh` | Live-сессия с reader-снимком, killer-фазой, spec engine+cdc+flags, гейт | одноразовый/chaos | пересекается с `cdc2_final_live3.sh` | rate 25k, 210 с, `/srv/cdc` | sysbench, scp, python3, flock |
| `cdc2_final_live3.sh` | Обвязка live: подмена плагина, probe 1 с, query loop, killer, вызов лесенки | сломан | нет | `zzz-par.cnf`, `/srv/cdc`, label | ssh, scp, flock + **нет** `cdc2_05_ladder_mp.sh`, `cdc_ckpt_queryloop.sh` |
| `cdc2_gate.sh` | sha256 всех 8 таблиц на src и rep, `diff` | живой | дублируется блоками в лесенках и `cdcas_*` | 8 таблиц, чанки по 1M, параллелизм 4/2 | mysql, sha256sum |
| `cdc2_ins.lua` | Insert-only lua для sysbench | устаревший | нет | таблицы `sbtest9..12` при `t=9+uniform(0,3)` — при 8 таблицах это баг; id до 2e9 | sysbench |
| `cdc2_killer.sh` | Случайный `kill -9 mariadbd` каждые 25–65 с, restart, включение CDC | одноразовый/chaos | идея повторена в `killer_flush` и node-скриптах | интервал 25–65 с | kill, systemctl |
| `cdc2_killer_flush.sh` | `kill -9` в фазе `FLUSHING` при batches >= N | одноразовый/chaos | пересекается с `killer.sh` | 20–40 с, ожидание 120 с, 3 kill | kill, systemctl |
| `cdc2_metrics96.py` | Анализ mpstat/iostat/pidstat/RSS/probe за окно | живой, с правкой | `cdcas_analyze.py` частично | диск `nvme0n1`, раскладка `src/rep`, имена файлов | python3 |
| `cdc2_oc_drain.sh` | Drain с online compaction: hold/fill/snapshot/node/spec/гейт | устаревший | 99 % совпадает с `cdc2_ckl_drain_kmb.sh` | N=3M, seed 777, `/srv/cdc` | sysbench, ssh, python3 + **нет** `cdc_drain_analyze.py` |
| `cdc2_oc_drain_node.sh` | Node: удаляет datadir, восстанавливает снимок, tmpfs 24G, подмена пары `.so`, perf/strace, kill-ветки | одноразовый/chaos | 91 % совпадает с `cdc_drain_node_fancy_kmb.sh` | `/var/lib/mysql`, tmpfs 24G, `zz-drain-extra.cnf`, `drain_snap` | perf, strace, pidstat, iostat, mpstat, mount, kill |
| `cdc2_oc_probe3.sh` | Фрагментирует таблицы, ждёт N компакций, строит WAL-summary | сломан | нет | FRAG «1 2», rate 5000, 420 с, 40 раундов | sysbench, ssh, python3 + **нет** `cdc2_oc_node.sh` |
| `cdc2_restore_baseline.sh` | Возвращает baseline-плагин и конфиг из `/srv/cdc`, удаляет `duckdb_cdc.so`, ждёт catch-up | одноразовый | нет | `ha_duckdb_before_rowid.so`, `zzz-par_before_rowid.cnf` | ssh, systemctl, flock |
| `cdc2_source_max.sh` | Матрица saturation источника: 4/8 процессов × 32–128 потоков по 90 с | живой | пересекается с `cdcas_srconly*` | матрица 4×32, 4×64, 4×128, 8×64, 8×128; 90 с; seed 4242+i | sysbench, ssh, flock |
| `cdc_drain_node_fancy_kmb.sh` | Node-вариант без `db_bytes` и konline-ветки | одноразовый/chaos | 91 % дубль `cdc2_oc_drain_node.sh` | `/var/lib/mysql`, tmpfs 24G, `drain_snap` | perf, strace, pidstat, iostat, mpstat, mount, kill |

#### 2.4.3 Новый стенд apply speed (`cdcas_*`) и статья (`cdcart_*`)

| Файл | Что делает | Статус | Связи, дубли | Захардкожено | Внешние зависимости |
|---|---|---|---|---|---|
| `cdcart_deploy.sh` | Deploy статьи: source (sbtest, app/monitor/bench/duckdb_cdc), replica (par `.so`, `duckdb.cnf`), client (mariadb-client, bc, **ProxySQL 3.1.12 arm64**, hostgroups 10/30), prepare, snapshot, enable | живой | использует `$A/scripts/{run,lag,collect}.sh` (лежат в `measure/pr17_htap`) | `proxysql_3.1.12-ubuntu24_arm64.deb` (строки 113–114), `~/fancy-duckdb-engine/duckdb.cnf`, `/srv/as`, `hosts_as2.json`, 8 таблиц, server-id 112405, 16G memory limit, spool 8G, admin/admin | sysbench (не ставит), mariadb-dump, proxysql, openssl, scp |
| `cdcas_analyze.py` | Разбор одного run: meta, sysbench, status-серия, mpstat/pidstat, queries | живой | заменяет `cdc2_metrics96.py` | имена `meta.txt`, `status.txt`, `rep/cdc_status.txt`, `q.*` | python3 |
| `cdcas_collect.sh` | Сэмплеры на ноде: mpstat, iostat, vmstat, pidstat, RSS, статусы | живой, дубль | 86 % с `cdcas_collect2.sh` | `/proc`, `pidof mariadbd` | mpstat, iostat, vmstat, pidstat |
| `cdcas_collect2.sh` | То же + размеры `__duckdb.db` и `.wal` | живой, предпочтительный | дубль `cdcas_collect.sh` | те же | те же |
| `cdcas_deploy.sh` | Deploy as2/as3 по `hosts_$STAND.json`: TLS, source.cnf (binlog-space-limit 150G, buffer pool по стенду), replica (par `.so` + `duckdb.cnf`), prepare 8×10M, snapshot, enable | живой | использует `cdcas_s1_base.sh` (не вызывает), `so_arm`/`so_x86`, `~/fancy-duckdb-engine` | только as2/as3, `/srv/as`, `so_arm`/`so_x86`, server-id 112405, spool 8G, 16G, `cdc-src` в `/etc/hosts` | ssh, scp, python3, sysbench, mariadb-dump; **MariaDB и libatomic1 не ставит** |
| `cdcas_drain_node.py` | Node drain: удаляет datadir, копирует снимок, пишет `z95-drain.cnf`, drop caches, меряет | живой, destructive | вместе с `cdcas_drain_session.sh` | `/srv/as/drain_snap`, `/tmp/z95-drain.cnf`, 3600 с | python3, systemctl |
| `cdcas_drain_session.sh` | Оркестрация drain: catch-up, hold, заливка N tx, снимок, N прогонов | живой, **без лока** | нет | `/srv/as`, threads 128, seed по времени | sysbench, ssh |
| `cdcas_live.sh` | Live-драйвер: сборщики, опционально запросы напрямую на реплику, sysbench `workload.lua`, catch-up | живой, **без лока** | база для `live2..live5` | `/srv/as`, формат `hosts_*.json` | sysbench, ssh |
| `cdcas_live2.sh` | Live + `READER_AT` (долгий читатель на реплике) | дубль | 93 % с `live.sh` | те же | те же |
| `cdcas_live3.sh` | Live2 с `oltp_update_index` | дубль | 99 % с `live2.sh` | те же | те же |
| `cdcas_live4.sh` | Live2 с `rowupd.lua`/`CDC_N` | дубль | 99 % с `live2.sh` | те же | те же |
| `cdcas_live5.sh` | Live4 с `-N` в другом месте команды запроса | дубль | 99 % с `live4.sh` | те же | те же |
| `cdcas_paced.sh` | Paced replay: rep_set, hold, заливка через srconly, release с `reader_max_tps`, сэмплы, запросы | живой, **без лока** | пересекается с `cdcas_drain_session.sh` | `/srv/as`, `$SB_PW` | ssh, python3, bc, tar |
| `cdcas_paced_ui.sh` | Paced с `oltp_update_index` | дубль | 99 % с `paced.sh` | те же | те же |
| `cdcas_rep_set.sh` | Рестарт реплики с доп. cnf, включение CDC, ожидание catch-up | живой | использует `hosts_$STAND.json` | `/etc/mysql/mariadb.conf.d/z96-exp.cnf`, unquoted `$STAND` в python -c | ssh, scp, python3 |
| `cdcas_rep_set2.sh` | WIP-вариант с проверкой позиции | сломан | дубль `rep_set.sh` | двойной вызов `ssh … ssh …`, unquoted `$STAND` | ssh, python3 |
| `cdcas_rowupd.lua` | UPDATE пачкой по `CDC_N` строк за событие | живой | нет | `CDC_N` по умолчанию 10 | sysbench |
| `cdcas_s1_base.sh` | Ставит MariaDB **13.2.1** (server, test, SDK), build-deps, sysbench, gdb, perf, sysctl; выключает сервис | живой | база для всех стендов; не вызывается из deploy | репозиторий `archive.mariadb.org/mariadb-13.2.1`, `/srv/as`, IP аргументом | ssh, apt |
| `cdcas_src_tmpfs.sh` | Переносит datadir источника в `/dev/shm` (bind-mount) и обратно | одноразовый/chaos | нет | `/dev/shm/mysql`, `binlog-space-limit=60G` | rsync, mount, ssh |
| `cdcas_srconly.sh` | Source-only open-loop, mpstat/pidstat, опционально perf | живой, дубль | база для `srconly2..4` | `/srv/as`, список статусов | sysbench, perf, ssh |
| `cdcas_srconly2.sh` | + `DB`/`TBL`/`TSZ` | дубль | 96 % с `srconly.sh` | те же | те же |
| `cdcas_srconly3.sh` | + `--call-graph dwarf` и `perfcg` | дубль | 98 % с `srconly4.sh` | те же | те же |
| `cdcas_srconly4.sh` | + `LUA`/`CDC_N` (умеет rowupd) | дубль, самый общий | база для merge | те же | те же |
| `cdcas_srconly_ui.sh` | Source-only с `oltp_update_index` | дубль | 99 % с `srconly.sh` | те же | те же |

#### 2.4.4 Чего не хватает для запуска

| Кто ссылается | Отсутствует | Последствие |
|---|---|---|
| `cdc2_05_ladder_v4.sh` (строки 12–14) | `cdc_node_collect.sh` | лесенка не стартует |
| `cdc2_final_live3.sh` (строки 32, 37) | `cdc_ckpt_queryloop.sh`, `cdc2_05_ladder_mp.sh` | обвязка не запускается |
| `cdc2_oc_drain.sh:98`, `cdc2_ckl_drain_kmb.sh:98` | `cdc_drain_analyze.py` | прогоны идут, анализ падает |
| `cdc2_oc_probe3.sh:45` | `cdc2_oc_node.sh` | probe не запускается |
| `cdcas_deploy.sh:110`, `cdcart_deploy.sh:88` | `~/fancy-duckdb-engine/duckdb.cnf` | deploy реплики падает на scp; файл в `.gitignore` (`*.cnf`) |
| все `cdcas_*` | `hosts_$STAND.json`, `env.sh`, `secrets.env`, `so_arm/`, `so_x86/` | драйверы не знают хостов и путей к `.so`; генерятся вручную |
| `measure/pr17_htap/*` | `env.sh`, `~/bench/{run,lag,collect}.sh`, `results/` | скрипты статьи не самодостаточны |
| `measure/threads_rerun2/setup5b.sh` | `gotpc-src`, Go 1.25.4, `hosts_as5.json` | CH-benCH не собрать |
| `cdcas_s1_base.sh`, `cdcart_deploy.sh` | `libatomic1` | `.so` не грузится; ни один скрипт его не ставит |
| `cdcart_deploy.sh` | MariaDB 13.2.1, sysbench | stage prepare падает на чистой машине |

#### 2.4.5 Что захардкожено (сводно)

| Категория | Значения | Где |
|---|---|---|
| IP-адреса | `54.167.74.151`, `54.80.35.36`, `44.201.142.29`, `172.31.94.89`, `172.31.86.166`, `172.31.85.204` | `cdc2_lib.sh:2-7` |
| Пути | `/home/ubuntu/bench-artifacts/cdc-limits/...`, `/srv/cdc`, `/srv/as`, `/var/lib/mysql`, `~/fancy-duckdb-engine`, `/tmp/claude-1000/...` | почти все deploy |
| Размеры и лимиты | 8 таблиц × 10M, backlog 3M, spool 8G, batch 32M, BP 64G/20G/6G, redo 8G/4G/2G, io 8000/16000, DuckDB memory 16G, tmpfs 24G | cdc2/cdcas/cdcart |
| Имена и ID | `cdc_bench`, `sbtest`, stand as2/as3, stream `cdc-limits`/`cdc-as2`/`cdc-art`, server-id 101/112405/3, кластеры `htap-*` | deploy + tfvars |
| Версии | MariaDB 11.4.14 (cdc2) и 13.2.1 (cdcas_s1_base), ProxySQL 3.1.12, sysbench 1.0.20, Go 1.25.4, DuckDB 2.0.1 | deploy + measure |
| Пользователи и пароли | `admin/admin` (ProxySQL), `monitor/monitor` (pr17 lag), генерируемые `secrets.env`, `client_env.sh` | cdcart:118, `measure/pr17_htap/lag.sh:7`, deploy |

#### 2.4.6 Дубли и общие дефекты

**Почти точные дубли (Jaccard >= 90 %):** `cdc2_ckl_drain_kmb` ~ `cdc2_oc_drain` (99 %), `cdc2_oc_drain_node` ~ `cdc_drain_node_fancy_kmb` (91 %), `cdcas_live2` ~ `live3`/`live4`/`live5` (по 99 %), `cdcas_srconly` ~ `srconly_ui` (99 %), `srconly3` ~ `srconly4` (98 %), `cdcas_paced` ~ `paced_ui` (99 %), `cdcas_collect` ~ `collect2` (86 %). В `measure/` — 18 точных дублей между `pr17_htap`, `threads_rerun` и `threads_rerun2` (см. §2.6.5).

**Общие дефекты deploy:**

- оркестрация только через `ssh`/`scp` на AWS-хосты; ни инвентаря, ни идемпотентности, ни `trap` на откат (кроме drain-скриптов);
- `StrictHostKeyChecking=no` и `UserKnownHostsFile=/dev/null` — 56 вхождений, проверка host key отключена;
- пароли передаются аргументами `-p...`/`--mysql-password` и видны в `ps` (см. §2.11);
- `SET GLOBAL` (max_connections, prepared_stmt_count, duckdb_max_threads/memory_limit) меняет состояние всего сервера и не всегда восстанавливается;
- фиксированные seed (42299, 777, seed = rate) и отсутствие локов (см. §2.12);
- нет проверки версии MariaDB/плагина: скрипты печатают `@@version`, но не сравнивают с 13.2.1 и не проверяют `libatomic1`;
- `cdc2_05_enable.sh` грузит CDC как `ha_duckdb.so` (старая одномодульная схема), а целевая — `duckdb_cdc.so`.


### 2.5 Terraform: `main.tf` и 20 tfvars

#### 2.5.1 `main.tf` (181 строка, один модуль)

| Проблема | Строка | Следствие |
|---|---|---|
| `backend local { workspace_dir = /home/ubuntu/aurora-gg-orthus-tidb-perftest/perf_comparsion_scrpts/infra/cdc-limits/terraform.tfstate.d }` | 11 | `init` на другой машине пишет в несуществующий или чужой путь; state привязан к старому хосту и старой раскладке репозитория |
| `ssh_cidrs` по умолчанию `<личный адрес>/32` | 33–34 | стенд открыт только с одного личного IP; значение устаревает |
| `key_name` по умолчанию `orthus-bench-20260728T1639Z` | 38–39 | ключ должен существовать в аккаунте и регионе; имя личного ключа зашито |
| `ami_id` обязателен, значения — в tfvars (два разных AMI) | 43, 127 | AMI привязаны к `us-east-1`; нет lookup и версионирования |
| `subnet_id = sort(data.aws_subnets.az.ids)[0]` | 72 | произвольная подсеть default VPC; нет выбора подсети или AZ |
| `tags = { project = "cdc-limits" }` | 68 | все кластеры, включая `htap-as*`, помечены `cdc-limits` |
| egress `0.0.0.0/0`, `ip_protocol = -1` | 121 | неограниченный исходящий трафик |
| `ignore_changes = [ami, associate_public_ip_address, user_data]` | 148 | AMI нельзя обновить через `apply`; drift скрыт |
| default VPC + `data.aws_subnets` по AZ | 82–94 | в аккаунте без default VPC модуль не работает |
| нет backend на env, нет state locking, нет `terraform.lock.hcl` в git | весь файл | параллельные apply и дрейф версий провайдера |
| extra volume: device `/dev/sdf`, без `delete_on_termination` | 154–170 | после `destroy` остаётся unattached EBS (деньги) |
| output только `hosts` | 171–181 | нет Ansible-inventory; `hosts_*.json` собираются вручную |
| валидация `^htap-[a-z0-9-]{1,24}$` | 17–18 | конфликт с именами из плана (`TF_WORKSPACE=htap-cdc-as1` при `cluster=htap-as1`) |

#### 2.5.2 Формы кластеров (20 tfvars)

Обозначения: `8x` = m7i.8xlarge, `24x` = m7i.24xlarge, `2g` = m7g.2xlarge, `r7i2` = r7i.2xlarge, `r7a2` = r7a.2xlarge, `GP3(a/b)` = gp3 IOPS/MB/s. Все — `us-east-1`, `us-east-1c`. AMI: x86 `ami-0b9493369813fed42`, arm64 `ami-04766a25e3caffdc1`.

| Файл | Кластер (workspace) | source | replica | client | Что мерили | Актуальность |
|---|---|---|---|---|---|---|
| `cdc-as1.tfvars` | htap-as1 | m7i.8xlarge, 200G, GP3(3000/125) | — | — | S1: сборка x86 и drain.py-эксперименты (шаги 2/4), фикстуры | **актуальна** (one-node), но нужен build-хост или SDK |
| `cdc-as2-build.tfvars` | htap-as2 | m7g.2xlarge, 200G, GP3(3000/125) | c7g.8xlarge, 200G | m7g.xlarge, 40G | S2: arm-сборка плагина на реплике перед ресайзом | актуальна, но делит workspace с as2 и as2-small |
| `cdc-as2-small.tfvars` | htap-as2 | m7g.2xlarge | m7g.2xlarge | m7g.xlarge | S2 после ресайза (железо статьи) | **дубль `cdc-as2.tfvars`** |
| `cdc-as2.tfvars` | htap-as2 | m7g.2xlarge | m7g.2xlarge | m7g.xlarge | железо статьи; на нём же `cdcart_deploy.sh` (`hosts_as2.json`) | **актуальна** |
| `cdc-as3-big-rep4x.tfvars` | htap-as3 | m7i.24xlarge, 500G, GP3(16000/1000) | r7a.4xlarge, 200G, GP3(16000/1000) | m7i.8xlarge, 100G | saturation: 96 vCPU source + 16 vCPU replica | актуальна как вариант |
| `cdc-as3-big.tfvars` | htap-as3 | m7i.24xlarge | r7a.2xlarge | m7i.8xlarge | saturation с 96 vCPU source, 8 vCPU replica | актуальна как вариант |
| `cdc-as3.tfvars` | htap-as3 | m7i.8xlarge | r7a.2xlarge | m7i.4xlarge | S3 fast x86: live и saturation baseline | **актуальна** |
| `cdc-as4.tfvars` | htap-as4 | m7g.2xlarge | m7g.2xlarge | m7g.xlarge | копия железа статьи; `hosts_as4.json` нигде не используется | **не используется**, резерв и дубль |
| `cdc-as5.tfvars` | htap-as5 | m7g.2xlarge | m7g.2xlarge + extra 100G | m7g.xlarge | `threads_rerun2`: второй диск под `duckdb_tmp` (A/B tmpdir) | **актуальна**, extra volume нужен |
| `cdc-build.tfvars` | htap-cdcbuild | c7i.8xlarge, 300G, GP3(6000/500) | — | — | сборка плагина x86 до появления S1 | историческая, заменена `cdc-as1` |
| `cdc-limits-1000.tfvars` | htap-cdc | m7i.8xlarge | r7i.2xlarge, GP3(16000/1000) | m7i.4xlarge | вариант кластера 2 с 1000 MB/s у реплики | историческая, отдельных цифр в доках нет |
| `cdc-limits-pr17-big.tfvars` | htap-cdc-pr17 | m7i.8xlarge, 500G, GP16k | m7i.2xlarge, 200G, GP3(3000/125) | m7i.4xlarge, 40G | HTAP pr17 на быстром источнике (7000/8000 tps) | архив и для повторения статьи |
| `cdc-limits-pr17.tfvars` | htap-cdc-pr17 | m7i.2xlarge, 200G, GP3(3000/125) | m7i.2xlarge | m7i.xlarge, 40G | HTAP-статья на x86 (pr17) | архив и для повторения статьи |
| `cdc-limits.tfvars` | htap-cdc | m7i.8xlarge, 500G, GP16k | r7i.2xlarge, GP3(16000/750) | m7i.4xlarge | историческая форма; цифры кластера 2 в плане привязаны к `cdc-limits2` | историческая, архив |
| `cdc-limits2-big.tfvars` | htap-cdc2 | m7i.24xlarge | r7a.2xlarge | m7i.8xlarge | saturation кластера 2 | историческая, архив или вариант |
| `cdc-limits2-r7a.tfvars` | htap-cdc2 | m7i.8xlarge | r7a.2xlarge | m7i.4xlarge | S3 по плану (fast x86) | **актуальна** (переехала в `fast-x86`) |
| `cdc-limits2-r7a4x.tfvars` | htap-cdc2 | m7i.8xlarge | r7a.4xlarge | m7i.4xlarge | вариант с 16 vCPU репликой | актуальна как вариант |
| `cdc-limits2.tfvars` | htap-cdc2 | m7i.8xlarge | r7i.2xlarge | m7i.4xlarge | кластер 2: drain 98.5k, live 41k, paced 52–63k, q1 и запросы | историческая, архив |
| `cdc-limits3.tfvars` | htap-cdc3 | m7i.8xlarge | r7i.2xlarge | m7i.4xlarge | **точный дубль `cdc-limits2.tfvars`** под другим именем; отдельных цифр в доках нет | дубль, архив |
| `cdc-limits4-arm.tfvars` | htap-cdc4 | m7g.2xlarge, 200G, GP3(3000/125) | m7g.2xlarge | m7g.xlarge, 40G | железо статьи: источник ~5–6k, drain 63–66k, паузы компакции 15–26 с, повтор статьи, часовой прогон | **актуальна** (arm-article) |

#### 2.5.3 Наблюдения по формам

- **12 кластеров на 20 форм.** Совпадающие workspace: `htap-as2` — 3 формы, `htap-as3` — 3, `htap-cdc` — 2, `htap-cdc2` — 4, `htap-cdc-pr17` — 2. Одновременно в одном workspace может существовать только одна форма; при переключении tfvars `terraform` изменит существующие инстансы, а не создаст новые.
- **Дубли:** `cdc-as2-small` = `cdc-as2`; `cdc-limits3` = `cdc-limits2`; `cdc-as4` почти равен `cdc-limits4-arm`; `cdc-limits2-r7a` почти равен `cdc-as3`; `cdc-build` частично закрыт `cdc-as1`.
- **Рабочие формы:** `one-node` (as1), `arm-article` (as2 и limits4-arm), `fast-x86` (as3 и limits2-r7a), `build` (историческая), `temp-disk` (as5 с extra volume). Остальное — исторические кластеры и варианты saturation.
- **AMI:** x86-формы (`as1`, `as3`, `pr17`, `limits*`, `build`) используют `ami-0b949...`, arm-формы (`as2`, `as4`, `as5`, `limits4-arm`) — `ami-04766...`; при смене региона обе перестанут находиться.
- **State в репозитории отсутствует** (`.tfstate` в `.gitignore`), README предупреждает: всегда задавать `TF_WORKSPACE`, потому что `.terraform/environment` не надёжен.
- **Куда переезжает** (по факту незакоммиченного rework): `terraform/envs/{one-node,arm-article,fast-x86,build}` и `envs/archive/*`; `main.tf` уходит в `terraform/modules/bench-cluster`. В модуль стоит завернуть `nodes`, `extra_volumes`, SG, AMI lookup, теги и output `hosts` плюс готовый Ansible-inventory; `ssh_cidrs`, `key_name`, `region`, `az` — обязательные переменные без личных дефолтов; backend — на env, с locking (S3+DynamoDB) или локальный в каталоге env. При переносе **не потерять** формы `as2-build` (arm-сборка), `as3-big*` (saturation), `as5` (extra 100G под tmp) и `limits4-arm` (железо статьи).

### 2.6 Замеры: что уже сделано, что осталось, какие скрипты нужны

#### 2.6.1 Что требует план AWS-замеров

План AWS-замеров (121 строка, написан до текущего rework; теперь [bench.md](bench.md) §7) требует три независимых стенда и один общий отчёт:

| Шаг | Стенд | Содержание |
|---|---|---|
| 0 | управляющий хост | подготовка: submodules движка, копия `cdc2_0*` в `cdcas_*`, 13.2.1 и пара `.so`, `z90-duckdb-cdc.cnf`, IP из terraform, случайный seed, вернуть сбор метрик из `pr17_htap`, написать drain-раннер |
| 1 | S1: `htap-cdc-as1`, m7i.8xlarge 3000/125 | сборка 5 вариантов коммитов, `drain.py prepare/drain/live`, шаги 2 и 4, фикстуры, решение «оставить или удалить» |
| 2 | S2: `htap-cdc4`, m7g.2xlarge x2 и m7g.xlarge | числа ветки на железе статьи, drain 3M tx, live-лесенка 2/4/5.5k, часовой прогон с компакцией, большая таблица 20M под нагрузкой, online против copy-and-swap |
| 3 | S3: `htap-cdc2`, m7i.8xlarge, при saturation 24xlarge, r7a.2xlarge | drain 4M, live-лесенка 10/20/30/40k, saturation с 2/4 потоками агрегации и `duckdb_max_threads` 0/7/6, paced replay 60/80/100k, часовой прогон, компакция |
| 4 | управляющий хост | `REPORT.md` со средними, медианами и p95, сохранить сырые данные, не гасить стенды без решения |

Плюс требование сокращений: 3 прогона вместо 5 там, где разброс известен; 5 — для шагов 2 и 4; часовой прогон один на S2 и один на S3; компакция совмещается с долгим прогоном.

#### 2.6.2 Что уже снято (по docs движка и плану)

| Что | Стенд | Подтверждение | Статус |
|---|---|---|---|
| Live ~80k tx/s (4-row mix), applied ~79.7k | S3, x86 fast | docs `cdc-apply-speed-changes.md` | сделано |
| Drain 98.5k, live ~41k, paced 52–63k, q1 и запросы | `htap-cdc2` / cdc-limits2 | план, таблица форм | сделано |
| Источник ~5–6k, drain 63–66k, паузы компакции 15–26 с (3000/125) | `htap-cdc4` / limits4-arm | план | сделано |
| DBTrail HTAP повторён (400 tps, app p95 8.3 мс, applied 401, R1/R2/R3 0.1/0.1/0.3 с) | arm article | docs движка, таблица DBTrail | сделано |
| CH-benCHmark (go-tpc, 100 складов, TPC-C и 22 запроса) | `threads_rerun2`, as5 | docs движка и скрипты | сделано |
| Часовой прогон с отчётами (1 590 tx/s, 17 343 прогона R1/R2/R3) | arm article | docs движка | сделано |
| Online compaction против copy-and-swap (97 компакций) | arm article | docs движка | сделано |
| Threads/temp-dir A/B: 14 прогонов, cap 6G | `threads_rerun2` и as5 | docs движка, `run_ab.sh`/`run_c.sh` | сделано |
| arm64-сборка на 13.2.1 | as2-build (c7g.8xlarge) | docs движка (обе машины 13.2.1) | вероятно сделано, но скрипта сборки в infra нет |
| S1: 5 вариантов коммитов, решения по шагам 2 и 4 | `htap-cdc-as1` | только план | **не подтверждено в infra** |
| S3: точная лесенка 10/20/30/40k и `max_threads` 0/7/6 | `htap-cdc-as3-big` | docs частично (34k, CH-benCH) | **частично** |
| Большая таблица 20M и долгий reader через компакцию | отдельного стенда нет | только план | **не подтверждено** |
| `drain.py` на AWS как в плане | S1 | только план | не подтверждено; фактически заменён `cdcas_*` |

#### 2.6.3 Что осталось

1. **Свести отчёт.** `REPORT.md` из плана (шаг 4) в репозитории отсутствует; цифры живут в docs движка и на старом хосте. Нужен документ в `docs/` с таблицами по экспериментам и ссылками на сырые данные.
2. **Восстановить недостающие скрипты** (3.4) или заменить их Ansible-тасками: без них лесенка и drain-анализ не запускаются.
3. **Закрыть S1-пункт:** решение по шагам 2 и 4 (оставить или удалить) в infra не зафиксировано; если оно уже принято в движке — перенести вывод в docs, если нет — нужен прогон 5 вариантов на as1.
4. **Добрать точную saturation-матрицу** (S3): 10/20/30/40k на 2 и 4 потока, `duckdb_max_threads` 0/7/6, порядок вперемешку; сейчас есть только отдельные точки.
5. **Эксперимент 5:** одна таблица 20M строк, живая нагрузка, удержание читателя через первую компакцию; отдельного скрипта нет.
6. **Сделать замеры воспроизводимыми:** seed, локи, единый формат run-каталога, `env.sh` и `hosts` из inventory, а не вручную.
7. **Локальный прогон** (§2.9) — до AWS, чтобы итерировать быстро.
8. **Проверить расхождение версий:** план говорит «плагин 2.0.2, API 8», вводные задачи — релиз `v2.0.1`; зафиксировать одну версию в роли `duckdb_engine` и проверять её в `assert`.

#### 2.6.4 Какие скрипты нужны для оставшихся замеров

| Замер | Что есть | Чего не хватает |
|---|---|---|
| Drain 3–4M tx, N прогонов | `cdcas_drain_session.sh`, `cdcas_drain_node.py` | лока, проверки свободного места, бэкапа снимка, анализа в общем формате |
| Live-лесенка по rate | `cdcas_live.sh` (один вариант), `cdcas_srconly4.sh` | параметризованной лесенки по списку rate, лока, единого seed |
| Saturation источника | `cdcas_srconly4.sh`, `cdc2_source_max.sh` | объединить, убрать ssh-дубли, добавить perf-профиль по требованию |
| Paced replay | `cdcas_paced.sh` | лока и корректного `SB_PW` из общего env |
| Часовой прогон с компакцией | `cdcas_live.sh` и `cdcas_rep_set.sh` | сценария с `vacuum_online` и сбором пауз больше 2 с |
| Большая таблица 20M | — | нового сценария (создание одной таблицы, reader, компакция) |
| Threads/temp A/B | `run_ab.sh`, `run_c.sh`, `thread_sampler2.py`, `io_sampler2.sh` | вынести из `measure/` в роль `bench`, убрать зависимость от `env.sh` |
| Статья DBTrail | `cdcart_deploy.sh`, `pr17_htap/{run,lag,collect,final_check}.sh` | `hop.sh`, hostgroup 20 и DBTrail (если нужен), согласованный `monitor`, x86-пакет ProxySQL |
| CH-benCH | `setup5b.sh`, `ch_load.sh`, `ch_step.sh`, `ab_analyze.py` | воспроизводимой сборки go-tpc и `hosts_as5` |

#### 2.6.5 Структура `measure/` (64 файла)

| Каталог | Файлов | Что это | Состояние |
|---|---|---|---|
| `pr17_htap/` | 15 | HTAP-статья: `run.sh` (R1/R2/R3 и правила ProxySQL), `lag.sh`, `collect.sh`, `analyze.py`, `step.sh`/`step2.sh`, `chain*.sh`, `final_check.sh`, `batches.py`, `deep.py`, `stages.py`, `rss_guard.sh` | логика живая, но зависит от `env.sh`, `~/bench/*` и хостов; `after.sh` и `after2.sh` ждут конкретные PID (3654835, 3736134) — мусор |
| `threads_rerun/` | 25 | 13 прогонов: `duckdb_max_threads`, tmpfs, gdb-снимки; `go_threads1..7`, `ch_step`, `ch_load`, `resnap`, сэмплеры, анализ | вытеснено `threads_rerun2`; много дублей; `env.sh` нет |
| `threads_rerun2/` | 24 | 14 прогонов A/B (tmpdir на data-диске и на втором диске), cap 6G, CH-benCH; `run_ab.sh`, `run_c.sh`, `setup5b.sh`, `thread_sampler2.py`, `ab_analyze.py` | актуально, но всё AWS-only |

Точных дублей между каталогами — **18** (`run.sh`, `collect.sh`, `analyze.py`, `final_check.sh`, `lag.sh`, `stall_summary.py`, `thr_analyze.py`, `ch_check.sh`, `io_sampler.sh` и другие). Сырых данных и `RESULTS.md` в репозитории нет; скрипты ждут раскладку `bench-artifacts/cdc-limits/<run>/scripts/` плюс `env.sh` и `secrets.env`, а в репозитории лежат плоско, в `measure/<run>/`.


### 2.7 Сравнение со стендом статьи DBTrail

Статья и её процедура: [DBTrail benchmark procedure](https://github.com/dbtrail/dbtrail/blob/main/docs/benchmarks/htap-mariadb-proxysql.md), [HTAP on MariaDB: ProxySQL in front](https://proxysql.com/blog/htap-mariadb-proxysql), [повторный замер](https://proxysql.com/blog/mariadb-htap-measured-again). Процедура замерена 2026-11-16 в `us-west-2`; у нас `us-east-1`, это надо учитывать при сравнении сетевых задержек.

#### 2.7.1 Что представляет собой стенд статьи

| Роль | Что в статье |
|---|---|
| Source | MariaDB 10.11.14, m7g.2xlarge (8 vCPU, 32 GB), 200 GB gp3; `binlog_format=ROW`, `binlog_row_image=FULL`, `performance_schema=ON`, buffer pool 6G, redo 2G |
| DBTrail | DBTrail 0.128.1 (0.133.0 для hop-теста), m7g.2xlarge, 200 GB gp3; MySQL-порт 3309, snapshot раз в час, fresh mode |
| Replica | MariaDB 11.4.13 + `mariadb-plugin-duckdb` (DuckDB 1.5.5) либо ветка 11.4 с MDEV-40957; m7g.2xlarge (сборка на c7g.8xlarge), 200 GB gp3; нативная репликация `CHANGE MASTER`, `slave_parallel_threads=8`, optimistic |
| Client | m7g.xlarge, 40 GB gp3: ProxySQL 3.1.12 и sysbench 1.0.20 |
| Нагрузка | sysbench `oltp_read_write`, 8 таблиц по 10M, 400 tps, 16 потоков, 300 с, через ProxySQL 6033 |
| Отчёты | R1: `SELECT k % 100 AS bucket, COUNT(*), AVG(LENGTH(c)) FROM sbtest1 GROUP BY bucket ORDER BY bucket`; R2: `SELECT k % 1000 AS b, COUNT(*), SUM(id) FROM sbtest2 WHERE id BETWEEN 1 AND 8000000 GROUP BY b ORDER BY b`; R3: `SELECT id, k FROM sbtest3 ORDER BY k LIMIT 20 OFFSET 5000000` |
| Маршрутизация | ProxySQL hostgroups 10 = source, 20 = DBTrail, 30 = DuckDB-реплика; правило `match_pattern` для трёх отчётов; два потока отчётов (a и b) |

#### 2.7.2 Что совпадает

| Аспект | Статья | Наш стенд | Вердикт |
|---|---|---|---|
| Железо | m7g.2xlarge source и replica, m7g.xlarge client, gp3 200/200/40 | `cdc-limits4-arm.tfvars`, `cdc-as2.tfvars` | **совпадает** |
| ОС | Ubuntu 24.04 arm64 | Ubuntu 24.04 (arm64 на as2 и limits4-arm) | **совпадает** |
| ProxySQL | 3.1.12, порты 6032/6033 | `cdcart_deploy.sh` ставит 3.1.12, настраивает 6032/6033 | **совпадает**, но только arm64-пакет |
| Клиентская нагрузка | sysbench `oltp_read_write`, 8×10M, 400 tps, 16 потоков, 300 с | `cdcart_deploy.sh` (prepare), `pr17_htap/run.sh` (`--rate=400 --threads=16 --time=300`) | **совпадает** |
| Три отчёта | R1/R2/R3 дословно | те же строки в `pr17_htap/run.sh` и `cdcart_deploy.sh` | **совпадает** |
| Правило маршрутизации | `match_pattern` на три отчёта, hostgroup 30 | то же правило в `pr17_htap/run.sh` | **совпадает** (без hostgroup 20) |
| Схема данных | sbtest, 8 таблиц по 10M, без AUTO_INCREMENT | `cdcart_deploy.sh` создаёт такие же DuckDB-таблицы | **совпадает** |

#### 2.7.3 Что у нас своё

- **Механизм копирования:** у нас не `CHANGE MASTER`, а CDC-плагин (`duckdb_cdc.so`) + spool; MariaDB **13.2.1** и собранные `ha_duckdb.so`/`duckdb_cdc.so` (DuckDB 2.0.1) вместо пакета 11.4.13 (DuckDB 1.5.5). Это осознанная замена: статья проверяет DuckDB-реплику, мы — свой CDC.
- **Нет DBTrail** и четвёртой машины; ProxySQL знает только hostgroups 10 (source) и 30 (replica). Режимы `dbtrail` и `dbtrail-reports` из статьи не воспроизводятся.
- **Другая метрика отставания:** статья смотрит `Seconds_Behind_Master` и `SHOW SLAVE STATUS`, мы — `Duckdb_cdc_apply_lag_seconds`, `pending_records`, `applied_position`; напрямую числа не сравнить, нужна оговорка в отчёте.
- **Дополнительные сценарии:** drain, paced replay, saturation, threads/temp-dir A/B, CH-benCH (go-tpc) и часовой прогон — их в статье нет.
- **`cdcas_*` гоняет запросы напрямую на реплику**, а не через ProxySQL; статья-подобный режим есть только у `cdcart_deploy.sh` + `measure/pr17_htap`.

#### 2.7.4 Чего не хватает, чтобы повторить статью полностью

1. **DBTrail и его MySQL-порт 3309** — если нужен именно исходный стенд с четырьмя машинами и режимами `dbtrail`/`dbtrail-reports`. Если цель — «наш CDC вместо DBTrail», этот пункт не нужен, но это надо явно написать в отчёте.
2. **`hop.sh`** — замер лишнего хопа: `oltp_point_select` 1000 rps, прямое подключение против ProxySQL, p50/p95/p99, разбор `performance_schema` на source (EXPLAIN), `ping` между машинами. В репозитории скрипта нет.
3. **Режимы правил `dbtrail` и `dbtrail-reports`** (hostgroup 20) и проверка `statements_copy`/`statements_mysql` через `SHOW ROUTER STATUS` на порту 3309.
4. **Согласованный `monitor`:** статья использует `monitor/monitor` и в ProxySQL, и на реплике; `cdcart_deploy.sh` генерирует случайный `MON_PW` и прописывает его в ProxySQL, а `measure/pr17_htap/lag.sh:7` подключается с `-pmonitor` — сбор лага упадёт. Надо либо задавать `MON_PW=monitor` для статьи, либо переписать `lag.sh`.
5. **Сверка R1/R2/R3 между source и replica при остановленном приложении** — `final_check.sh` считает хеши и отчёты только на одной стороне; в статье есть `diff` source против копии.
6. **Подсчёт «reports finished»** как в таблице статьи (8 / 289 / 272): наш `run.sh` печатает только средние по запускам, числа завершённых отчётов надо считать отдельно.
7. **x86-пакет ProxySQL.** `cdcart_deploy.sh:113-114` качает `proxysql_3.1.12-ubuntu24_arm64.deb`; на `as3` (x86) установка не пройдёт. Нужен выбор архитектуры или `dpkg --print-architecture`.
8. **Установка MariaDB и sysbench.** `cdcart_deploy.sh` не ставит ни сервер, ни sysbench; статья ставит их через apt. Нужен отдельный шаг или роль.
9. **Точные версии статьи** (10.11.14 source, 11.4.13 replica, DuckDB 1.5.5) недостижимы на нашей 13.2.1; для сравнения чисел это надо фиксировать как отличие, а не как ошибку.

#### 2.7.5 Что уже готово для повтора

- `cdcart_deploy.sh` повторяет последовательность статьи: source, replica, client (ProxySQL), prepare, snapshot, enable; users `app`/`monitor`/`bench`/`duckdb_cdc`; TLS на source.
- `measure/pr17_htap/run.sh` — фактически копия `run.sh` из статьи (R1/R2/R3, правила, sysbench через 6033, `per-hostgroup.txt`).
- `measure/pr17_htap/lag.sh`, `collect.sh`, `final_check.sh`, `analyze.py` — сбор и разбор для статьи.
- Машины `cdc-limits4-arm` и `cdc-as2` — ровно железо статьи; `cdc-limits-pr17` — x86-вариант для быстрых повторов.

Сводка результатов (из docs движка; статья — из процедуры и блога):

| Метрика | Статья (DuckDB-реплика) | Наш повтор |
|---|---|---|
| app p95 | 12.5 мс | 8.3 мс |
| applied tx/s | 29–30 | 401 |
| возраст данных | растёт без границы | 0.4 / 2 с (mean/max) |
| R1 / R2 / R3 | 0.2 / 0.1 / 0.3 с | 0.1 / 0.1 / 0.3 с |
| отчётов завершено | 8 / 289 / 272 в трёх режимах | 17 343 прогона за час (другой сценарий) |

Числа несопоставимы напрямую: у статьи другая версия MariaDB, другой механизм репликации и другая нагрузка на source. В отчёте это надо давать как «наш вариант статьи», а не как прямое сравнение.


### 2.8 Карта миграции: bash -> Ansible

#### 2.8.1 Целевая структура

```text
ansible/
  ansible.cfg
  roles/
    common/        # пакеты, sysctl, каталоги, /etc/hosts, ssh known_hosts
    mariadb/       # 13.2.1, source/replica config, users, TLS, snapshot position
    duckdb_engine/ # ha_duckdb.so, duckdb.cnf, libatomic1, таблицы ENGINE=DuckDB, версия/пара
    cdc_plugin/    # duckdb_cdc.so, z90 cnf, enable/disable/hold, wait_catchup
    proxysql/      # 3.1.12, admin, interfaces, servers/users, monitor
    bench/         # prepare, live/drain/paced/source-only, статья, verify, chaos (tags)
    collect/       # сэмплеры и анализаторы, fetch run-каталога
  playbooks/       # site.yml, bench.yml, collect.yml, article.yml, local.yml
  inventories/     # local/hosts.yml, aws/hosts_aws_ec2.yml (или generated из terraform)
  group_vars/      # all.yml, local.yml, aws.yml, arm.yml, x86.yml
```

Правило: **один и тот же код** для homelab и AWS; различаются только inventory, `group_vars` и способ запуска (compose против ec2). Все бывшие `ssh ubuntu@IP` заменяются на задачи Ansible с инвентарём; все бывшие `scp` — на `copy`/`template`; все `systemctl restart` — на handlers.

#### 2.8.2 Что куда переезжает

| Роль | Задачи (имена) | Откуда логика | Что переписать |
|---|---|---|---|
| **common** | `packages`, `sysctl`, `dirs`, `hosts`, `known_hosts`, `clock` | `cdc2_01_setup.sh`, `cdcas_s1_base.sh` (пакеты, sysctl), `cdcas_deploy.sh` (запись `cdc-src` в `/etc/hosts`), `cdcart_deploy.sh` | убрать ssh-циклы и IP; список пакетов в `defaults`; `perf_event_paranoid`, `kptr_restrict` — отдельной задачей с тегом `perf`; ставить `libatomic1` (сейчас нет нигде) |
| **mariadb** | `install`, `tls`, `source_config`, `replica_config`, `users`, `service`, `assert_version` | `cdcas_s1_base.sh` (13.2.1), `cdc2_02_db.sh` (TLS, source.cnf, users), `cdcas_deploy.sh` (stages `tls_source`, `replica`), `cdcart_deploy.sh` (stages `source`, `replica`), `cdcas_rep_set.sh` (restart и catch-up) | один шаблон `source.cnf.j2` с переменными (BP, redo, io, group commit, binlog limits, TLS); один `replica.cnf.j2` (BP 1–2G, max_connections, plugin-maturity); users из vault; `assert @@version == 13.2.1`; удалить `cdc2_*` значения 11.4.14 |
| **duckdb_engine** | `install`, `cnf`, `tables`, `assert_loaded`, `swap_variant` (tag danger) | `cdcas_deploy.sh` (stage `replica`: `.so` пары и `duckdb.cnf`), `cdcart_deploy.sh` (то же), `cdc2_04_snapshot.sh` (DDL), `cdcas_deploy.sh` stage `snapshot`, `resnap.sh` (DDL и пересоздание), `cdc2_oc_drain_node.sh`/`cdc_drain_node_fancy_kmb.sh`/`cdc2_ckl_session2.sh`/`cdc2_oc_probe3.sh` (подмена пары для A/B) | артефакты `.so` — из `files/` или URL, с sha256 и версией; `duckdb.cnf.j2` (memory limit, checkpoint, compression, temp dir); `libatomic1`; таблицы `ENGINE=DuckDB` из `SHOW CREATE TABLE` source; вариант A/B — отдельные таски с тегом `danger`, не в основном playbook |
| **cdc_plugin** | `cnf`, `enable`, `disable`, `hold`, `wait_catchup`, `status` | `cdc2_05_enable.sh` (устаревшие значения), `cdcas_deploy.sh` (stage `enable`, 12 параметров), `cdcart_deploy.sh` (stage `enable`), `cdcas_rep_set.sh`, `cdcas_drain_session.sh`, `cdcas_drain_node.py`, `cdc2_oc_drain.sh`/`cdc2_ckl_drain_kmb.sh` (hold и снимок) | `z90-duckdb-cdc.cnf.j2`: `plugin-load-add=DUCKDB_CDC=duckdb_cdc.so` (не `ha_duckdb.so`), source host/port/user/password/TLS CA, stream, spool, inject workers, pipeline/accumulate/native decode, batch, vacuum, checkpoint; `wait_catchup` — один модуль на всех (сейчас скопирован в 7+ скриптах); `no_log: true` для пароля |
| **proxysql** | `install`, `admin`, `interfaces`, `servers`, `users`, `monitor` | `cdcart_deploy.sh` (stage `client`: deb 3.1.12, hostgroups 10/30, users app), `measure/threads_rerun2/setup5b.sh` (интерфейсы 6033/6034, monitor) | архитектура пакета (`arm64`/`amd64`), admin-пароль из vault; `mysql_servers` 10 source и 30 replica; `mysql_users` app; `monitor` — один пароль на ProxySQL и replica; правила `match_pattern` — не в роли, а в `bench` (они меняются от прогона к прогону) |
| **bench** | `install_sysbench`, `prepare`, `workload_lua`, `live`, `ladder`, `drain`, `paced`, `source_only`, `article_reports`, `hop`, `verify`, `chaos` (tag) | `cdc2_03_prepare.sh`, `cdcas_deploy.sh` stage `prepare`, `cdcart_deploy.sh` stage `prepare`; `cdcas_live.sh` (и дубли), `cdcas_srconly4.sh`, `cdcas_paced.sh`, `cdc2_source_max.sh`; `cdcas_drain_session.sh` и `cdcas_drain_node.py`; `pr17_htap/run.sh` (R1/R2/R3); `cdc2_gate.sh`, `final_check.sh`; `cdc2_killer*.sh`, `cdc2_oc_probe3.sh` | lua-файлы в `files/` (`workload.lua`, `cdc2_ins.lua` исправить на 8 таблиц, `cdcas_rowupd.lua`); один live-драйвер с `LUA`, `CDC_N`, `RATE`, `THREADS`, `SECS`; сценарии-плейбуки; лок на stand; seed в лог; `article_reports` — ProxySQL-правила и два потока R1/R2/R3; `hop` — новый; `verify` — sha256 и COUNT(DISTINCT); chaos — только по тегу и на одноразовом стенде |
| **collect** | `samplers`, `lag`, `io`, `threads`, `status`, `fetch`, `analyze` | `cdcas_collect2.sh`, `measure/*/collect.sh`, `lag.sh`, `io_sampler*.sh`, `thread_sampler*.py`, `cdc2_ckl_node2.sh`, `cdc2_metrics96.py`; анализаторы `cdcas_analyze.py`, `cdc2_age.py`, `cdc2_ckl_analyze2.py`, `pr17_htap/analyze.py`, `ab_analyze.py`, `thr_analyze.py`, `stall_summary.py`, `batches.py`, `deep.py`, `stages.py` | параметризовать диск (`nvme0n1` сейчас зашит), интервал, каталог; писать run-каталог на контроллер (`fetch`); единый `run.json` с seed/версиями/хостами; анализаторы — в `files/` и вызываться из playbook |

#### 2.8.3 Что оставить, что архивировать, что удалить

**Оставить как основу (переносить в роли):** `cdcas_s1_base.sh`, `cdcas_deploy.sh`, `cdcart_deploy.sh`, `cdcas_rep_set.sh`, `cdcas_drain_session.sh`, `cdcas_drain_node.py`, `cdcas_live.sh` (один), `cdcas_srconly4.sh`, `cdcas_paced.sh`, `cdcas_collect2.sh`, `cdcas_analyze.py`, `cdc2_04_snapshot.sh` (логика), `cdc2_gate.sh`, `measure/pr17_htap/{run,lag,collect,final_check}.sh`, `measure/threads_rerun2/{ch_load,ch_step,run_ab,run_c}.sh`, `thread_sampler2.py`, `io_sampler2.sh`.

**Оставить как архив (не удалять; перенести в `docs/archive/` или `ansible/legacy/`, пометить «историческое, не запускать»):** все 23 файла `cdc2_*` и `cdc_drain_node_fancy_kmb.sh` (24 вместе); `measure/pr17_htap` (базовая линия статьи); `measure/threads_rerun` (вытеснено `threads_rerun2`); `cdcas_live2..5`, `cdcas_srconly{,2,3,_ui}`, `cdcas_paced_ui`, `cdcas_collect.sh`, `cdc2_metrics96.py`, `after.sh`, `after2.sh`.

**Удалить после миграции (дубли или сломанное; сначала убедиться, что логика перенесена):** `cdcas_rep_set2.sh` (сломан), `cdcas_live2..5` (оставить один параметризованный), `cdcas_srconly2..4` и `_ui` (оставить один), `cdcas_paced_ui.sh`, `cdcas_collect.sh`, `cdc2_oc_drain_node.sh` или `cdc_drain_node_fancy_kmb.sh` (один), `cdc2_ckl_drain_kmb.sh` или `cdc2_oc_drain.sh` (один), `cdc2_oc_probe3.sh` (сломан; переписать), `cdc2_final_live3.sh` (сломан), `cdc2_restore_baseline.sh` (одноразовый), `measure/threads_rerun` после переноса, `measure/threads_rerun2` после переноса, `setup5b.sh` после появления роли `bench`.

#### 2.8.4 Порядок работ

1. Зафиксировать baseline-коммит (текущий `28cbcee`) как «до rework» и не менять его.
2. Terraform-модуль и envs (уже в работе у другого агента); проверить, что формы as2-build, as3-big, as5 и limits4-arm не потеряны; добавить output inventory.
3. Роли `common` и `mariadb`; поднять локальный стенд на них (§2.9) — это первый критерий готовности.
4. Роли `duckdb_engine` и `cdc_plugin`; проверка: плагины грузятся, `Duckdb_cdc_state=RUNNING`, гейт по sha256 проходит.
5. Роли `bench` и `collect`; перенести drain/live/paced/source-only и анализаторы; локальный прогон 8×1M.
6. Playbook для AWS и playbook статьи (`article.yml`): ProxySQL, R1/R2/R3, `hop.sh` (если нужен).
7. Локи, seed, CI-секреты, единый run-каталог.
8. Только после этого — архив/удаление legacy и перенос `docs/` в новую структуру.


### 2.9 Локальный стенд (homelab) и каталог `local/`

> **Историческое проектное предложение (2026-12-13).** Раздел описывает, каким `local/` задумывался до реализации; фактическое устройство — часть 1 (§1.1–§1.3). Имена `bootstrap.sh`, `run.sh`, `collect.sh`, `analyze.sh` и сервисы `src`/`rep`/`cli` ниже — проект, в репозитории их нет.

#### 2.9.1 Что должно работать локально

Локальный стенд нужен не для чисел, а для **функциональной проверки и быстрой итерации**: те же версии MariaDB 13.2.1 и пары `.so`, тот же CDC, те же таблицы и запросы. На одной машине (homelab) поднимаются четыре роли: source, replica, ProxySQL, client. Минимальный набор сценариев:

1. prepare 8 таблиц (локально 1M строк, 10M — по желанию) и snapshot в DuckDB;
2. включение CDC, гейт по sha256 и COUNT(DISTINCT);
3. live-нагрузка и статья (400 tps + R1/R2/R3 через ProxySQL);
4. drain (снимок datadir и повторное применение) и paced replay;
5. сбор метрик и анализатор, как на AWS.

Ресурсы: 8–16 vCPU, 32 ГБ RAM, 60–100 ГБ свободного диска (10M-фикстура плюс копия datadir под drain), Docker/Podman с compose. Для 10M строк и drain одновременно лучше 150 ГБ.

#### 2.9.2 Какие скрипты `deploy/` нужны для локального прогона

| Скрипт | Как используется локально | Что заменить |
|---|---|---|
| `cdcas_s1_base.sh` | Источник списка пакетов и настройки 13.2.1 для Dockerfile | ssh и apt на хосте -> шаги Dockerfile; `systemctl disable` не нужен |
| `cdc2_02_db.sh` | Шаблон `source.cnf`, пользователей и TLS | ssh/scp -> `template`/`local/conf`; пути `/etc/mysql/tls` остаются |
| `cdcas_deploy.sh` | Логика `tls_source`, `replica`, `prepare`, `snapshot`, `enable` | `hosts_$STAND.json` и ssh -> имена compose-сервисов; `~/fancy-duckdb-engine/duckdb.cnf` -> артефакт в `local/` |
| `cdc2_03_prepare.sh` | Подготовка sysbench (8 таблиц) | seed случайный, размер 1M по умолчанию |
| `cdc2_04_snapshot.sh` | Ожидание позиции binlog, DDL `ENGINE=DuckDB`, dump/load | `ssh`/`scp` -> `docker compose exec`/`docker cp` |
| `cdc2_gate.sh` | Проверка sha256 таблиц | запускать в контейнерах, пути томов вместо `/srv` |
| `cdcas_live.sh` (один) | Live-нагрузка | `AS=/home/ubuntu/...` -> `RUNS_DIR`; ssh -> env-переменные |
| `cdcas_srconly4.sh` | Source-only и rowupd | то же |
| `cdcas_paced.sh` | Paced replay | то же; `$SB_PW` из общего env |
| `cdcas_drain_session.sh` + `cdcas_drain_node.py` | Drain | `systemctl stop/start mariadb` -> `docker compose stop/start rep`; `/srv/as/drain_snap` -> том; `rm -rf /var/lib/mysql` -> только после бэкапа тома |
| `cdcas_rep_set.sh` | Рестарт с доп. cnf и catch-up | `systemctl` -> compose; `hosts_*.json` не нужен |
| `cdcas_collect2.sh` + `cdcas_analyze.py` | Сэмплеры и анализ | пути и имена контейнеров |
| `measure/pr17_htap/{run,lag,collect,final_check}.sh` | Статья: R1/R2/R3 через ProxySQL | `mysql -h127.0.0.1` остаётся (порт проброшен); `env.sh` -> `local/.env`; `monitor` согласовать |
| `cdcas_rowupd.lua`, `workload.lua` (из `cdc2_03`) | Нагрузки | положить в `local/workloads/` |

#### 2.9.3 Что остаётся только для AWS

| Скрипты | Почему только AWS |
|---|---|
| `cdc2_lib.sh`, `cdc2_01_setup.sh` | жёстко зашитые публичные IP и ssh-цикл по трём хостам |
| `cdcas_deploy.sh`, `cdcart_deploy.sh` | `hosts_$STAND.json`, ssh/scp, `/srv/as`, `~/fancy-duckdb-engine`, EBS-специфика; локальная версия — это `local/up.sh` + `bootstrap.sh` |
| `cdcas_s1_base.sh` | устанавливает пакеты по ssh на удалённый хост; локально это Dockerfile |
| `cdcas_live*.sh`, `cdcas_srconly*.sh`, `cdcas_paced*.sh` | все общаются по ssh с AWS-хостами |
| `cdcas_src_tmpfs.sh` | bind-mount datadir в `/dev/shm` на AWS-инстансе; локально опасен и не нужен |
| `cdc2_05_ladder_v4.sh`, `cdc2_final_live3.sh`, `cdc2_source_max.sh` | ssh, `/srv/cdc`, отсутствующие файлы |
| `cdc2_oc_drain.sh`, `cdc2_ckl_drain_kmb.sh`, `cdc2_oc_drain_node.sh`, `cdc_drain_node_fancy_kmb.sh`, `cdc2_ckl_session2.sh`, `cdc2_ckl_node2.sh` | ssh, `/srv/cdc`, `systemctl`, `perf` на удалённой реплике; логика drain уже есть в `cdcas_*` |
| `cdc2_oc_probe3.sh`, `cdc2_restore_baseline.sh`, `cdc2_killer*.sh` | chaos/одноразовые, привязаны к AWS-хостам |
| `cdc2_metrics96.py` | жёстко `nvme0n1` |
| `measure/threads_rerun*`, `pr17_htap/step*.sh`, `chain*.sh` | ssh-обвязка `ssrc/srep/scli`, `env.sh`, `scripts/`-раскладка; сами анализаторы переносимы |
| `measure/threads_rerun2/setup5b.sh` | EBS 100G, go-tpc, arm64 Go, scratchpad-пути |
| `measure/threads_rerun2/{ch_load,ch_step}.sh` | go-tpc и ProxySQL на AWS-клиенте; локально можно, но нужен отдельный образ с go-tpc |

#### 2.9.4 Что переезжает в `local/`

```text
local/
  compose.yaml                 # src, rep, proxysql, cli; healthchecks; тома; порты
  .env.example                 # имена переменных без значений
  .gitignore                   # .env, secrets.env, rendered/, tls/
  up.sh                        # сгенерировать секреты и TLS, отрендерить conf, compose up, ждать healthy
  bootstrap.sh                 # БД и пользователи, sysbench prepare, DuckDB-таблицы, snapshot, enable, гейт
  run.sh                       # сценарий: live | drain | paced | source | reports | hop
  collect.sh                   # сэмплеры в контейнерах/на хосте
  analyze.sh                   # анализатор run-каталога
  down.sh                      # остановить, тома сохранить
  reset.sh                     # destructive: down -v, только с --yes и после дампа
  images/
    mariadb-13.2.1/Dockerfile  # Ubuntu 24.04 + archive.mariadb.org 13.2.1 + sysbench + mariadb-test (для TLS)
    bench/Dockerfile           # sysbench, mariadb-client, bc, go-tpc (опционально), python3
  conf/
    source.cnf.tmpl            # ROW/FULL, TLS, binlog limits, group commit
    replica.cnf.tmpl           # BP, max_connections, plugin-maturity
    z90-duckdb-cdc.cnf.tmpl    # пара .so и все duckdb_cdc_* параметры
    proxysql-init.sql.tmpl     # admin, interfaces 6033/6034, servers 10/30, users app, monitor
  workloads/                   # workload.lua, rowupd.lua, ins.lua
  rendered/                    # сгенерированные конфиги (gitignore)
  tls/                         # CA и серверные ключи (gitignore)
```

**`compose.yaml`:**

- `src` — образ `mariadb-13.2.1`, порт `3307:3306`, том `src-data`, конфиг `source.cnf`, TLS; healthcheck `mariadb-admin ping`;
- `rep` — тот же образ плюс `ha_duckdb.so`, `duckdb_cdc.so`, `libatomic1`, `z90-duckdb-cdc.cnf`; порт `3308:3306`, том `rep-data`;
- `proxysql` — официальный образ `proxysql/proxysql:3.1.12` (или пакет в bench-образе), порты `6033:6033`, `6034:6034`, `6032:6032`; init-SQL;
- `cli` — bench-образ, `depends_on` src/rep/proxysql, общая сеть; имена сервисов `src`, `rep`, `proxysql`, `cli` **совпадают с ролями inventory**, поэтому одни и те же драйверы работают локально и на AWS;
- `ulimits` (nofile), `shm_size`, лимиты памяти, `restart: unless-stopped`; для drain — отдельный том `drain-snap`.

**`up.sh`:** генерирует `local/secrets.env` (`openssl rand -hex 12` для `SB_PW`, `CDC_PW`, `APP_PW`, `MON_PW`, `umask 077`), генерирует CA и серверный сертификат с SAN `src`, рендерит шаблоны в `local/rendered/`, поднимает compose и ждёт healthcheck. Секреты не попадают в git (`.gitignore`).

**`bootstrap.sh`:** создаёт БД и пользователей, готовит sysbench (8 таблиц, локально 1M), создаёт DuckDB-таблицы из `SHOW CREATE TABLE`, снимает позицию binlog, заливает данные через `mariadb-dump` внутри сети, включает CDC, ждёт `state=RUNNING` и `pending_records=0`, запускает гейт sha256. Это локальный аналог `cdcas_deploy.sh` stages `source`..`enable` без ssh.

**`run.sh`:** тонкая обёртка, которая выставляет `SRC_HOST=src`, `REP_HOST=rep`, `CLI_HOST=cli`, `PROXY_HOST=proxysql`, `RUNS_DIR=local/runs` и вызывает общий bench-код; сценарии `live`, `drain`, `paced`, `source`, `reports`, `hop`.

**`reset.sh`:** обязательное подтверждение, дамп томов перед удалением, отказ при активном прогоне.

#### 2.9.5 Как не получить два набора скриптов

- Все драйверы и анализаторы вынести в `ansible/roles/bench/files` и `collect/files` и обращаться к ним по env-переменным (`SRC_HOST`, `REP_HOST`, `CLI_HOST`, `RUNS_DIR`, `TABLES`, `ROWS`, `RATE`, `SECS`, `SEED`, `LUA`); `local/run.sh` и Ansible-плейбук — только два способа заполнить эти переменные.
- Имена `src`, `rep`, `cli`, `proxysql` сделать общими: в compose это сервисы, в AWS — DNS-имена/инвентарь; тогда `ssh`-хелперы не нужны нигде.
- Локальный стенд не обязан использовать Ansible; допустим вариант «compose + те же bash-драйверы». Но конфиги (source/replica/z90/proxysql) должны шаблонироваться из одних и тех же Jinja-шаблонов или из `local/conf`, которые генерирует роль.
- Для локального запуска ролей можно использовать `ansible-playbook -i local/hosts.yml -c docker`, но это требует коллекции `community.docker`; проще прямые скрипты, пока стенд однохостовый.

#### 2.9.6 Ограничения локальных чисел

- Диск homelab (NVMe) быстрее gp3 3000 IOPS / 125 MB/s; числа drain и компакции будут другими. Для сопоставимости — `io.max`/cgroup или fio-калибровка, но это отдельная задача.
- Ядра и память: на 8 vCPU нужно ставить `duckdb_max_threads` и `duckdb_memory_limit` как на AWS-реплике, иначе saturation-картина другая.
- Сеть loopback: время R1/R2/R3 и «хоп» ProxySQL не сравнимы с AWS; годится только для проверки логики и корректности.
- Архитектура: homelab, скорее всего, x86; статья — arm64; собирать оба варианта `.so`.
- Вывод: **локально — корректность и регрессии, AWS — цифры для отчёта.**


### 2.10 Следы старого Ansible (`perf_comparsion_scrpts/ansible/htap_duck/`)

#### 2.10.1 Что искали и где

| Где | Как искали | Результат |
|---|---|---|
| Git-репозиторий | `git log --all`, `git ls-files`, поиск по именам | В репозитории **один коммит** `28cbcee` (initial import), 135 файлов. Каталогов `ansible/`, `htap_duck/`, `perf_comparsion_scrpts/` нет; история мелкая (grafted), старых веток нет |
| Домашний каталог macOS | `find` по `Projects`, `Downloads`, `Documents`, `Desktop` (глубина 6) для каталогов `htap_duck`, `perf_comparsion_scrpts`, `ansible` | Каталогов нет; единственный след — текстовые упоминания |
| Spotlight (имена и содержимое) | `mdfind -name htap_duck`, `mdfind perf_comparsion_scrpts`, `mdfind htap_duck` | Только план AWS-замеров (теперь [bench.md](bench.md), §7), `terraform/main.tf`, `measure/threads_rerun2/setup5b.sh` и заметки на Desktop. Каталога нет |
| Архивы | Поиск `*.tar.gz`, `*.tgz`, `*.tar`, `*.zip`, `*.7z` в тех же каталогах | Ни одного архива с наработками не найдено |
| Time Machine | Снимки `/Volumes/Backups of Mac/2026-12-13-*` (текущий Mac), ограниченный `find` по именам | Следов нет. Это снимки этой машины за 2026-12-13, а не старого AWS-хоста, где жил Ansible |
| Homelab-сервер | С этой машины недоступен; локального checkout `~/Projects/our_venture/{duckdb-engine,dt-plugin}` здесь тоже нет (движок лежит в `~/Downloads/cdc-engine`) | Не проверяли; если Ansible сохранился, то только там, на диске homelab |

#### 2.10.2 Косвенные следы

- `terraform/main.tf:11` — backend указывает на `/home/ubuntu/aurora-gg-orthus-tidb-perftest/perf_comparsion_scrpts/infra/cdc-limits/terraform.tfstate.d`. Это старый путь того самого дерева, где жил Ansible.
- `measure/threads_rerun2/setup5b.sh:3` — `D=/home/ubuntu/aurora-gg-orthus-tidb-perftest/perf_comparsion_scrpts/deploy`, рядом `S=/tmp/claude-1000/.../scratchpad`. Тот же старый репозиторий и тот же стиль путей.
- План AWS-замеров (теперь [bench.md](bench.md), §7.1): описание: `perf_comparsion_scrpts/ansible/htap_duck/` содержал `site.yml`, `site_ready.yml`, инвентарь по тегу `cluster: htap-duck`, ставил MariaDB 11.4 из исходников и ProxySQL, использовал нативную репликацию `CHANGE MASTER`; для CDC-плагина не подходил без переделки.

#### 2.10.3 Вывод

**Старый Ansible не найден.** Он жил на прежней машине (AWS control host) и утрачен вместе с ней; в git его никогда не было, на локальных дисках и в архивах следов нет. Роли `common`, `mariadb`, `duckdb_engine`, `cdc_plugin`, `proxysql`, `bench`, `collect` пишутся заново. Из старого стенда имеет смысл восстановить только идеи: базовые пакеты и `perf`-настройки, установка ProxySQL, группировка инвентаря; нативная репликация и сборка MariaDB 11.4 из исходников больше не нужны.

Если есть доступ к homelab-серверу, стоит проверить один раз: `find /home -type d -name htap_duck 2>/dev/null` и старые каталоги `~/aurora-gg-orthus-tidb-perftest`, `~/perf_comparsion_scrpts`. С этой машины такой доступ не проверялся.


### 2.11 Секреты

#### 2.11.1 Откуда сейчас берутся пароли

| Что | Механизм | Где | Права |
|---|---|---|---|
| `SB_PW`, `CDC_PW` (кластер 2) | `umask 077`, `openssl rand -hex 12`, запись в `secrets.env` | `cdc2_01_setup.sh:6-10` | `secrets.env` 600, каталог `bench-artifacts` вне git |
| `SB_PW`, `CDC_PW` (apply speed) | то же | `cdcas_deploy.sh:30-32` | `secrets.env` 600 |
| `APP_PW`, `CDC_PW`, `MON_PW`, `BENCH_PW` (статья) | то же, четыре пароля | `cdcart_deploy.sh:21-23` | `secrets.env` 600 |
| TLS CA и серверный ключ | `openssl genrsa`/`req`/`x509`, `chmod 600` | `cdc2_02_db.sh:7-17`, `cdcas_deploy.sh` stage `tls_source`, `cdcart_deploy.sh` stage `source` | `*.pem` 600 на control host; `server-key.pem` на сервере 0640 root:mysql |
| Пользователи MySQL | SQL-файлы с паролями из `secrets.env` | `cdc2_02_db.sh` (`source_users.sql`, `replica_users.sql`), `cdcas_deploy.sh`, `cdcart_deploy.sh` | 600; `cdcart` удаляет файл на сервере, `cdc2`/`cdcas` оставляют |
| Пароль клиента | `client_env.sh` / `client.env` | `cdc2_03_prepare.sh:22-25`, `cdcas_deploy.sh:141-144`, `cdcart_deploy.sh` stage `client` | 600; копируется на клиент |
| Пароль CDC | вписан в `z90-duckdb-cdc.cnf` (`duckdb-cdc-source-password`) | `cdc2_05_enable.sh`, `cdcas_deploy.sh` stage `enable`, `cdcart_deploy.sh` stage `enable` | 600 при создании, на сервере 0640 root:mysql |
| ProxySQL admin | `admin/admin` — дефолт, нигде не меняется | `cdcart_deploy.sh:118`, `measure/threads_rerun2/setup5b.sh:15` | фактически публичный пароль |
| ProxySQL monitor | `MON_PW` в ProxySQL, но `monitor/monitor` в сборщике лага | `cdcart_deploy.sh:119-120`, `measure/pr17_htap/lag.sh:7` | рассогласовано |

#### 2.11.2 Что нельзя коммитить

- `secrets.env` (все варианты: `secrets*.env`, `.env`), `client_env.sh`, `client.env`, `env.sh`;
- `*.cnf`, потому что `z90-duckdb-cdc.cnf` содержит пароль CDC; `*.pem`, `*.key`, `*.crt`, `*.p12`, каталоги `tls/` и `rendered/`;
- `*.tfstate`, `*.tfstate.*`, `*.tfstate.backup`, `.terraform/`, `terraform.tfstate.d/`, планы `*.plan`;
- `hosts*.json` и любые inventory с публичными IP; `*.log`;
- приватные SSH-ключи, `known_hosts` с чужими ключами, любые `AWS_*` и `AKIA*`.

Текущий `.gitignore` закрывает `*.tfstate`, `.terraform/`, `terraform.tfstate.d/`, `*.plan`, `*.log`, `secrets.env`, `*.cnf`, `env.sh`, `hosts*.json`. **Не закрыты:** `*.pem`, `*.key`, `*.crt`, `client_env.sh`, `client.env`, `.env`, `tls/`, `rendered/`, `*.p12`, `secrets*.env` (кроме точного `secrets.env`). Это надо добавить до первого пуша с локальным стендом.

Проверка текущего состояния: в 135 tracked-файлах нет `secrets.env`, `*.cnf`, `*.pem`, приватных ключей и строк вида `AKIA...`; пароли в скриптах только генерируемые (`openssl rand`), кроме дефолтного `admin/admin` и `monitor/monitor`. Это не отменяет проверку в CI: один случайный `git add -A` после локального прогона добавит `secrets.env` или `tls/`.

#### 2.11.3 Слабые места

1. **Пароли в аргументах команд.** `mysql -p...`, `mariadb-dump -p...`, `sysbench --mysql-password=...` видны в `ps` и в логах. Нужны `--defaults-extra-file` с 600 либо переменные окружения, но не argv.
2. **`admin/admin` у ProxySQL** и рассогласованный `monitor`: сменить admin-пароль, задать один `MON_PW` и использовать его и в ProxySQL, и в `lag.sh`.
3. **Секреты не ротируются и не удаляются** после сноса стенда; `secrets.env` живёт на control host бессрочно. Нужен `rotate` и `cleanup` в плейбуке.
4. **`source_users.sql` остаётся на сервере** в `cdc2`/`cdcas` (600, но лишний файл); `cdcart` его удаляет — сделать так везде.
5. **`mysql_native_password`** для `duckdb_cdc` — устаревшая схема; TLS обязателен (`REQUIRE SSL`), но лучше перейти на современный плагин аутентификации, если поддерживается.
6. **`StrictHostKeyChecking=no`** — не секрет, но отключает проверку хоста; в Ansible использовать `known_hosts` из инвентаря.
7. **Нет `no_log`**, потому что нет Ansible; в ролях все задачи с паролями и секретами обязаны иметь `no_log: true`.

#### 2.11.4 Что добавить в CI

Минимум — два независимых гейта на каждый PR и push в `main` и `infra/rework`:

1. **Сканер секретов** (`gitleaks` или `trufflehog`) по полной истории. Важно: текущий клон grafted (один коммит), в CI нужен `fetch-depth: 0`, иначе история не проверяется.
2. **Запрет опасных файлов в индексе:** `git ls-files` не должен содержать `secrets*.env`, `client_env.sh`, `client.env`, `*.cnf`, `*.pem`, `*.key`, `*.p12`, `*.tfstate*`, `env.sh`, `hosts*.json`, `tls/`, `rendered/`.
3. **Regex-гейт** как дешёвый fallback (одна команда, без переносов):

```bash
git grep -nE "AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|aws_secret_access_key|mysql_native_password USING PASSWORD" -- . && exit 1 || true
```

4. **Pre-commit hook** с тем же набором, чтобы не ловить это только в CI.
5. **GitHub secret scanning и push protection** включить в настройках репозитория. Для private-репозитория это может требовать GitHub Advanced Security; если недоступно — остаются gitleaks и regex.

Пример job:

```yaml
name: secrets
on: [push, pull_request]
jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: gitleaks/gitleaks-action@v2
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
      - name: forbidden files
        run: |
          if git ls-files | grep -E "(^|/)(secrets[^/]*[.]env|client_env[.]sh|client[.]env|env[.]sh|.*[.](pem|key|crt|p12|cnf|tfstate))$"; then
            echo "forbidden file in git index"; exit 1;
          fi
```

6. **После инцидента:** если секрет уже попал в коммит, недостаточно удалить файл — нужны `git filter-repo`, ротация пароля или ключа и запись в CHANGELOG.

#### 2.11.5 Что сделать сразу

- дописать `.gitignore`: `*.pem`, `*.key`, `*.crt`, `*.p12`, `client_env.sh`, `client.env`, `.env`, `tls/`, `rendered/`, `secrets*.env`;
- сменить `admin/admin` ProxySQL на пароль из `secrets.env`;
- свести `monitor` к одному паролю;
- перевести `mysql`, `mariadb-dump` и `sysbench` на `--defaults-extra-file`;
- в Ansible-ролях — `no_log: true` на всех задачах с паролями и `assert`, что пароль не пустой;
- в `local/up.sh` — генерация `local/secrets.env` с `umask 077` и `.gitignore` на него;
- включить gitleaks и проверку `git ls-files` в CI до первого пуша локального стенда.


### 2.12 Опасное наследие: что нельзя переиспользовать как есть

#### 2.12.1 Фиксированный rand-seed

**Где:**

- `cdc2_03_prepare.sh:25` и `cdcas_deploy.sh:146` — `--rand-seed=42299` при prepare;
- `cdc2_oc_drain.sh:69` и `cdc2_ckl_drain_kmb.sh:69` — `--rand-seed=${SEED:-777}` при заливке бэклога;
- `cdc2_05_ladder_v4.sh:85` — `--rand-seed=$R`, то есть seed равен ставке rate;
- `cdc2_source_max.sh:15` — `--rand-seed=$((4242 + i))`;
- `cdc2_ckl_session2.sh` и `cdc2_oc_probe3.sh` — seed из наносекунд (уже лучше), `cdcas_*` — из `date` (тоже лучше).

**Риск.** Все прогоны с одним seed воспроизводят одну и ту же последовательность транзакций и одни и те же строки. Для парного A/B это может быть плюсом, но тогда это нужно объявлять явно и чередовать порядок. Сейчас же:

- разные варианты плагина на одной ставке получают идентичный поток (seed = rate), поэтому сравнение смещено в пользу «одинаковой» работы и не ловит зависимость от данных;
- повторные drain-прогоны проигрывают один и тот же бэклог, поэтому разброс между прогонами занижен;
- seed не пишется в run-метаданные, и через месяц невозможно понять, какие прогоны парные, а какие независимые.

**Как правильно:** `BENCH_SEED` из env; по умолчанию случайный (`date +%s%N`); для парных A/B — один seed на пару, с записью в `run.json` и чередованием порядка; для независимых повторов — разные seed; все seed логировать. Отдельно запретить `--rand-seed=rate` как неявную корреляцию.

#### 2.12.2 Отсутствие локов между прогонами

**Есть `flock`:** `cdc2_oc_drain.sh`, `cdc2_ckl_drain_kmb.sh`, `cdc2_ckl_session2.sh`, `cdc2_final_live3.sh`, `cdc2_oc_probe3.sh`, `cdc2_restore_baseline.sh`, `cdc2_source_max.sh` (все — на `cluster2.lock`, то есть только для кластера 2).

**Нет локов:** `cdcas_live.sh` и все его варианты, `cdcas_srconly*.sh`, `cdcas_paced*.sh`, `cdcas_drain_session.sh`, `cdc2_05_ladder_v4.sh`, `measure/threads_rerun*/ch_step.sh`, `measure/pr17_htap/run.sh`. План прямо требует «на каждом стенде свой лок, ничего не гоняем вдвоём», но в `cdcas_*` этого нет.

**Что ломается при параллельном запуске:**

- два прогона на одном стенде одновременно меняют `duckdb_max_threads`, `duckdb_memory_limit`, `max_connections`, `max_prepared_stmt_count` через `SET GLOBAL`;
- `pkill -x mpstat` и `pkill -x iostat` в `cdcas_live*.sh` и `cdcas_srconly*.sh` убивают сборщики другого прогона;
- `pr17_htap/run.sh` делает `DELETE FROM mysql_query_rules` и `LOAD ... TO RUNTIME`, снося правила другого сценария;
- `cdcas_rep_set.sh` перезапускает реплику, пока другой прогон пишет;
- drain-скрипты останавливают MariaDB и копируют datadir, пока другой прогон читает.

**Как правильно:** лок на stand (`flock -n /run/cdc-bench/<stand>.lock`), в lock-файле — label и pid; `run.sh` и Ansible-роль `bench` проверяют лок до старта; параллельные сценарии — только на разных стендах; ProxySQL-правила — либо отдельный инстанс на сценарий, либо атомарная замена с проверкой, что других прогонов нет.

#### 2.12.3 Удаление данных без бэкапа

**Где:**

- `cdc2_oc_drain_node.sh:16`, `cdc_drain_node_fancy_kmb.sh:16`, `cdcas_drain_node.py:21` — `rm -rf /var/lib/mysql`, затем копирование из единственного снимка `drain_snap`;
- `measure/threads_rerun/resnap.sh:22` и `threads_rerun2/resnap.sh` — `find /var/lib/mysql/duckdb_cdc -mindepth 1 -delete`, пересоздание таблиц, перезаливка;
- `cdcas_src_tmpfs.sh` — `PURGE BINARY LOGS`, `mount --bind /dev/shm/mysql`, обратный `rsync` и `umount`;
- `cdcart_deploy.sh` — `DROP TABLE IF EXISTS` на реплике; `cdcas_deploy.sh` — пересоздание таблиц;
- `cdc2_restore_baseline.sh` — удаляет `/usr/lib/mysql/plugin/duckdb_cdc.so` и конфиги, ставит старый плагин; без `trap`.

**Риск.** Снимок `drain_snap` — единственная копия данных реплики. Он снимается `cp -a` при остановленном сервере, но без проверки целостности, без checksum и без отдельного диска. Если копия оборвалась или диск переполнился, после `rm -rf /var/lib/mysql` восстановить нечего. Конфиг сохраняется (`drain_orig/conf.d`), данные — нет. `resnap` удаляет spool и таблицы, не спрашивая.

**Как правильно:** снимать копию на отдельный том или EBS snapshot; считать sha256/размер до и после; не удалять оригинал, пока снимок не проверен; держать `trap` на восстановление; destructive-операции — только с `ALLOW_DESTRUCTIVE=1` и тегом `danger`; в `reset.sh` локального стенда — обязательный дамп томов.

#### 2.12.4 `kill -9` и chaos-сценарии

`cdc2_killer.sh`, `cdc2_killer_flush.sh`, ветки `kill9`, `kflush`, `konline@` в `cdc2_oc_drain_node.sh` и `cdc_drain_node_fancy_kmb.sh`, `cdc2_ckl_session2.sh` — убивают `mariadbd` в случайный момент или в фазе `FLUSHING`. Это допустимо только на одноразовом стенде: после серии kill-тестов база и spool могут быть в состоянии, которое нельзя сравнивать с чистым прогоном. Нужен отдельный `chaos.yml`, тег `danger`, явное подтверждение и пересоздание стенда после серии.

#### 2.12.5 tmpfs и bind-mount datadir источника

`cdcas_src_tmpfs.sh` переносит datadir источника в `/dev/shm` через `mount --bind`, предварительно чистит binlog. При перезагрузке, заполнении `/dev/shm` или прерывании скрипта источник остаётся с раздвоенным datadir; данные, записанные в tmpfs, теряются. Скрипт не идемпотентен, без `trap`, выполняется от root. Допустим только на одноразовом source и только вручную; на общем стенде — запрещён. Для реплики временные файлы DuckDB лучше ограничивать `duckdb_max_temp_directory_size`, а не переносить весь datadir.

#### 2.12.6 Глобальное состояние и чужие процессы

- `SET GLOBAL max_connections`, `max_prepared_stmt_count`, `duckdb_max_threads`, `duckdb_memory_limit`, `duckdb_max_temp_directory_size` меняются без гарантированного восстановления. Часть скриптов восстанавливает значение в конце (`go_threads4.sh`, `run_c.sh`), часть — нет; при прерывании значения остаются.
- `pkill -x mpstat` / `iostat` / `vmstat` в `cdcas_live*.sh` и `cdcas_srconly*.sh` не различает свои и чужие процессы.
- `DELETE FROM mysql_query_rules` в `pr17_htap/run.sh` — глобальная операция ProxySQL.
- `DROP VIEW`, `DROP TABLE` в `ch_load.sh`, `resnap.sh` — общие таблицы `sbtest`.

**Как правильно:** настройки — через отдельный инстанс/сессию или с сохранением и восстановлением в `block/rescue`; сборщики — по pid-файлу, а не `pkill`; ProxySQL-правила — на отдельном инстансе или с проверкой отсутствия других прогонов; таблицы — в отдельной БД на прогон.

#### 2.12.7 Нет `trap`, идемпотентности и проверки версий

- `cdcas_deploy.sh` и `cdcart_deploy.sh` останавливают MariaDB и пишут конфиги без `trap`; ошибка на середине оставляет сервер остановленным или полуконфигурированным. `trap` есть только в drain-скриптах (и не спасает от `SIGKILL`).
- Повторный запуск: TLS генерируется только если файла нет; пользователи `IF NOT EXISTS`; позиция binlog в `snapshot_position.txt` может остаться от прошлого запуска; enable делает restart.
- Нет `assert` на версию MariaDB 13.2.1, версию пары `.so`, наличие `libatomic1`; `cdc2_*` вообще ставят 11.4.14.
- `cdcart_deploy.sh` качает arm64-пакет ProxySQL безусловно; на x86-стенде это падает. `setup5b.sh` качает arm64 Go.

**Как правильно:** Ansible `block/rescue/always`, handlers, `assert` версий и sha256 артефактов, `no_log`; один источник версии (group_vars); проверка архитектуры перед скачиванием пакета.

#### 2.12.8 Прочее

- `StrictHostKeyChecking=no` и `UserKnownHostsFile=/dev/null` — 56 вхождений; MITM и подмена хоста не детектируются.
- TLS-сертификаты живут 30 дней; CA-ключ остаётся на control host; ротации нет.
- `mysql_native_password` для CDC-пользователя — устаревшая схема аутентификации.
- `rm -rf $CONF` в drain-скриптах и restore: при отсутствии `drain_orig` конфиг будет удалён, сервер не стартует.
- Многие скрипты требуют root/sudo без ограничений; в Ansible это `become: true` на конкретные задачи, а не на весь play.
- `duckdb.cnf` отсутствует в репозитории и игнорируется (`*.cnf`), но без него deploy реплики неполон; нужен шаблон в роли.


### 2.13 Что проверено, что нет, что осталось

#### 2.13.1 Проверено

- прочитаны все 48 файлов `deploy/` (41 `.sh`, 5 `.py`, 2 `.lua`), для каждого определены назначение, статус, дубли, захардкоженные значения и внешние зависимости;
- проверены ссылки на соседние файлы: найдены 5 отсутствующих (`cdc_node_collect.sh`, `cdc2_05_ladder_mp.sh`, `cdc_ckpt_queryloop.sh`, `cdc_drain_analyze.py`, `cdc2_oc_node.sh`);
- прочитаны `main.tf` и все 20 tfvars, сопоставлены кластеры, машины, AMI, workspace и дубли; отмечены 13 дефектов `main.tf` с номерами строк;
- прочитан план AWS-замеров (теперь [bench.md](bench.md), §7), все 64 файла `measure/`, найдены 18 точных дублей и зависимость от `env.sh`/`~/bench`;
- сверено с docs движка в локальном checkout (`cdc-apply-speed-changes.md`, `cdc-experiments.md`): что уже снято и какие цифры подтверждены;
- прочитана процедура статьи DBTrail и два поста ProxySQL, сопоставлены железо, версии, нагрузка, три отчёта, правила ProxySQL и метрики;
- проверено состояние git: один коммит `28cbcee`, 135 tracked-файлов, ветки на одном коммите, секретов в индексе нет;
- проверены `.gitignore` и все места генерации паролей/ключей;
- выполнен поиск старого Ansible по локальным дискам, Spotlight, архивам и снимкам Time Machine — не найден.

#### 2.13.2 Не проверено

- в AWS не ходили, `terraform apply/plan/validate` не запускали; состояние workspace и наличие инстансов не проверяли (по плану все workspace были пусты, но это данные на дату плана);
- ни один bash-скрипт не исполнялся (правила задачи); выводы о работоспособности — по чтению кода, а не по запуску;
- сырые результаты замеров (`bench-artifacts/cdc-limits/...`) недоступны, поэтому цифры взяты из docs движка и плана, а не пересчитаны;
- homelab-сервер с этой машины недоступен; старый Ansible на нём не искали;
- сборка плагина и загрузка `ha_duckdb.so`/`duckdb_cdc.so` не проверялись, `libatomic1` — вывод по документации и известному поведению, а не по запуску;
- Time Machine проверен ограниченным `find` по именам, а не полным перебором (снимки относятся к текущему Mac, а не к старому AWS-хосту).

#### 2.13.3 Что осталось сделать (по приоритету)

| # | Задача | Зачем | Критерий готовности |
|---|---|---|---|
| 1 | Terraform-модуль + envs (уже в работе) | убрать backend-путь, личные CIDR/ключ, дубли форм | `terraform plan` в чистом env; inventory на выходе; формы as2-build/as3-big/as5/limits4-arm сохранены |
| 2 | Роли `common` и `mariadb` | база для обоих стендов | локальный стенд поднимается, 13.2.1 и TLS на месте |
| 3 | Роли `duckdb_engine` и `cdc_plugin` | целевая пара `.so` и CDC | `Duckdb_cdc_state=RUNNING`, гейт sha256 проходит |
| 4 | `local/` (compose + up/bootstrap/run/reset) | быстрый цикл без AWS | статья 400 tps и drain проходят локально на 8×1M |
| 5 | Роли `bench` и `collect` | перенос замеров и анализа | те же сценарии, что в `deploy/`, с локом и seed в run.json |
| 6 | Восстановить/переписать 5 отсутствующих скриптов | без них лесенка и drain-анализ не работают | файлы есть или заменены тасками |
| 7 | Локи, seed, единый run-каталог | воспроизводимость | два параллельных запуска на одном стенде невозможны; seed в метаданных |
| 8 | Секреты: `.gitignore`, CI, ProxySQL admin, monitor | не слить пароли | gitleaks и `git ls-files`-гейт зелёные; admin не `admin` |
| 9 | Отчёт по замерам в `docs/` | цифры не должны жить только на старом хосте | `docs/`-отчёт с таблицами и ссылками на сырые данные |
| 10 | Решение по статье: DBTrail или только наш CDC; `hop.sh` | понять, что именно повторяем | явно записано в docs, скрипт hop есть или осознанно не нужен |
| 11 | Архив/удаление legacy после миграции | не тащить 11.4.14 и chaos в новые роли | legacy в `docs/archive/`, из ролей не вызывается |

#### 2.13.4 Что изменено этим отчётом

Этот отчёт ничего в репозитории не менял: ни один файл `deploy/`, `terraform/`, `measure/` не изменялся, не удалялся и не переписывался; ничего не запускалось, в AWS не ходили.

### 2.14 Приложение A. Быстрый справочник

| Параметр | Значение |
|---|---|
| Целевая MariaDB | **13.2.1** из `archive.mariadb.org/mariadb-13.2.1/repo/ubuntu noble`; 12.3.4 — только запасной вариант для демо |
| Плагин | **2.0.1-3;duckdb-api=10** — пара из одного дерева на 2026-12-14 (ветка `cdc-apply-speed`); релизный пакет — 2.0.1 (API 8); два модуля `ha_duckdb.so` + `duckdb_cdc.so`; нужен `libatomic1` |
| DuckDB | 2.0.1 (сабмодуль `third_parties/duckdb` `8d78114e`) |
| ProxySQL | локально 3.0.13 (`local/compose.yaml`); статья DBTrail — 3.1.12 (`proxysql_3.1.12-ubuntu24_arm64.deb`, для x86 нужен amd64-пакет) |
| sysbench | 1.0.20, `oltp_read_write.lua` в `/usr/share/sysbench` |
| CH-benCH | go-tpc, Go 1.25.4 (arm64 в `setup5b.sh`), 100 складов |
| AWS | `us-east-1`, `us-east-1c`; ключ `orthus-bench-20260728T1639Z`; AMI x86 `ami-0b9493369813fed42`, arm64 `ami-04766a25e3caffdc1` |
| Железо статьи | src m7g.2xlarge, rep m7g.2xlarge (сборка на c7g.8xlarge), cli m7g.xlarge; gp3 200/200/40 GB, 3000 IOPS / 125 MB/s |
| Порты | 3306 MariaDB; 6032 ProxySQL admin; 6033 app; 6034 AP (CH-benCH); 3309 DBTrail (статья) |
| Пути | `/srv/cdc` (кластер 2), `/srv/as` (apply speed), `/home/ubuntu/bench-artifacts/cdc-limits/<stand>`, `/var/lib/mysql/{__duckdb.db,__duckdb.db.wal,duckdb_cdc,duckdb_tmp}`, `/etc/mysql/mariadb.conf.d/{97-replica-base.cnf,98-duckdb.cnf,99-cdc-source.cnf,z90-duckdb-cdc.cnf,zzz-par.cnf,zz-par.cnf}` |
| Пользователи | `bench` (нагрузка), `loader` (заливка), `app` (чтение), `monitor` (лаги), `duckdb_cdc` (CDC, `REQUIRE SSL`), ProxySQL `admin` |
| Константы стенда | 8 таблиц, 10M строк на AWS (локально 100k — §1.3.1), бэклог 3–4M tx, stream `cdc-limits`/`cdc-as2`/`cdc-art`, server-id 101/112405/3 |

### 2.15 Приложение B. Внешние зависимости

| Зависимость | Где нужна | Кто ставит |
|---|---|---|
| sysbench 1.0.20 | prepare, live, drain, saturation, статья | `cdcas_s1_base.sh` (distro-пакет); `cdcart_deploy.sh` не ставит |
| `mariadb-client`, `mariadb-dump` | deploy, snapshot, заливка | apt в `cdc2_01_setup.sh`, частично в `cdcart_deploy.sh` (только client) |
| ProxySQL 3.1.12 deb | статья | `cdcart_deploy.sh` скачивает с GitHub, только arm64 |
| Go 1.25.4 и исходники go-tpc | CH-benCH | `setup5b.sh`, из scratchpad-пути |
| `perf`, `gdb`, `strace`, `sysstat`, `iotop` | профилирование и сбор | `cdcas_s1_base.sh`, `cdc2_01_setup.sh` |
| `mariadb-test` (`std_data`) | TLS для `drain.py` | `cdcas_s1_base.sh` |
| `openssl` | TLS | `cdcas_s1_base.sh`, `cdc2_01_setup.sh` |
| UDF `run_in_duckdb` | DDL, `CHECKPOINT`, `pos.sql` | сам плагин движка |
| python3 | анализаторы и `cdcas_drain_node.py` | базовый образ Ubuntu |
| **`libatomic1`** | загрузка `ha_duckdb.so` | **не ставит ни один скрипт** — добавить в `common`/`duckdb_engine` |

### 2.16 Приложение C. Где что искать в репозитории

| Что | Файл |
|---|---|
| План замеров | [bench.md](bench.md), §7 |
| Статья и ProxySQL | `deploy/cdcart_deploy.sh`, `measure/pr17_htap/run.sh` |
| Apply speed deploy | `deploy/cdcas_deploy.sh`, `deploy/cdcas_s1_base.sh` |
| Drain | `deploy/cdcas_drain_session.sh`, `deploy/cdcas_drain_node.py` |
| Live/paced/source-only | `deploy/cdcas_live.sh`, `deploy/cdcas_paced.sh`, `deploy/cdcas_srconly4.sh` |
| Метрики | `deploy/cdcas_collect2.sh`, `deploy/cdcas_analyze.py` |
| Старый стенд | `deploy/cdc2_*`, `deploy/cdc_drain_node_fancy_kmb.sh` |
| Terraform (legacy) | `terraform/main.tf`, `terraform/*.tfvars`; текущие формы — `terraform/envs/` |
| Замеры | `measure/pr17_htap/`, `measure/threads_rerun/`, `measure/threads_rerun2/` |

---

Конец части 2. Отчёт (2026-12-13) готовился для переноса инфраструктуры в `terraform/{modules,envs}`, `ansible/{roles,playbooks,inventories}` и `local/`; все замечания — предложения, ничего в репозитории не менялось.
