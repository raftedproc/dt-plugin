# Локальный homelab-стенд

Один и тот же стенд, что в AWS, но в Docker на одной машине:

| Сервис | Контейнер | Порт | Что внутри |
|---|---|---|---|
| source | cdc-bench-source | 127.0.0.1:13306 | MariaDB 13.2.1, ROW/FULL/CRC32 binlog |
| replica | cdc-bench-replica | 127.0.0.1:13307 | MariaDB 13.2.1 + DuckDB engine; в режиме пары — локально собранные engine и CDC |
| client | cdc-bench-client | — | sysbench 1.0.20, mariadb-client, Python |
| proxysql | cdc-bench-proxysql | 16033 → 6033 (MySQL), 16032 → 6032 (admin) | ProxySQL 3.0.13 |

Порты наружу: 13306, 13307, 16033 (MySQL) и 16032 (admin), по умолчанию
только на 127.0.0.1. `LOCAL_BIND_ADDR` в local/.env (или в окружении) меняет
адрес прослушивания: `LOCAL_BIND_ADDR=0.0.0.0` открывает стенд в LAN, но
вместе с ним открывается и admin-порт ProxySQL 16032, поэтому это осознанное
временное действие. Пароли генерируются в local/.env при первом up.sh.

У реплики два режима; режим хранится в REPLICA_TARGET (local/.env):

* `analytics` (по умолчанию) — движок из релизного пакета
  mariadb-plugin-duckdb, CDC нет;
* `analytics-pair` — `ha_duckdb.so` и `duckdb_cdc.so`, собранные из одного
  дерева исходников и лежащие в `local/images/mariadb/duckdb-pair/`.

Переключение: `./local/up.sh --pair` и `./local/up.sh --analytics`,
подробности — в разделе «Режим пары».

## Почему образ собирается, а не берётся с Docker Hub

Официальный mariadb:13.2.1 — это RC на Ubuntu 26.04 (ubu2604), а
архив 13.2.1 и замеры используют Ubuntu 24.04 (noble). Поэтому
local/images/mariadb/Dockerfile собирает FROM ubuntu:24.04, подключает
archive.mariadb.org/mariadb-13.2.1/repo/ubuntu noble и ставит точные
пакеты 1:13.2.1+maria~ubu2404. Для аналитического узла добавляется
mariadb-plugin-duckdb=1:13.2.1-2.0.1+maria~ubu2404 и libatomic1.
Режим пары этот пакет не ставит: та же база (стадия base) плюс четыре
файла из local/images/mariadb/duckdb-pair (стадия analytics-pair).
mariadb-install-db в Dockerfile условный: пакет уже инициализирует
datadir, шаг нужен только если его нет.

## Запуск

```bash
./local/up.sh              # собрать и поднять, сгенерировать .env/TLS/secrets.yml
./local/up.sh --pair       # то же, но реплика из локально собранной пары
./local/up.sh --analytics  # вернуть релизный движок без CDC
./local/up.sh --no-build   # только перезапустить/переконфигурировать
./local/up.sh --reset-stats # + сбросить digest ProxySQL перед проверкой маршрутов
./local/up.sh --context homelab   # удалённый DOCKER_CONTEXT

./local/status.sh          # режим, версии, DuckDB/CDC, ProxySQL
./local/check-routing.sh   # report -> hostgroup 30, OLTP -> hostgroup 10
./local/down.sh            # остановить, данные сохранить
./local/down.sh --volumes  # остановить и удалить данные
./local/reset.sh           # down --volumes + up

./local/status.sh --context homelab
./local/check-routing.sh --context homelab
./local/down.sh --context homelab
./local/reset.sh --context homelab   # тома и старт на одном и том же демоне
```

`--context` понимают все скрипты. `reset.sh` передаёт его и в `down.sh`, и в
`up.sh`, поэтому `reset.sh --context homelab` сносит тома удалённого демона,
а не локального (раньше `down` шёл без контекста).

up.sh делает всё одной командой:

