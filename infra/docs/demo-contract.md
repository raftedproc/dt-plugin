# Демо-стенд CDC: контракт для Александра

Документ описывает демонстрационный стенд MariaDB + движок DuckDB + CDC с
маршрутизацией отчётов через ProxySQL и дашбордом Grafana. Код лежит в
`ansible/roles/grafana`, `ansible/roles/snapshot`,
`ansible/inventories/magento` и `ansible/playbooks/demo.yml`.

Стенд ставится одним плейбуком на три хоста. Ничего не запускается на AWS и
на домашнем стенде: плейбук работает только с тем инвентарём, который ему
дали.

Наш собственный демо-стенд на AWS (sysbench, ProxySQL, Grafana, данные из
S3, таймер самоудаления) поднимается одной командой `bench/aws/demo.sh up`;
как им пользоваться — [stand.md](stand.md) §1.10.

## 1. Что показывает демо

| Что | Где смотреть |
|---|---|
| Отчёты InnoDB против реплики DuckDB, свежесть данных, OLTP p95 | демо-дашборд `cdc-demo-story` |
| Скорость применения CDC (транзакций/с) | инженерный дашборд `cdc-demo`, панель `CDC applied` |
| Лаг применения и возраст очереди | панели `CDC apply lag` и `CDC backlog` |
| Память DuckDB и размер `duckdb.db` | панели `DuckDB memory` и `DuckDB database size` |
| TPS OLTP-хоста (только commit) | панель `OLTP commits/s` |
| Запросы и соединения ProxySQL, маршрутизация по hostgroup | панели `ProxySQL` и `Hostgroup` |
| Снапшот стенда с манифестом и checksums | `/opt/snapshot/<label>/manifest.json` |

Ускорения отчётов на демо-дашборде (InnoDB против DuckDB) измерены 16.12 на
AWS m7g.2xlarge с таблицами по 10M строк. С фикстурой по 1M строк (значение
по умолчанию на ваших хостах) эти числа несопоставимы. TPS везде считается
только по commit (`Com_commit`), rollback не входит.

Данные для демо — фикстура sysbench `cdc_bench` (восемь таблиц `sbtest1..8`).
Схемы Magento не читаются и не меняются.

## 2. Что нужно от Александра

### 2.1 Хосты

| Роль | Кол-во | ОС | Минимум | Что ставит плейбук |
|---|---|---|---|---|
| OLTP (`oltp`) | 1 | Ubuntu 24.04 | 4 vCPU, 16 ГБ RAM, 100 ГБ | MariaDB 13.2.1, база `cdc_bench` с фикстурой |
| Аналитика (`analytics`) | 1 | Ubuntu 24.04 | 8 vCPU, 32 ГБ RAM, 150 ГБ | MariaDB 13.2.1 + движок DuckDB + `duckdb_cdc.so` |
| Клиент (`client`) | 1 | Ubuntu 24.04 | 4 vCPU, 8 ГБ RAM, 50 ГБ | sysbench, ProxySQL, Docker, Grafana |

Версии MariaDB, движка DuckDB и модуля CDC зафиксированы в
`ansible/group_vars/all.yml`. Если на OLTP уже стоит рабочий MySQL/MariaDB
Магенты, ставьте
`demo_manage_oltp=false`: плейбук не будет трогать этот хост, но фикстура и
начальный снапшот CDC тогда не создаются (см. §9).

Control-хост (ваш ноутбук или CI) — не отдельная машина стенда: на нём нужны
`ansible-core` 2.16 или новее и коллекции из `ansible/requirements.yml`.

### 2.2 Доступ

* SSH-ключ и пользователь с `sudo` без пароля на всех трёх хостах (в
  примере инвентаря это `ubuntu`).
* Порт 22 с control-хоста на все три хоста.
* `sudo` нужен для `apt`, `systemd`, `docker` и локального `root`-сокета
  MariaDB; пароль root MariaDB не требуется (unix_socket auth).
* Исходящий интернет с хостов: репозиторий `archive.mariadb.org`, обычные
  репозитории Ubuntu и `docker.io`/Docker Hub для образа Grafana.
