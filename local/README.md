# Локальный homelab-стенд

Один и тот же стенд, что в AWS, но в Docker на одной машине:

| Сервис | Контейнер | Порт | Что внутри |
|---|---|---|---|
| source | cdc-bench-source | 127.0.0.1:13306 | MariaDB 13.2.1, ROW/FULL/CRC32 binlog |
| replica | cdc-bench-replica | 127.0.0.1:13307 | MariaDB 13.2.1 + DuckDB engine (+ CDC при артефакте) |
| client | cdc-bench-client | — | sysbench 1.0.20, mariadb-client, Python |
| proxysql | cdc-bench-proxysql | 6033 (MySQL), 6032 (admin) | ProxySQL 3.0.13 |

Порты наружу: 13306, 13307, 16033 (MySQL) и 16032 (admin).
Пароли генерируются в local/.env при первом up.sh.

## Почему образ собирается, а не берётся с Docker Hub

Официальный mariadb:13.2.1 — это RC на Ubuntu 26.04 (ubu2604), а
архив 13.2.1 и замеры используют Ubuntu 24.04 (noble). Поэтому
local/images/mariadb/Dockerfile собирает FROM ubuntu:24.04, подключает
archive.mariadb.org/mariadb-13.2.1/repo/ubuntu noble и ставит точные
пакеты 1:13.2.1+maria~ubu2404. Для аналитического узла добавляется
mariadb-plugin-duckdb=1:13.2.1-2.0.1+maria~ubu2404 и libatomic1.
mariadb-install-db в Dockerfile условный: пакет уже инициализирует
datadir, шаг нужен только если его нет.

## Запуск

```bash
./local/up.sh              # собрать и поднять, сгенерировать .env/TLS/secrets.yml
./local/up.sh --no-build   # только перезапустить/переконфигурировать
./local/up.sh --context homelab   # удалённый DOCKER_CONTEXT

./local/status.sh          # ps, версии, DuckDB, CDC, ProxySQL
./local/check-routing.sh   # report query -> hostgroup 30 с digest
./local/down.sh            # остановить, данные сохранить
./local/down.sh --volumes  # остановить и удалить данные
./local/reset.sh           # down --volumes + up
```

up.sh делает всё одной командой:

1. создаёт .env со случайными паролями (если файла нет);
2. генерирует локальный CA и сертификат с SAN source,replica,localhost;
3. рендерит init SQL, proxysql.cnf и SQL применения правил;
4. собирает образы и поднимает контейнеры с healthcheck;
5. применяет init SQL и runtime-конфигурацию ProxySQL;
6. отправляет отчётный запрос через ProxySQL и проверяет
   stats_mysql_query_digest: должен быть hostgroup=30;
7. пишет local/secrets.yml (chmod 600) для Ansible.

Параллельный запуск защищён flock (на macOS — fallback на lock-каталог).
rm -rf в скриптах нет.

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

duckdb_cdc.so не лежит в release. Положите его сюда:

```
local/artifacts/duckdb_cdc.so
```

Entrypoint копирует все *.so из /opt/cdc-artifacts в plugin dir при
старте контейнера. Без артефакта стенд работает в режиме «только движок»:
SHOW ENGINES → DUCKDB YES, CDC-плей не включается. После добавления
файла перезапустите ./local/up.sh --no-build (или docker restart) и
запустите local.yml; snapshot создаст таблицы на реплике.

## ProxySQL и правило маршрутизации

ProxySQL матчит не исходный SQL, а нормализованный digest_text; пробелы
после запятых в нём убираются. Поэтому правило записано как:

```
^SELECT (k % 100 AS bucket|k % 1000 AS b,|id,k FROM sbtest[0-9]+ ORDER BY k)
```

up.sh применяет его не только в proxysql.cnf, но и через admin SQL
(local/config/proxysql-apply.sql.tmpl), иначе ProxySQL после рестарта
может оставить старое правило из /var/lib/proxysql. Проверка:

```
ProxySQL report query -> hostgroup 30
```

Если проверка упала, up.sh печатает фактическую строку digest и выходит
с ошибкой. Роль ansible/roles/proxysql содержит такую же проверку
(proxysql_verify_report_rule) для AWS и запускает её после snapshot.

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
* На удалённом homelab bind-mount пути (runtime/, artifacts/) должны
  существовать на той машине; запускайте up.sh из клона репозитория
  на homelab или через DOCKER_CONTEXT.
* local/ не запускает сбор метрик и live-прогон; это делают AWS-плейбуки
  или отдельные команды bench.