1. создаёт .env со случайными паролями (если файла нет);
2. генерирует локальный CA и сертификат с SAN source,replica,localhost;
3. рендерит init SQL, proxysql.cnf и SQL применения правил;
4. собирает образы и поднимает контейнеры с healthcheck; в режиме пары
   сначала проверяет четыре файла в duckdb-pair/, затем собирает
   cdc-bench/mariadb:<ver>-pair, перетегирует её в
   cdc-bench/mariadb:<ver>-duckdb (это имя стартует compose) и
   пересоздаёт replica, чтобы модули точно взялись из нового образа;
5. применяет init SQL; runtime-конфигурацию ProxySQL — только если изменились
   отрендеренные proxysql.cnf/apply.sql (sha256 в runtime/proxysql/.applied)
   или пересоздан контейнер proxysql; сам ProxySQL перезапускается только
   когда пересоздан бэкенд (он кэширует Docker DNS), поэтому повторный
   up.sh не рвёт соединения и не обнуляет статистику;
6. запускает check-routing.sh: отчётный запрос должен уйти в hostgroup 30,
   а обычный OLTP — остаться в 10; статистику digest скрипт не очищает, он
   сравнивает только строки, обновлённые его же пробами, а полная очистка
   включается флагом `--reset-stats`;
7. сверяет sha256 модулей в контейнере с файлами сборки и печатает, в
   каком режиме поднят стенд (расхождение — ошибка, а не молчание);
8. пишет local/secrets.yml (chmod 600) для Ansible.

Параллельный запуск защищён flock (на macOS — fallback на lock-каталог).
rm -rf в скриптах нет.

Повторный up.sh теперь идемпотентен для ProxySQL, но посреди замера его
всё равно не запускайте: init SQL и пересоздание контейнеров (--pair)
относятся к простою стенда.

## Что уходит в build-контекст

`local/.dockerignore` оставляет в контексте только то, что нужно Dockerfile'ам
(`images/`). Исключены `.env`, `secrets.yml`, `runtime/` (init SQL и
proxysql.cnf с паролями, TLS-ключи), `artifacts/`, `*.key`, `*.pem`,
`__pycache__` и служебные файлы замка. Поэтому пароли и приватные ключи не
уезжают на Docker-демон (и по сети при `--context homelab`), а контекст не
растёт от bench-результатов и pair-артефактов.

## Ansible на локальном стенде

```bash
ansible-galaxy collection install -r ansible/requirements.yml

ANSIBLE_CONFIG=ansible/ansible.cfg \
  ansible-playbook -i ansible/inventories/local/hosts.yml \
  ansible/playbooks/local.yml
```

Инвентарь ansible/inventories/local/hosts.yml использует
community.docker.docker, ansible_user: root, ansible_become: false
и те же роли, что AWS. Группа local отключает установку пакетов, systemd,
sysctl и перенастраивает профили MariaDB под ноутбук (512M buffer pool,
2G binlog limit).

Проверено:

* первый прогон настраивает source/replica/engine и фикстуру;
* повторный прогон даёт changed=0 на всех узлах;
* --check на подготовленном стенде проходит без изменений.

Для локального Docker-плагина нужны Python-пакеты в окружении Ansible:
pipx inject ansible-core requests docker.

## CDC-артефакт

duckdb_cdc.so не лежит в release. Для режима `analytics` его можно
положить сюда:

```
local/artifacts/duckdb_cdc.so
```

Entrypoint копирует все *.so из /opt/cdc-artifacts в plugin dir при
старте контейнера. Без артефакта стенд работает в режиме «только движок»:
SHOW ENGINES → DUCKDB YES, CDC-плей не включается. После добавления
файла перезапустите ./local/up.sh --no-build (или docker restart) и
запустите local.yml; snapshot создаст таблицы на реплике.

В режиме пары этот путь не нужен и опасен: модули уже в образе, а
entrypoint всё равно копирует `local/artifacts/*.so` поверх них. Держите
каталог пустым (или положите байт-в-байт те же модули): up.sh
предупреждает о подмене, а status.sh сравнивает sha256 контейнера с
`duckdb-pair/`.

## Режим пары: локально собранные движок и CDC

