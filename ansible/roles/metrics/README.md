# metrics

Постоянный сбор системных и БД-метрик на стендах AWS. Ставится вместе с
остальной раскладкой (`provision`), работает до `terraform destroy` и не
зависит от прогонов: окно прогона вырезается отметками `bench_run`.

## Что ставится

| Где | Что | Порт | Зачем |
|---|---|---|---|
| все узлы | `node_exporter` | 9100 | CPU по ядрам (user, system, iowait, steal), память, диски (util, await, IOPS), сеть, ФС, PSI, смещение часов |
| все узлы | `process-exporter` | 9256 | RSS и CPU процессов `mariadbd`, `proxysql`, `sysbench` (группы по имени, без потоков) |
| source, replica | `mysqld_exporter` | 9104 | `SHOW GLOBAL STATUS` целиком, включая `Duckdb_cdc_*` (все числовые), InnoDB metrics, размер binlog |
| узел с ProxySQL | встроенный Prometheus-endpoint | 6070 | включается через admin (`admin-restapi_enabled`), отдельный exporter не нужен |
| replica | textfile-коллектор | через 9100 | размеры `__duckdb.db`, WAL и каталога spool CDC |
| все узлы | `sadc` с шагом 1 с и `pidstat` | локальные файлы | независимая от сборщика копия: `/var/log/cdc-metrics/sar/saYYYYMMDD`, `/var/log/cdc-metrics/proc/pidstatYYYYMMDD.txt` |
| client или первый хост группы `metrics` | VictoriaMetrics single-node | 8428 (только 127.0.0.1) | скрейп раз в 1 с, хранение 8 суток |

Версии и sha256 для amd64 и arm64 закреплены в `defaults/main.yml`
(node_exporter 1.13.1, process-exporter 0.8.7, mysqld_exporter 0.21.0,
VictoriaMetrics 1.158.0). `get_url` проверяет сумму, архитектура берётся из
`ansible_architecture`.

Выбор инструментов: VictoriaMetrics вместо Prometheus, потому что один
бинарник сам скрейпит с шагом 1 с и сжимает ряды примерно до байта на точку;
отдельный `vmagent` и Grafana не нужны. ProxySQL отдаёт метрики сам, поэтому
`proxysql_exporter` не ставится. Grafana-дашборд не делался: роль `grafana`
привязана к своему сэмплеру.

## Интерфейс

```bash
bench/aws/metrics.sh SHAPE WORKSPACE install
bench/aws/metrics.sh SHAPE WORKSPACE check
bench/aws/metrics.sh SHAPE WORKSPACE mark r1 start
bench/aws/metrics.sh SHAPE WORKSPACE mark r1 end
bench/aws/metrics.sh SHAPE WORKSPACE export
bench/aws/metrics.sh SHAPE WORKSPACE report r1
```

Инвентарь: `ansible/inventories/aws/SHAPE-WORKSPACE.yml` или путь в
`CDC_BENCH_INVENTORY`. Тот же результат даёт
`ansible-playbook -i <inventory> ansible/playbooks/metrics.yml --tags install|check|export|report`
(`export` и `report` в прогон без тегов не входят; для `report` нужен
`-e metrics_label=r1`).

* `install`: идемпотентен, повторный запуск ничего не меняет и перезапускает
  юниты только при изменении файлов.
* `check`: на каждом узле все юниты `cdc-*` активны и файл sar растёт за 3 с;
  на сервере каждая цель `up=1` и последняя точка не старше 5 с, смещение
  часов узлов не больше 0,25 с, на диске VictoriaMetrics свободно не меньше
  10 %, лимиты серий не срабатывали. Любое нарушение даёт ненулевой код.
* `mark LABEL start|end`: пишет строку в `/var/lib/cdc-metrics/marks.log` на
  сервере и ряд `bench_run{label="LABEL"}` (1 в начале, 0 в конце) с
  временем сервера. Окно считается по последней паре start/end метки, `end`
  без открытого `start` отклоняется.
* `export`: сервер отрезает кусок `export/native` с момента предыдущего
  экспорта (`vm-<from>-<to>.native.gz`), все узлы отдают файлы sar и pidstat.
  Всё складывается в `local/artifacts/aws/<cluster>/metrics/{vm,nodes}`.
  Повтор безопасен: новые данные идут новым куском, уже скачанные файлы не
  перекачиваются. Если VictoriaMetrics недоступна, печатается предупреждение,
  а sar, pidstat, отметки и прежние куски всё равно скачиваются.
* `report LABEL`: p50, p95, p99, max за окно по 1-секундным точкам
  (nearest-rank, точные значения, не оценки из гистограмм) для CPU busy,
  busiest core, iowait, steal, util и await дисков, IOPS, MB/s, сети, RSS и
  CPU процессов, `Threads_running`, скорости и бэклога `Duckdb_cdc_*`, размеров
  DuckDB и spool. Файлы `local/artifacts/aws/<cluster>/metrics/reports/LABEL.{md,csv}`.
  Роль `collect` вызывает то же самое после каждого прогона `bench.yml`.

Чтение резервных данных: `sar -u -P ALL -f nodes/rep/sar/sa20261215`,
`sar -d -p -f ...`, `sar -n DEV -f ...`. Загрузка куска в любую
VictoriaMetrics: `zcat vm-*.native.gz | curl --data-binary @- localhost:8428/api/v1/import/native`.

## Что может пойти не так и как это закрыто

