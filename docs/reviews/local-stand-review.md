# Ревью локального стенда (`local/`)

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