### Зачем

Релизный mariadb-plugin-duckdb для 13.2.1 содержит только движок
(ha_duckdb.so); CDC (duckdb_cdc.so) в релиз не входит и собирается из
ветки cdc-apply-speed. Это два модуля одного плагина: у них общая версия
(2.0.1-3 из файла VERSIONS) и общий Plugin API, а движок проверяет API и
ABI CDC при инициализации. Если движок взять из релиза, а CDC собрать
из другого дерева (или на другой версии SDK), пара может не загрузиться
или отказаться работать. Режим пары кладёт в образ оба модуля из одной
сборки, поэтому версии и API у них гарантированно совпадают.

### Что лежит в local/images/mariadb/duckdb-pair/

Цель analytics-pair в local/images/mariadb/Dockerfile копирует ровно
четыре файла:

| Файл | Откуда | Куда в образе |
|---|---|---|
| ha_duckdb.so | build/ha_duckdb.so | /usr/lib/mysql/plugin/ha_duckdb.so |
| duckdb_cdc.so | build-cdc/duckdb_cdc.so | /usr/lib/mysql/plugin/duckdb_cdc.so |
| duckdb.cnf | duckdb.cnf из корня дерева | /etc/mysql/mariadb.conf.d/50-duckdb.cnf |
| z90-duckdb-cdc.cnf | операторский конфиг CDC | /etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf |

z90-duckdb-cdc.cnf должен содержать хотя бы именованную загрузку модуля
(остальное допишет Ansible на local.yml своим шаблоном с паролем и
позицией):

```ini
[mariadbd]
plugin-maturity=gamma
plugin-load-add=DUCKDB_CDC=duckdb_cdc.so
duckdb-cdc-enabled=OFF
```

### Как собрать артефакты

Нужны MariaDB ровно 13.2.1 с Development/SDK-компонентом (заголовки
mariadbd и клиента), cmake, ninja, ccache, zlib1g-dev, libssl-dev;
CDC собирается только на 64-bit Linux. Исходники ветки cdc-apply-speed
в репозитории duckdb-engine:

```bash
cd <duckdb-engine checkout>        # ветка cdc-apply-speed
git submodule update --init        # DuckDB и quack

# вариант 1: build.sh собирает оба проекта в build/ и build-cdc/
./build.sh -t RelWithDebInfo -c

# вариант 2: по отдельности; движок качает DuckDB, CDC от него не зависит
cmake -S . -B build -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build -j
cmake -S cdc -B build-cdc -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build-cdc -j 4
```

Затем скопировать результат в репозиторий стенда:

```bash
cp build/ha_duckdb.so         local/images/mariadb/duckdb-pair/
cp build-cdc/duckdb_cdc.so    local/images/mariadb/duckdb-pair/
cp duckdb.cnf                 local/images/mariadb/duckdb-pair/
cp cdc/duckdb-cdc.cnf.example local/images/mariadb/duckdb-pair/z90-duckdb-cdc.cnf
```

### Какие версии должны совпадать

* MariaDB — ровно 13.2.1 и SDK той же сборки: плагин использует
  внутренности сервера и на другой версии или пакете не грузится.
* Версия модулей — общая, из файла VERSIONS (в ветке `cdc-apply-speed`
  сейчас 2.0.1-3); она видна как PLUGIN_VERSION.
* Plugin API — `DUCKDB_PLUGIN_API_VERSION` в `duckdb_plugin_api.h`.
  Оба модуля встраивают его в версию плагина суффиксом `;duckdb-api=N`,
  а движок сверяет API/ABI CDC при инициализации.
* В ветке `cdc-apply-speed` (HEAD `f32fc83`, «chore: release 2.0.1-3 for
  plugin API 10») `VERSIONS` даёт `2.0.1-3`, а `duckdb_plugin_api.h` —
  `DUCKDB_PLUGIN_API_VERSION 10U`, то есть рабочая пара печатает
  `2.0.1-3;duckdb-api=10`. Фактическое значение всё равно смотрите в
  `information_schema.PLUGINS` (ниже): у пары N должен совпадать у обоих
  модулей.

