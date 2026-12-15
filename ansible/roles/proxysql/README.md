# proxysql

Устанавливает ProxySQL 3.0.13, настраивает бэкенды, пользователей `app` и
`monitor` и правило аналитических запросов на hostgroup 30 (DuckDB replica).

Роль самодостаточна: ставится на любой узел; решено, что отдельного репозитория под
ProxySQL нет. Узел выбирает `proxysql_placement` в `playbooks/site.yml`:

| `proxysql_placement` | Узел | Условие |
|---|---|---|
| `client` (по умолчанию) | клиент | как раньше, демо использует его |
| `source` | источник | ProxySQL делит машину с OLTP-нагрузкой |
| `dedicated` | узел `prx` (группа `proxy`) | `enable_proxy = true` в terraform |

Адрес для клиентов бенча — `proxysql_node_private_ip` (`bench_proxysql_host` на
клиенте). Клиент `mariadb` 15.2 требует TLS по умолчанию, а ProxySQL здесь
`have_ssl=false`, поэтому проверки роли и `admin.cnf` идут с `skip-ssl`.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `proxysql_version` | `3.0.13` | версия GitHub deb |
| `proxysql_deb_arch` | `arm64`/`amd64` | по `ansible_architecture` |
| `proxysql_deb_url` / `_deb_sha256` | GitHub release / пусто | откуда ставить и чем проверять |
| `proxysql_config_file` | `/etc/proxysql.cnf` | конфиг первого старта |
| `proxysql_datadir` | `/var/lib/proxysql` | `proxysql.db` и логи |
| `proxysql_admin_user` / `_admin_port` | `admin` / `6032` | админ-интерфейс |
| `proxysql_mysql_port` | `6033` | порт для приложений |
| `proxysql_threads` | `4` | `mysql-threads` (не динамическая, см. ниже) |
| `proxysql_max_connections` | `4000` | `mysql-max_connections` и лимит на бэкенд |
| `proxysql_monitor_history` | `600000` | `mysql-monitor_history` |
| `proxysql_have_ssl` | `false` | `mysql-have_ssl` |
| `proxysql_manage_service` | `true` | systemd или контейнер |
| `proxysql_service_name` / `_container_name` | `proxysql` / пусто | что перезапускать |
| `proxysql_config_owner` / `_config_group` | `root` / `proxysql` | права на cnf: `0640`, в файле пароль |
| `proxysql_source_host` / `_port` | source | hostgroup 10 |
| `proxysql_replica_host` / `_port` | replica | hostgroup 30 |
| `proxysql_source_hostgroup` / `_replica_hostgroup` | `10` / `30` | номера групп |
| `proxysql_monitor_user` / `_password` | `monitor` / `monitor_password` | мониторинг бэкендов |
| `proxysql_app_user` / `_password` | `app` / `bench_password` | пользователь приложения |
| `proxysql_enable_report_rules` | `true` | включать правило отчётов |
| `proxysql_report_pattern` | regex | `match_pattern` правила 1 |
| `proxysql_force_apply` | `false` | применить SQL даже без изменений |
| `proxysql_verify_report_rule` | `true` | проверять маршрут через digest |
| `proxysql_verify_query` | `SELECT id,k FROM sbtest3 ORDER BY k` | отчётный запрос |
| `proxysql_verify_wait_seconds` | `2` | пауза перед проверкой digest |

## Как конфигурация попадает в ProxySQL

`/etc/proxysql.cnf` ProxySQL читает **только при пустом datadir** (когда нет
`/var/lib/proxysql/proxysql.db`). На уже работающем стенде правка файла
ничего не меняет, поэтому роль делает три шага:

1. `configure.yml` рендерит `/etc/proxysql.cnf` (`0640 root:proxysql`: файл
   содержит админский пароль) и **запускает** сервис — первый старт видит
   свежий файл. `apply.yml` тоже здесь: он выполняется после
   `flush_handlers` и ждёт админский порт.
2. `apply.yml` рендерит `apply.sql.j2` и применяет его через
   админ-интерфейс: `mysql_servers`, `mysql_users`, правило запросов и
   `global_variables` (`mysql-monitor_*`, `mysql-have_ssl`,
   `mysql-max_connections`, `mysql-monitor_history`), затем
   `LOAD … TO RUNTIME` и `SAVE … TO DISK`. `apply.sql.j2` — авторитетный
   путь, а не cnf.
3. `verify.yml` читает `runtime_global_variables` и сверяет
   `mysql-threads`, `mysql-max_connections`, `mysql-monitor_history` с
   переменными роли: «задача прошла» больше не единственное доказательство.

`mysql-threads` не загружается в runtime (`LOAD MYSQL VARIABLES TO RUNTIME`
сбрасывает его), поэтому `apply.sql.j2` пишет его отдельной строкой, а
`apply.yml` читает фактическое значение и **перезапускает** ProxySQL (сервис
или контейнер) один раз, только если оно расходится с `proxysql_threads`.

## Правило маршрутизации

Правило 1 использует `match_pattern` — PCRE по **сырому тексту** запроса.
Поэтому паттерн записан без пробела после запятой (`id,k`): ровно так
приходит запрос. Нормализация (литералы → `?`, сжатые пробелы) действует
только у `match_digest` и у `digest_text` в `stats_mysql_query_digest`, по
которому роль проверяет маршрут. В шаблоне SQL обратные слэши удваиваются:
MariaDB в строковом литерале съедает `\s`.

После применения роль отправляет отчётный запрос через `:6033` и требует
строку в `stats_mysql_query_digest` с `hostgroup=30`; иначе play падает с
фактическим `digest_text` в сообщении.
