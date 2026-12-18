# grafana

Демонстрационный UI стенда: Grafana в Docker, provisioned datasource на
аналитическую MariaDB и provisioned дашборд с метриками CDC. Роль же ставит
два сборщика метрик, потому что читать нужно с двух хостов:

| Хост | Что делает роль |
|---|---|
| analytics | создаёт `cdc_demo.metrics` и ставит таймер, снимающий `Duckdb_cdc_*`, память DuckDB и RSS `mariadbd` |
| client | ставит Grafana в Docker и второй таймер: TPS OLTP с источника и статистику ProxySQL из локального admin-интерфейса |

Дашборд читает только одну таблицу через datasource, поэтому для картинки
достаточно одной схемы; ProxySQL admin наружу не открывается.

## Переменные

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `grafana_ui_enabled` | `false` | ставить Grafana на этом хосте |
| `grafana_sampler_scope` | `""` | `analytics` или `client`; пусто — ничего не ставить |
| `demo_mode` | `proxied` | `direct` или `proxied`; в `direct` панели прокси пустые |
| `demo_oltp_host` / `demo_analytics_host` / `demo_proxysql_host` | из инвентаря | контрактные адреса (см. `docs/demo-contract.md`) |
| `demo_password` | `""` | пароль аккаунтов `grafana` и `cdc_demo_writer` (из `playbooks/_demo_secrets.yml`) |
| `grafana_admin_password` | `""` | пароль администратора Grafana; действует только при создании volume (см. «Ограничения») |
| `grafana_reference_table_size` | `10000000` | строк в таблице, на которой снят эталон InnoDB (`grafana_report_reference`) |
| `grafana_stand_table_size` | `demo_bench_table_size` или `1000000` | строк в таблице на этом стенде |
| `grafana_version` | `13.3.3` | тег образа `grafana/grafana` |
| `grafana_http_port` | `3000` | порт UI |
| `grafana_image` | `grafana/grafana:<version>` | образ |
| `grafana_container_name` | `cdc-demo-grafana` | имя контейнера |
| `grafana_volume_name` | `cdc_demo_grafana_data` | volume с базой Grafana |
| `grafana_metrics_database` / `grafana_metrics_table` | `cdc_demo` / `metrics` | схема метрик |
| `grafana_metrics_interval` | `5` | период таймера, с |
| `grafana_metrics_retention_hours` | `168` | сколько хранить сэмплы |
| `grafana_metrics_socket` | `mariadb_socket` | сокет локальной MariaDB для аналитики |
| `grafana_db_user` / `grafana_writer_user` | `grafana` / `cdc_demo_writer` | аккаунты в `cdc_demo` |
| `grafana_pull_image` | `missing` | `pull` для `community.docker.docker_container` |
| `grafana_install_docker` | `true` | ставить `docker.io` и `python3-docker` |
| `grafana_container_uid` | `472` | UID пользователя grafana в образе; им владеют provisioning-файлы |
| `grafana_verify` | `true` | проверять health, datasource и дашборд через API |

Пароли не хранятся в роли: `playbooks/_demo_secrets.yml` спрашивает
`demo_password` и `grafana_admin_password` (или они приходят из
`-e @ansible/secrets.yml`).

## Что появляется на хостах

client:

```
/etc/cdc-demo/oltp.cnf              # 0600, аккаунт bench на источнике
/etc/cdc-demo/proxysql-admin.cnf    # 0600, admin на 127.0.0.1:6032
/etc/cdc-demo/writer.cnf            # 0600, cdc_demo_writer на аналитике
/usr/local/sbin/cdc-demo-metrics    # сборщик, python3
/etc/systemd/system/cdc-demo-metrics.{service,timer}
/var/lib/cdc-demo/grafana/provisioning/datasources/cdc-analytics.yml
/var/lib/cdc-demo/grafana/provisioning/dashboards/cdc-demo.yml
/var/lib/cdc-demo/grafana/dashboards/cdc-demo.json
контейнер cdc-demo-grafana, volume cdc_demo_grafana_data
```

analytics:

```
база cdc_demo, таблица metrics (InnoDB)
аккаунты grafana (SELECT) и cdc_demo_writer (SELECT, INSERT, DELETE) в cdc_demo
/usr/local/sbin/cdc-demo-metrics и тот же systemd-таймер
```

Provisioning-файлы принадлежат UID 472 (пользователь grafana в образе) и
имеют режим `0600`: контейнер их читает, остальные пользователи хоста — нет.
Пароль datasource виден только в этом файле и в `docker inspect` контейнера
(переменная `GF_SECURITY_ADMIN_PASSWORD`). Для демо-стенда это принято; на
общем хосте Grafana надо ставить иначе.

## Проверка

```
curl -fsS http://127.0.0.1:3000/api/health
systemctl list-timers cdc-demo-metrics.timer
mariadb --defaults-file=/etc/cdc-demo/writer.cnf -N -B \
  -e 'SELECT cdc_state, pending_records, applied_rate FROM cdc_demo.metrics WHERE cdc_state IS NOT NULL ORDER BY sample_ts DESC LIMIT 1'
```

Роль сама проверяет health, `/api/datasources/uid/cdc-analytics/health` и
наличие дашборда в `/api/search`. Дашборд открывается по адресу
`http://<client>:3000/d/cdc-demo`.

## Ограничения

* Ускорение на дашборде `cdc-demo-story` — это фиксированная медиана InnoDB
  (без пишущей нагрузки, таблицы по `grafana_reference_table_size` строк)
  делённая на живое среднее DuckDB под нагрузкой. Колонки и описания так и
  подписаны. Когда `grafana_stand_table_size` не равен размеру эталона,
  ускорение и эталон в заголовке не показываются: в колонке стоит `n/a` с
  размером эталона, в описании — оба размера.
* `grafana_admin_password` Grafana читает только при создании volume
  `grafana_volume_name`. Если пароль сменили позже, роль получает 401 и
  останавливается с объяснением и способами восстановления (старый пароль,
  `grafana cli admin reset-admin-password` в контейнере или удаление
  volume).
* Сборщик считает дельты и скорости только от сэмпла не старше 600 с; после
  более долгого перерыва первые значения (включая среднее время запросов
  ProxySQL и интервалы отчётов) остаются пустыми.
* Grafana 13 в официальном образе; тег фиксирован в `grafana_version`.
* Docker ставится из Ubuntu (`docker.io`); если на хосте уже Docker CE,
  поставьте `grafana_install_docker=false` (SDK `python3-docker` роль всё равно
  поставит).
* В `demo_mode=direct` сборщик не ходит в ProxySQL, и панели прокси остаются
  пустыми — это ожидаемо.
* `run_in_duckdb()` требует `duckdb_allow_run_in_duckdb=ON` (роль
  `duckdb_engine` ставит его по умолчанию) и `SUPER`; сборщик работает от
  root через локальный сокет. Если функция запрещена, память DuckDB
  остаётся `NULL`, остальные метрики снимаются.