* AWS-ключи и terraform не нужны.

### 2.3 Сеть и порты

| Откуда | Куда | Порт | Зачем |
|---|---|---|---|
| Аналитика | OLTP | 3306 | чтение binlog плагином CDC |
| Клиент | OLTP | 3306 | фикстура sysbench и `COUNT(*)` для снапшота |
| Клиент | Аналитика | 3306 | Grafana, сборщики метрик и запись `cdc_demo.metrics` |
| Ваш браузер | Клиент | 3000 | Grafana (или SSH-туннель) |
| Клиент | локально | 6032 | admin-интерфейс ProxySQL, наружу не открывается |
| Клиент | локально | 6033 | прикладной порт ProxySQL |

Остальные порты открывать не нужно. Порт 3000 можно не публиковать наружу и
ходить туннелем: `ssh -L 3000:127.0.0.1:3000 ubuntu@CLIENT`.

По умолчанию плейбук ставит MariaDB на OLTP-хост. Если это рабочая база
Магенты, сначала поставьте `demo_manage_oltp=false` (см. §9): установка
MariaDB поверх существующего MySQL недопустима.

### 2.4 Артефакты: пара `ha_duckdb.so` и `duckdb_cdc.so`

Движок DuckDB и модуль CDC ставятся парой из одной сборки. Роли их не
скачивают: положите пару на control-хост в каталог архитектуры аналитики
(`amd64` или `arm64`):

```
local/artifacts/pair/<amd64|arm64>/ha_duckdb.so
local/artifacts/pair/<amd64|arm64>/duckdb_cdc.so
local/artifacts/pair/<amd64|arm64>/SHA256SUMS
```

`SHA256SUMS` — вывод `sha256sum ha_duckdb.so duckdb_cdc.so`; с ним роли
сверяют оба файла на control-хосте и на аналитике. Каталог задаётся
переменной `duckdb_pair_dir` (см. `ansible/group_vars/all.yml`). Если
каталога или `SHA256SUMS` нет, плейбук останавливается до установки и
называет путь, которого не хватает.

### 2.5 Чего плейбук не делает

* Не мигрирует схему Magento и не читает её таблицы.
* Не трогает AWS, terraform и домашний стенд.
* Не настраивает firewall, DNS и TLS-сертификаты для Grafana.
* Не является production-установкой: пароли Grafana видны в `docker inspect`
  (см. §9).

## 3. Контракт переменных

Значения по умолчанию — в `ansible/inventories/magento/group_vars/all.yml` и
`ansible/group_vars/all.yml`. Любую переменную можно переопределить через
`-e имя=значение`.

| Переменная | По умолчанию | Значение |
|---|---|---|
| `oltp_host` | private_ip хоста OLTP | адрес OLTP для дампа и сборщика |
| `analytics_host` | private_ip аналитики | адрес аналитики для Grafana и CDC |
| `proxysql_host` | private_ip клиента | адрес клиента, где ProxySQL и Grafana (демо использует размещение `proxysql_placement: client`; для замеров размещения `source` и `dedicated` — [bench.md](bench.md) §7.5.3) |
| `demo_mode` | `proxied` | `direct` (порты 3306 напрямую) или `proxied` (через ProxySQL 6033) |
| `demo_deploy_stand` | `true` | ставить сам стенд; `false` — только дополнения |
| `demo_manage_oltp` | `true` | ставить MariaDB и фикстуру на OLTP |
| `demo_prepare_data` | `true` | готовить фикстуру и начальный снапшот CDC |
| `demo_bench_table_size` | `1000000` | строк в таблице фикстуры |
| `demo_bench_tables` | `8` | число таблиц фикстуры; то же число берут начальная загрузка CDC, сохранённый набор данных, нагрузка и снапшот (`bench_tables` отдельно задавать не нужно) |
| `demo_bench_threads` | `8` | потоки sysbench prepare |
| `demo_grafana_enabled` | `true` | ставить Grafana и сборщики |
| `demo_snapshot_enabled` | `true` | снимать демо-снапшот в конце |
| `grafana_http_port` | `3000` | порт Grafana |
| `snapshot_action` | `snapshot` | `snapshot`, `verify` или `restore` |
| `snapshot_root` | `/opt/snapshot` | каталог снапшотов |