### Как поднять и проверить

```bash
./local/up.sh --pair
```

Скрипт проверяет наличие четырёх файлов (и печатает, что именно собрать,
если чего-то нет), собирает cdc-bench/mariadb:<ver>-pair, перетегирует
её в cdc-bench/mariadb:<ver>-duckdb и после запуска сверяет sha256 модулей
в контейнере с duckdb-pair/. Если контейнер остался от другого режима
или local/artifacts подменил движок, up.sh падает с объяснением.

Проверка режима и версий:

```bash
./local/status.sh
```

Ожидаемый вывод для рабочей пары:

```
== replica mode
  pair: ha_duckdb.so and duckdb_cdc.so match local/images/mariadb/duckdb-pair
== replica plugins
  engine  ACTIVE   2.0.1-3;duckdb-api=10
  CDC     ACTIVE   2.0.1-3;duckdb-api=10
  plugin API: 10
```

Строка DUCKDB_CDC появится после того, как local.yml отрендерит
z90-duckdb-cdc.cnf и роль cdc_plugin включит CDC; до этого status.sh
печатает, что модуль запечён, но ещё не загружен.

Через SQL то же самое:

```bash
docker compose -f local/compose.yaml exec -T replica mariadb -N -B <<'SQL'
SELECT PLUGIN_NAME, PLUGIN_STATUS, PLUGIN_VERSION
FROM information_schema.PLUGINS WHERE PLUGIN_NAME LIKE 'DUCKDB%';
SQL
```

Признаки совместимой пары: обе строки ACTIVE, одинаковый суффикс
`;duckdb-api=N` и одна версия. Если CDC собран под другой API, движок
отвергает его при загрузке: строки DUCKDB_CDC в PLUGINS не будет, в
логе сервера — ошибка (docker compose logs replica), status.sh выдаёт
предупреждение.

Дополнительная проверка — побайтовое совпадение модулей:

```bash
sha256sum local/images/mariadb/duckdb-pair/*.so
docker compose -f local/compose.yaml exec -T replica sha256sum \
  /usr/lib/mysql/plugin/ha_duckdb.so /usr/lib/mysql/plugin/duckdb_cdc.so
```

### Переключение режимов и теги образов

* `--pair` записывает REPLICA_TARGET=analytics-pair в local/.env; compose
  читает этот файл, поэтому последующие `./local/up.sh --no-build` и
  `reset.sh` остаются в режиме пары.
* `--analytics` возвращает REPLICA_TARGET=analytics; без --no-build
  релизный слой пересобирается заново.
* В реестре живут оба тега: `cdc-bench/mariadb:<ver>-pair` (что собрали)
  и `cdc-bench/mariadb:<ver>-duckdb` (что стартует compose). `down.sh --purge`
  удаляет только второй тег, `-pair` удаляется вручную (`docker image rm`).

### Ловушки

* `local/artifacts/*.so` копируются entrypoint поверх плагинов образа.
  В режиме пары каталог должен быть пустым (или содержать байт-в-байт
  те же модули), иначе пара перестаёт быть парой.
* Ansible-роль cdc_plugin на local.yml перезаписывает
  z90-duckdb-cdc.cnf своим шаблоном с паролем и позицией. Это ожидаемо;
  повторный up.sh --pair возвращает запечённый конфиг.
* Образ пары — Linux той архитектуры, где шла сборка (на homelab
  x86_64). Для macOS arm64 собирайте на homelab через --context.
* Не смешивайте движок из релиза с CDC из пары (и наоборот): это разные
  API, такой стенд не загрузит CDC.

## ProxySQL и правило маршрутизации

Правило написано через `match_pattern` — это PCRE по **сырому тексту**
запроса, а не по нормализованному digest. Поэтому оно записано без пробелов
после запятых, ровно так, как уходит запрос (нормализация с заменой
литералов на `?` действует только у `match_digest` и у `digest_text` в
`stats_mysql_query_digest`, по которому проверяется маршрут). Правило:

```
^SELECT (k % 100 AS bucket|k % 1000 AS b,|id,k FROM sbtest[0-9]+ ORDER BY k)
```

Для проверки маршрута в харнессе `bench/` скрипт `tools/sql_digest.py`
приводит обе стороны к канонической форме (литералы → `?`, комментарии и лишние пробелы убраны),
потому что сравнивать сырой SQL с `digest_text` нельзя; само правило от
этого не меняется.

up.sh применяет его не только в proxysql.cnf, но и через admin SQL
(local/config/proxysql-apply.sql.tmpl), иначе ProxySQL после рестарта
может оставить старое правило из /var/lib/proxysql. SQL применяется только
когда отрендеренные файлы изменились (sha256 в runtime/proxysql/.applied)
или контейнер proxysql пересоздан; ProxySQL перезапускается только при
пересоздании бэкенда, а статистику digest этот SQL больше не трогает.
Проверка
(local/check-routing.sh, её же вызывает up.sh) идёт в обе стороны:

* отчётный запрос `SELECT id,k FROM sbtest3 ORDER BY k LIMIT 1` должен
  уйти в hostgroup 30;
* обычный OLTP-запрос (`SELECT CONNECTION_ID()`, а при наличии данных на
  source — ещё и точечный `SELECT id,k FROM sbtest3 WHERE id=1`) должен
  остаться в hostgroup 10: правило не должно ловить лишнее.

Статистику скрипт не очищает: он запоминает время перед пробами и смотрит
только строки stats_mysql_query_digest с last_seen не старше этой отметки,
поэтому запущенный замер сохраняет свои счётчики. Полная очистка —
только по явному флагу `./local/check-routing.sh --reset-stats` (up.sh
прокидывает его, если сам вызван с `--reset-stats`). Ожидаемый вывод:

```
report query -> hostgroup 30 (count 1)
OLTP query SELECT CONNECTION_ID() -> hostgroup 10 (count 1)

routing is correct: report query -> hostgroup 30, OLTP -> hostgroup 10
```

Если проверка упала, скрипт печатает фактический hostgroup и digest-
строку; up.sh в этом случае завершается с ошибкой. Роль
ansible/roles/proxysql содержит такую же проверку
(proxysql_verify_report_rule) для AWS и запускает её после snapshot.

`./local/status.sh` показывает режим (analytics/pair по sha256 движка в
контейнере), PLUGIN_VERSION движка, статус DUCKDB_CDC, Plugin API,
состояние CDC (Duckdb_cdc_state, applied/received, lag, error) и
предупреждения: модуль CDC лежит в образе, но не загружен; API движка и
CDC различаются; local/artifacts перекрывает модули образа.

## Схема

База везде одна — cdc_bench, таблицы — sbtest1..N (8 по умолчанию).
source-init.sql/replica-init.sql создают только базу и пользователей;
таблицы создаёт bench prepare на source и CDC snapshot на replica.
Для маршрутного теста replica-init.sql создаёт крошечную таблицу
cdc_bench.sbtest3 (1 строка), если её ещё нет; snapshot позже
пересоздаёт её из source, поэтому данные не смешиваются.

## Ограничения

* Docker Desktop на macOS — arm64; архив MariaDB и плагин имеют arm64
  пакеты, но готовый .deb engine из release только amd64. Режим repo
  (по умолчанию) собирается и на arm64.
* Образ пары собирается под архитектуру Docker-хоста: на macOS arm64
  собирайте на homelab через --context, иначе .so не загрузятся.
* На удалённом homelab bind-mount пути (runtime/, artifacts/, а также
  images/mariadb/duckdb-pair/) должны существовать на той машине;
  запускайте up.sh из клона репозитория на homelab или через
  DOCKER_CONTEXT (build context передаётся с хоста).
* `--context` понимают up.sh, down.sh, status.sh и check-routing.sh;
  reset.sh передаёт контекст в оба шага, поэтому тома удаляются на том же
  демоне, на котором стенд затем поднимается.
* local/ не запускает сбор метрик и live-прогон; это делают AWS-плейбуки
  или отдельные команды bench.
