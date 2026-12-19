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
| `proxysql_admin_password_previous` | пусто | пароль, который ProxySQL принимает сейчас, если `proxy_admin_password` сменили (см. ниже) |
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
| `proxysql_extra_users` | `[]` | дополнительные пользователи (`username`, `password`, `default_hostgroup`) |
| `proxysql_enable_report_rules` | `true` | включать правило отчётов |
| `proxysql_report_pattern` | regex | `match_pattern` правила 1 |
| `proxysql_force_apply` | `false` | применить SQL, даже если он уже применён |
| `proxysql_phase` | `full` | `install`: пакет, конфигурация и применение; `verify`: только проверки; `site.yml` ставит ProxySQL, пока идёт `prepare`, а маршрут проверяет после снимка |
| `proxysql_verify_report_rule` | `true` | проверять маршрут через digest |
| `proxysql_verify_query` | `SELECT id,k FROM sbtest3 ORDER BY k LIMIT 1` | отчётный запрос |
| `proxysql_verify_digest_like` | `SELECT id,k FROM sbtest3 ORDER BY k%` | `LIKE` по `digest_text` этого запроса |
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
   `LOAD … TO RUNTIME` и `SAVE … TO DISK`. Последними идут админские
   настройки: `admin-admin_credentials` и `admin-mysql_ifaces`
   (`127.0.0.1:<порт>`) с `SAVE ADMIN VARIABLES TO DISK` и
   `LOAD ADMIN VARIABLES TO RUNTIME`. `apply.sql.j2` — авторитетный
   путь, а не cnf.
3. `verify.yml` читает `runtime_global_variables` и сверяет
   `mysql-threads`, `mysql-max_connections`, `mysql-monitor_history` с
   переменными роли: «задача прошла» больше не единственное доказательство.

### Когда SQL применяется

Применённым считается не «файл отрендерен», а «ProxySQL всё принял». После
успешного применения роль записывает sha256 файла
`/var/lib/cdc-bench-proxysql-apply.sql` в
`/var/lib/cdc-bench-proxysql-apply.applied`. SQL применяется, когда отметки
нет или она не совпадает с текущим файлом, когда вход был по прежнему паролю
или задан `proxysql_force_apply=true`. Если применение оборвалось, отметка
остаётся старой и следующий запуск применяет файл заново. В сообщении об
ошибке есть только код и номер строки файла: полный текст ошибки может
содержать пароль.

### Смена админского пароля

`admin_credentials` из `/etc/proxysql.cnf` действует только при первом
старте; дальше пароль живёт в `proxysql.db`, и сменить его можно только
через админ-интерфейс, войдя по действующему паролю. Поэтому:

- роль сначала входит с `proxy_admin_password`. Если ProxySQL отвечает
  `Access denied`, play останавливается до любых изменений и объясняет, что
  произошло и как восстановиться;
- чтобы сменить пароль, один раз задайте в файле секретов
  `proxysql_admin_password_previous` (пароль, который ProxySQL принимает
  сейчас) рядом с новым `proxy_admin_password`. Роль войдёт по прежнему
  паролю, применит SQL с новым, проверит вход по новому и только тогда
  запишет отметку. После этого `proxysql_admin_password_previous` можно
  убрать;
- если прежний пароль утерян и в ProxySQL нет состояния, которое жалко:
  остановите сервис, удалите `proxysql.db` и запустите роль снова.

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
фактическим `digest_text` в сообщении. Запросы идут от имени `app` через
`/root/.cdc-bench-proxysql-app.cnf` (`0600`), пароль в командную строку не
попадает.

Значения по умолчанию — маршрутизация бенчмарка. Демо-стенды (AWS и
`inventories/magento`) берут свои настройки из одного файла
`vars/demo_proxysql.yml`: пользователь `report` с hostgroup 30, паттерн без
индексного запроса `ORDER BY k` и свой проверочный запрос. Файл подключают
плеи ProxySQL и демо-нагрузки в `playbooks/demo.yml` через `vars_files`.