| Риск | Что делает роль |
|---|---|
| Сборщик упал или завис | Юниты с `Restart=always`, `RestartSec=1`, без лимита перезапусков. `check` видит `up=0` и устаревшие точки. Параллельно пишутся sar и pidstat, `export` работает и без VictoriaMetrics |
| Скрейп дольше 1 с | `scrape_timeout=1s`, пропуск виден как `up=0` или рост возраста точки. Тяжёлые коллекторы mysqld_exporter (`global_variables`, `slave_status`, `innodb_cmp*`, `query_response_time`) выключены |
| VictoriaMetrics показывает точки с задержкой | Флаги `-search.latencyOffset=0s` и `-inmemoryDataFlushInterval=1s`; без них возраст последней точки был 4 с и больше, теперь 1 до 3 с |
| Расхождение часов узлов | Все точки получают время сервера в момент скрейпа, отметки тоже, поэтому окна согласованы. Расхождение влияет только на файлы sar. `check` сравнивает `node_time_seconds` с временем скрейпа и падает при отклонении больше 0,25 с. На AWS нужен chrony с Amazon Time Sync |
| Диск заполнился | `install` отказывается стартовать при менее 8 ГиБ свободных; VictoriaMetrics с `-storage.minFreeDiskSpaceBytes=2GiB` переходит в режим только чтения вместо порчи данных; `check` падает при менее 10 % свободных. Оценка: около 1,3 МБ в минуту на 3 узла по 16 ядер (6,7 тыс. рядов), то есть до 0,6 ГБ за 8 ч; sar и pidstat около 0,45 МБ в минуту на узел. Растёт с числом ядер (ряды CPU по ядрам) |
| Не тот бинарник (arm64 и amd64) | Архитектура из `ansible_architecture`, отдельные URL и sha256, при расхождении суммы загрузка падает до установки |
| Порты и security group | Экспортёры слушают только `private_ip` узла (в докере адрес по умолчанию), VictoriaMetrics только `127.0.0.1`, доступ к ней идёт по ssh. Нужны порты 9100, 9256, 9104 и 6070 с сервера метрик на узлы; сейчас security group разрешает весь трафик внутри кластера. Порт 6070 ProxySQL слушает на всех интерфейсах, закрывается группой безопасности |
| Кардинальность | `node_exporter` с `--collector.disable-defaults` и белым списком; диски только `nvme*`, `xvd*`, `sd*`, `vd*`, `md*`; сеть без `lo`, docker и veth; `process-exporter -threads=false` и три группы процессов; лимиты `-storage.maxHourlySeries=400000`, `-storage.maxDailySeries=800000`, срабатывание ловит `check` |
| Аккаунт БД для экспортёра | `mysqld_exporter` ходит по сокету без пароля (`IDENTIFIED VIA unix_socket`, одноимённый пользователь ОС), создание с `sql_log_bin=0`, чтобы ничего не попало в binlog источника |
| Потеря отметок | Отметка сначала пишется в файл с `fsync`, потом в VictoriaMetrics; отчёт читает файл. Ошибка записи ряда печатается предупреждением, отметка не теряется |
| Окно без `end` | Отчёт строится до текущего момента и помечает это в заголовке |
| ProxySQL перезапущен с чистой конфигурацией | Эндпоинт 6070 пропадает, `check` показывает `proxysql up=0`; повторный `install` включает его снова (значение сохраняется в `SAVE ADMIN VARIABLES TO DISK`) |
| Узел остановили и запустили (меняется IP) | Нужен повторный `install`: пересоздаются адреса экспортёров и конфигурация скрейпа |
| Последняя запись sar обрывается при копировании | Файл копируется при записи; `sar` читает всё до обрыва |
| Смена суток | Файлы по суткам UTC (`saYYYYMMDD`), потому что `sar` хранит только время суток |

## Накладные расходы

Измерено в контейнерах systemd (`CPUUsageNSec` юнитов за 60 с в покое,
хост на 16 потоков), при 6,7 тыс. рядов:

| Узел | Итого CPU | Из них |
|---|---|---|
| replica (mysqld_exporter, textfile) | 2,7 % одного ядра | node_exporter 0,5 %, process-exporter 0,75 %, mysqld_exporter 0,77 %, textfile 0,41 %, sadc 0,12 %, pidstat 0,10 % |
| client (VictoriaMetrics) | 3,0 % одного ядра | VictoriaMetrics 1,44 % и 225 МиБ RSS, node_exporter 0,52 %, process-exporter 0,86 %, sadc 0,12 % |

Память до 10 МиБ на экспортёр. На реальных узлах с большим числом ядер и
под нагрузкой цифры выше (больше рядов CPU, `/proc` сканируется чаще);
замер на AWS нужно повторить: разность `systemctl show cdc-<unit>.service -p CPUUsageNSec`
за 60 с, делённая на 60 с, по всем юнитам `cdc-*`.

## Переменные

Все в `defaults/main.yml`: версии и суммы, порты, `metrics_scrape_interval`
(1s), `metrics_retention` (8d), `metrics_fresh_seconds` (5),
`metrics_max_clock_offset_seconds`, `metrics_server_host` (первый хост группы
`metrics`, иначе первый `client`), `metrics_tracked_processes`,
`metrics_duckdb_files`, `metrics_spool_directory`.

## Проверка роли

Три контейнера `ubuntu:24.04` с systemd (source и replica с MariaDB, client с
ProxySQL 3.0.13): `install` дважды (второй раз `changed=0`), `check`, окно с
нагрузкой (`mark`, отчёт с процентилями по CPU, диску, RSS и sysbench),
`export` дважды (второй кусок содержит только новое), `export` с остановленной
VictoriaMetrics, остановка `node_exporter` и `sadc` (проверка падает),
`kill -9` VictoriaMetrics (юнит поднимается сам).
Метрики `Duckdb_cdc_*` в контейнерах не проверялись, плагина там нет: их имена
получаются из `SHOW GLOBAL STATUS` как `mysql_global_status_duckdb_cdc_*`.