Схема аналитики:

| Понятие | Значение |
|---|---|
| База с данными | `cdc_bench` (таблицы `sbtest1..8`, движок DuckDB) |
| База метрик дашборда | `cdc_demo`, таблица `metrics` |
| Scratch-база restore | `cdc_bench_restore` |
| Scratch-таблицы restore | `sbtest1_restore..sbtest8_restore` |

Пример инвентаря (заполнить адреса):

```yaml
all:
  vars:
    ansible_user: ubuntu
  children:
    oltp:
      hosts:
        magento-oltp:
          ansible_host: 203.0.113.10
          private_ip: 10.0.0.10
    analytics:
      hosts:
        magento-analytics:
          ansible_host: 203.0.113.11
          private_ip: 10.0.0.11
    client:
      hosts:
        magento-client:
          ansible_host: 203.0.113.12
          private_ip: 10.0.0.12
```

Адреса в примере — тестовые из диапазона документации; в реальном инвентаре
должны стоять ваши. Готовый пример с плейсхолдерами — в
`ansible/inventories/magento/hosts.yml`.

## 4. Пользователи и права

Пароли приходят из `ansible/secrets.yml` (или вопросов плейбука) и в
репозитории не хранятся. Пользователи создаются ролями `mariadb` и `grafana`.

| Пользователь | Где создан | Права | Зачем | Пароль |
|---|---|---|---|---|
| `bench` | OLTP | `cdc_bench.*`: ALL; глобально SELECT, RELOAD, LOCK TABLES, REPLICATION CLIENT, BINLOG MONITOR | фикстура и `mariadb-dump` | `bench_password` |
| `duckdb_cdc` | OLTP, host = адрес аналитики | REPLICATION SLAVE | чтение binlog плагином | `cdc_password` |
| `app` | OLTP и аналитика | `cdc_bench.*`: ALL | приложение через ProxySQL | `bench_password` |
| `monitor` | OLTP и аналитика | USAGE, REPLICATION CLIENT | мониторинг ProxySQL | `monitor_password` |
| `grafana` | Аналитика | `cdc_demo.*`: SELECT | datasource Grafana, только чтение | `demo_password` |
| `cdc_demo_writer` | Клиент | `cdc_demo.*`: SELECT, INSERT, DELETE | сборщик метрик | `demo_password` |

`root` MariaDB используется только локально через unix-сокет и только во время
установки и снапшота. ProxySQL admin (`admin`) слушает `127.0.0.1:6032` и
наружу не открывается; сборщик ходит в него локально и делает только
`SELECT` по таблицам статистики.

## 5. Что делает плейбук

`ansible-playbook -i inventories/magento/hosts.yml playbooks/demo.yml -e @ansible/secrets.yml`

1. Спрашивает пароли (или берёт их из `ansible/secrets.yml`): `bench_password`,
   `cdc_password`, `monitor_password`, `proxy_admin_password`, `demo_password`,
   `grafana_admin_password`.
2. Ставит базовые пакеты, TLS-материал и sysctl на аналитику и клиент (и на
   OLTP, если `demo_manage_oltp=true`).
3. Ставит MariaDB 13.2.1 на OLTP и создаёт базу `cdc_bench`.
4. Ставит MariaDB, движок DuckDB и `duckdb_cdc.so` на аналитику.
5. Готовит фикстуру sysbench на клиенте и загружает её в OLTP.
6. Создаёт DuckDB-таблицы на аналитике, переливает фикстуру и включает CDC
   с устойчивой позиции binlog.
7. Ставит ProxySQL на клиент и проверяет, что отчётный запрос уходит в
   hostgroup 30 (в режиме `proxied`).
8. Создаёт `cdc_demo.metrics` на аналитике и ставит оба сборщика метрик
   (systemd-таймер раз в 5 секунд).
9. Ставит Grafana в Docker на клиент, провижинит datasource на аналитику и
   два дашборда: инженерный `cdc-demo` и демо `cdc-demo-story`.
10. Снимает демо-снапшот в `/opt/snapshot/<label>` и проверяет свежесть
    метрик.

Повторный запуск идемпотентен: пакеты, пользователи, конфиги, контейнер и
таймеры не пересоздаются без изменений. Снапшот — исключение: каждый запуск
даёт новый каталог с новой меткой, это ожидаемо.

Теги: `common`, `mariadb`, `engine`, `cdc`, `bench`, `proxysql`, `grafana`,
`snapshot`, `demo_verify`. Например, только дашборд:

```bash
ansible-playbook -i inventories/magento/hosts.yml playbooks/demo.yml \
  --tags grafana -e @ansible/secrets.yml
```

## 6. Как проверить успех (три команды)

С control-хоста, после успешного прогона:

```bash
# 1. Grafana отвечает
curl -fsS http://CLIENT:3000/api/health
# ожидаем: {"database":"ok","version":"13.3.3",...}

# 2. Сборщик пишет свежие метрики (на хосте аналитики)
sudo mariadb -N -B -e "SELECT cdc_state, pending_records, applied_rate \
  FROM cdc_demo.metrics WHERE cdc_state IS NOT NULL \
  ORDER BY sample_ts DESC LIMIT 1"
# ожидаем: RUNNING, небольшую очередь и ненулевой applied_rate во время нагрузки
# TPS OLTP лежит в строках captured_by=client:
sudo mariadb -N -B -e "SELECT oltp_tps, proxy_questions_rate \
  FROM cdc_demo.metrics WHERE oltp_tps IS NOT NULL \
  ORDER BY sample_ts DESC LIMIT 1"

# 3. Снапшот снят и цел (на хосте аналитики)
sudo jq -r '.tables | to_entries[] | "\(.key) rows=\(.value.parquet_rows)"' \
  /opt/snapshot/demo-*/manifest.json
# ожидаем: восемь строк sbtest1..8 с ненулевым числом строк
```

`CLIENT` — адрес клиентского хоста из инвентаря. Если первая команда не
отвечает, смотрите `docker logs cdc-demo-grafana` на клиенте. Если вторая возвращает пусто, проверьте
`systemctl status cdc-demo-metrics.timer` на клиенте и аналитике.

## 7. Как снять дашборд

Открыть:

```
http://CLIENT:3000/d/cdc-demo
```

Логин — `admin`, пароль — `grafana_admin_password` из `ansible/secrets.yml`.
Дашборд обновляется каждые 5 секунд и показывает окно последних 15 минут.

Снять картинку:

* в браузере — обычный скриншот или полноэкранный режим `d/cdc-demo?kiosk`;
* штатно в Grafana — `Share` -> `Snapshot` (публичная ссылка на снимок) или
  `Share` -> `Export` -> `Export as JSON`;
* из командной строки — `curl -u admin:PASSWORD`
  `http://CLIENT:3000/api/dashboards/uid/cdc-demo`, это JSON для отчёта.

Чтобы дашборд не был плоским, во время показа запустите живую нагрузку:

```bash
ansible-playbook -i inventories/magento/hosts.yml playbooks/bench.yml \
  -e @ansible/secrets.yml -e bench_action=live \
  -e bench_rate=5000 -e bench_seconds=300 -e bench_run_label=demo
```

Остановить и поднять обратно:

```bash
docker stop cdc-demo-grafana                     # на клиенте
systemctl stop cdc-demo-metrics.timer            # на клиенте и аналитике
systemctl start cdc-demo-metrics.timer           # обратно
docker start cdc-demo-grafana
```

## 8. Снапшот и restore

Снапшот лежит на аналитике в `/opt/snapshot/<label>/`: Parquet-файлы таблиц,
`SHOW CREATE TABLE` для каждой, SQL-дамп OLTP и `manifest.json` с версиями,
размерами и sha256. Подробности — `ansible/roles/snapshot/README.md`.

```bash
# проверить существующий снапшот
ansible-playbook -i inventories/magento/hosts.yml playbooks/demo.yml \
  --tags snapshot -e snapshot_action=verify -e snapshot_label=demo-20261214T013000

# восстановить в scratch-имена
ansible-playbook -i inventories/magento/hosts.yml playbooks/demo.yml \
  --tags snapshot -e snapshot_action=restore -e snapshot_label=demo-20261214T013000 \
  -e snapshot_restore_confirm=true
```

Restore никогда не пишет в `cdc_bench`: дамп идёт в `cdc_bench_restore`, Parquet
— в таблицы `sbtest1_restore..sbtest8_restore` на аналитике. Дамп, содержащий
`USE`/`CREATE DATABASE`/`DROP DATABASE`, отклоняется.

## 9. Ограничения и компромиссы

* Пароль администратора Grafana передаётся контейнеру через переменную
  окружения, поэтому виден в `docker inspect`. Для демо-стенда это принято;
  на общем хосте нужен другой способ (Docker secrets, внешний IdP).
* `demo_mode=direct` не ставит ProxySQL: панели `ProxySQL` остаются пустыми,
  остальные метрики работают.
* Модуль CDC ходит к OLTP-серверу по TLS и проверяет его сертификат. Если
  OLTP-хост настраивал этот плейбук, сертификаты он делает сам. При
  `demo_manage_oltp=false` плейбук берёт CA с OLTP-хоста из
  `/etc/mysql/tls/ca.pem`; если ваш `ssl_ca` лежит в другом месте, задайте
  путь в `cdc_plugin_source_ca_path`. Сертификат сервера должен быть выдан на
  имя `cdc-src` (`cdc_source_hostname`): плейбук прописывает это имя
  в `/etc/hosts` аналитики на адрес OLTP-хоста.
* При `demo_manage_oltp=false` плейбук только пишет настройки CDC и не
  включает его: таблицы DuckDB, начальную загрузку и позицию binlog
  (`cdc_plugin_source_file`, `cdc_plugin_source_position`) готовите вы, затем
  CDC включается на аналитике командой `SET GLOBAL duckdb_cdc_enabled=ON`.
* Снапшот потаблично консистентен (один `SELECT` на таблицу), а не
  кластерно: при живом потоке поздние таблицы содержат более новые строки.
  Позиции `Duckdb_cdc_applied` до и после выгрузки записаны в манифест.
* Parquet-выгрузка требует `duckdb_allow_run_in_duckdb=ON` (роль
  `duckdb_engine` включает по умолчанию) и `SUPER`; сборщик и снапшот
  работают от root через локальный сокет.
* Версии зафиксированы: MariaDB 13.2.1, Grafana 13.3.3, ProxySQL 3.0.13.
  Другие версии не проверялись.
* `demo_manage_oltp=true` ставит MariaDB 13.2.1 на OLTP-хост. Это вариант
  «стенд с нуля»; для существующей базы Магенты используйте
  `demo_manage_oltp=false` и подготовьте `cdc_bench` с фикстурой отдельно.
  В этом режиме дамп OLTP тоже не снимется: задайте свои
  `snapshot_oltp_user`/`snapshot_oltp_password` или
  `-e snapshot_oltp_enabled=false`.
* В этом окружении плейбук не запускался на AWS и на домашнем стенде:
  проверены только `--syntax-check`, `ansible-lint` (production) и
  статические проверки репозитория.

## 10. Чеклист перед запуском

1. Инвентарь заполнен, `ansible -i inventories/magento/hosts.yml all -m ping`
   отвечает на всех трёх хостах.
2. Порты из §2.3 открыты, с аналитики доступен 3306 OLTP.
3. `ansible/secrets.yml` содержит шесть паролей (или плейбук спросит их).
4. На клиенте нет занятого порта 3000 и не стоит чужой Grafana.
5. `ansible-playbook ... --syntax-check` проходит.
6. Прогон, затем три команды из §6.

## 11. Что прислать, если что-то не поднялось

* вывод `ansible-playbook ... -vv` вокруг упавшей задачи;
* `ansible --version` и версии коллекций;
* `docker logs cdc-demo-grafana` (клиент) и
  `journalctl -u cdc-demo-metrics -n 100` (клиент и аналитика);
* `sudo cat /opt/snapshot/*/manifest.json` (аналитика);
* `SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%'` на аналитике.
