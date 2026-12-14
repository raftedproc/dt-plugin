# bench: харнесс замеров CDC apply speed и ProxySQL

Каталог `bench/` содержит два набора замеров для уже поднятого
docker-стенда `local/` (MariaDB 13.2.1 + DuckDB + CDC) — CDC apply speed
(набор 1) и ProxySQL (набор 2) — и отдельный раннер аналитических запросов.
Третий набор, ветвление баз на CoW-снапшотах, лежит в `bench/branching/`,
описан в [branching/README.md](branching/README.md) и docker-стенда не
использует. Харнесс не разворачивает стенд и не включает CDC
сам: он проверяет готовность, гоняет сценарии, снимает метрики раз в секунду
и складывает сырые данные и сводку в `local/artifacts/bench/<label>/`.

Весь трафик идёт по compose-сети `cdc-bench-net` (ключ сети в compose —
`cdc-bench`): контроллер вызывает
`docker exec` в контейнерах `cdc-bench-source`, `cdc-bench-replica`,
`cdc-bench-client` и `cdc-bench-proxysql`. Это **дефолтные** имена проекта
`cdc-bench`; для стенда, поднятого с `local/up.sh --name X`, контейнеры
называются `X-source`…, и харнессу их передают переменными
`BENCH_SOURCE_CONTAINER`, `BENCH_REPLICA_CONTAINER`, `BENCH_CLIENT_CONTAINER`,
`BENCH_PROXYSQL_CONTAINER` (значения по умолчанию — `cdc-bench-*`). Наружу
порты не используются, IP-адреса в коде не зашиты, пароли читаются из
`local/.env`.

## Состав

```text
bench/
  run_cdc_apply.sh        набор 1: live / drain / paced replay
  run_proxysql.sh         набор 2: сценарии A-E
  run_queries.sh          отдельный раннер аналитических запросов
  summarize.py            агрегация: медиана, p50/p95/p99, разброс, CSV + markdown
  lib/common.sh           общие функции (docker, SQL, CDC, sysbench, артефакты)
  remote/                 python-хелперы, которые копируются в client-контейнер
    sample_metrics.py     сэмплер SHOW GLOBAL STATUS раз в секунду
    run_queries.py        раннер SQL-файлов с warmup и CSV
  tools/write_meta.py     meta.env -> meta.json
  tools/sql_digest.py     нормализация SQL под digest ProxySQL (литералы -> ?)
  queries/*.sql           8 аналитических запросов
  toggle_series.sh        серия baseline/ON по списку тогглов плагина
  paired_ab.py            парный A/B по тогглам: отношения, 95 % CI, p-value
  prerun_gate.sh          гейт перед серией (см. bench-methodology.md)
  analyze_stages.py       разбор стейдж-счётчиков из status-снимков
  branching/              отдельный набор: CoW-ветвление баз (см. branching/README.md)
  tests/smoke.sh          статические и функциональные проверки без нагрузки
  tests/make_fixture.py   детерминированный прогон для проверки summarize.py
```

## Требования к стенду

1. Стенд поднят: `local/up.sh` (или `./local/up.sh --no-build`).
2. Для набора 1 нужна пара `ha_duckdb.so` + `duckdb_cdc.so` и включённый CDC:
   плагин `DUCKDB_CDC` в статусе `ACTIVE`, `duckdb_cdc_enabled=1`.
   Пока CDC не включён, `--check` намеренно падает с подсказкой.
3. Для набора 1 и сценариев C/D на реплике должен быть снимок таблиц
   `sbtest1..N` с движком `DuckDB`. Без снимка харнесс остановится до
   запуска нагрузки.
4. Пользователи и пароли уже созданы стендом: `bench`, `app`, `monitor`;
   `proxy_admin` берётся из `local/.env`.
5. sysbench 1.0.20 и python3 с pymysql есть в контейнере `client`.

Харнесс не создаёт снимок CDC и не включает плагин: это остаётся за
Ansible-ролью `cdc_plugin`. Фикстуру на source можно создать
`--create-fixture` (sysbench prepare), если её ещё нет.

Частичную фикстуру (например, 3 таблицы из 8) `--create-fixture` не
достраивает: `sysbench prepare` в 1.0.20 не делает DROP и падает на первой
существующей таблице. Харнесс отказывается и просит `--force-fixture`,
который сначала удаляет таблицы через `sysbench cleanup`, затем создаёт их
заново. В `meta.json` пишутся и запрошенный `--table-size`
(`table_size_requested`), и фактический `SELECT COUNT(*)` по `sbtest1`
(`table_size_measured`), а также оценка общего числа строк.

Записанные числа ещё и сверяются с `--table-size` (допуск 5 %), потому что
sysbench генерирует `id` в диапазоне `1..--table-size`: на фикстуре меньше
запрошенной `UPDATE`/точечный `SELECT` не находят строк, работа и объём
binlog, который читает CDC, молча уменьшаются, а TPS выглядит нормально.
Если строк меньше запрошенного, прогон останавливается с подсказкой
`--table-size <фактическое>`; если больше — прогон помечается `partial`
(`fixture_consistent=0`), потому что нагрузка тогда — подмножество фикстуры.
`--check` печатает ту же сверку отдельной строкой.

## Быстрый старт

Все команды выполняются из корня репозитория; пути к артефактам
разрешаются абсолютно, `cd` не нужен.

### Проверка без нагрузки

```bash
bash bench/run_cdc_apply.sh --check
bash bench/run_proxysql.sh --scenario a --check
bash bench/run_proxysql.sh --scenario c --check
bash bench/run_cdc_apply.sh --scenario all --dry-run
bash bench/run_proxysql.sh --scenario all --dry-run
```

`--check` только читает состояние: контейнеры, фикстуру, плагин, настройки
CDC, бэкенды и правила ProxySQL. `--dry-run` не трогает стенд вообще:
печатает план и выходит.

### Одновременные прогоны, метки и коды возврата

Харнесс рассчитан на один прогон по стенду за раз: при старте он берёт
блокировку в `${TMPDIR:-/tmp}/cdc-bench-harness/locks/`. Имя лока — это не
`--context`, а фактический docker-endpoint (хост/сокет, к которому пойдёт
CLI; для контекста он берётся из `docker context inspect`) плюс имена
контейнеров (для стенда с `--name` — свои, см. `BENCH_*_CONTAINER` выше),
поэтому один и тот же демон, адресованный через `--context` и
через `DOCKER_HOST`, даёт один лок, а не два разных. В `owner`-файле рядом
лежат PID, host, время старта процесса, метка, команда и случайный токен
владения.

Второй запуск на том же стенде не трогает контейнеры (preflight тоже идёт
после лока) и завершается с кодом 75 с сообщением, кто держит блокировку.
Лок убитого процесса харнесс снимает сам: он сверяет PID с `ps`, время
старта процесса (защита от переиспользования PID) и считает владельцем
другого пользователя живым (`kill -0` для чужого процесса возвращает ту же
ошибку, что и для несуществующего). `--force` нужен только когда владелец
не проверяется (другой host или нечитаемый owner-файл). Живой прогон
`--force` не прерывает. Перехват делается атомарным `rename`, поэтому два
`--force` одновременно не могут оба стать владельцами.

`bench_lock_release` удаляет лок только если в owner-файле всё ещё этот PID
и этот токен. После `--force`-перехвата старый процесс больше не может снести
лок живого второго прогона, когда завершится сам.

Ограничение: лок лежит на контроллере, в его `$TMPDIR`. Два контроллера на
разных машинах друг друга не видят, поэтому один стенд должен вести один
контроллер (либо сериализуйте запуски вручную).

Повторное использование `--label` запрещено: каталог с прошлыми `run-*` не
дополняется, потому что старые события и прогоны исказили бы окна и медианы.
`--force-label` удаляет каталог метки и создаёт его заново.

Коды возврата одинаковы у всех трёх раннеров:

| код | `status` в meta.json | значение |
| --- | --- | --- |
| 0 | `ok` | все фазы отработали, все запросы успешны |
| 3 | `partial` | артефакты пригодны, но часть обещаний прогона не выполнена: ошибки запросов, не дождались пустого бэклога/догона, hold не заморозил apply, `summarize.py` упал |
| 1 | `failed` | прогон упал; числа неполные |
| 2 | — | ошибка аргументов |
| 75 | — | стенд занят другим прогоном |

В rollup (`summary.md` каталога метки) попадают только прогоны со
`status: ok`. Упавшие и частичные перечисляются отдельным списком с
причиной: у `partial`-прогона она берётся из `partial_reasons` в
`meta.json` (то, что харнесс напечатал как `partial run: ...`), поэтому
прогон не исчезает из сводки молча. В начале rollup стоит предупреждение,
что медианы считаны только по `ok`.

### Набор 1: CDC apply speed

```bash
# live: фиксированный темп записи, CDC применяет
bash bench/run_cdc_apply.sh --scenario live --rate 1000 --duration 120 --warmup 20 --runs 3

# drain: накопить бэклог при apply_hold=ON и разобрать его
bash bench/run_cdc_apply.sh --scenario drain --fill-seconds 120 --fill-rate 0 --runs 2

# paced replay: отпустить бэклог с заданным темпом
bash bench/run_cdc_apply.sh --scenario paced --fill-seconds 120 --pace 60000 --runs 2

# все три сценария подряд
bash bench/run_cdc_apply.sh --scenario all --label apply-speed-2026-01 --runs 1
```

### Набор 2: ProxySQL

```bash
# A: baseline, sysbench напрямую в source
bash bench/run_proxysql.sh --scenario a --duration 120 --runs 3

# B и C: sysbench через ProxySQL без правил и с правилом отчётов
bash bench/run_proxysql.sh --scenario b --scenario c --duration 120 --runs 2

# D: аналитические запросы в DuckDB напрямую и через ProxySQL
bash bench/run_proxysql.sh --scenario d --repeats 5

# E: те же запросы в обычную InnoDB MariaDB
bash bench/run_proxysql.sh --scenario e --repeats 5 --e-via-proxy

bash bench/run_proxysql.sh --scenario all --label proxysql-2026-01
```

### Отдельный раннер запросов

```bash
bash bench/run_queries.sh --target replica --repeats 5 --warmup 1
bash bench/run_queries.sh --target source --repeats 5 --warmup 1
bash bench/run_queries.sh --target proxysql --queries 01_group_by_bucket,03_order_by_k
```

## Методика

### Общие фазы прогона

Каждый прогон проходит четыре фазы:

1. **prepare**: проверка стенда, сброс `duckdb_cdc_apply_hold=OFF` и
   `duckdb_cdc_reader_max_tps=0`, ожидание пустого бэклога, снимок
   `SHOW GLOBAL STATUS` и `SHOW VARIABLES LIKE 'duckdb%'`.
2. **warmup**: короткий участок нагрузки, который не попадает в отчёт.
3. **measurement**: целевая нагрузка; сэмплер пишет `samples.csv` раз в
   секунду, а события фаз пишутся в `events.jsonl`.
4. **collect**: финальный снимок статусов, `summarize.py`, `summary.md`,
   `summary.csv`, `summary.json`.

Все временные границы окон берутся из `events.jsonl`; сэмплер и события
используют часы контейнера `client` (контроллер запрашивает время через
`docker exec`), поэтому расхождение часов контроллера и стенда не влияет
на окна. Допуск на краях окна: примерно один интервал сэмплирования.

### Набор 1: сценарии

**live.** sysbench пишет в source с `--rate` (tx/s), CDC применяет. Окно
`measure` начинается перед запуском sysbench и заканчивается сразу после
него. После остановки нагрузки харнесс ждёт пустой бэклог и фиксирует
`caught_up`; разница `load_end -> caught_up` — время догона. Метрики:
применённые tx/s, tx/s источника, лаг видимости, бэклог, время apply на
запись (CPU-счётчика плагин не отдаёт; есть wall-clock стадии).

**drain.** На реплике ставится `duckdb_cdc_apply_hold=ON`, поэтому приём
binlog идёт, а применение стоит. sysbench на source создаёт бэклог
(`--fill-rate 0` — на максимальной скорости). Затем hold снимается, и
харнесс ждёт, пока бэклог (`Duckdb_cdc_backlog_records`, в сборках без неё —
`Duckdb_cdc_pending_records`, см. таблицу метрик) и
`Duckdb_cdc_buffered_records` не станут нулевыми. Пустое значение любой из
этих переменных — ошибка, а не ноль.
Окно `drain` — от `release` до `cleared`; его длительность — это время
разбора бэклога, а `Duckdb_cdc_applied` за окно — разобранные транзакции.
Если apply всё же двигался во время заливки, прогон помечается
`hold_effective=0` и в сводке будет предупреждение.

**paced.** Отличается от drain тем, что `duckdb_cdc_reader_max_tps=<pace>`
ставится **до** заливки бэклога и действует всё время заливки; в `meta.json`
это видно как `pace_before_fill=1`. Иначе окно измерит обычный drain: при
`apply_hold=ON` читатель продолжает разбирать binlog, и к моменту release
бэклог уже лежит в спуле — именно поэтому `paced` в
`docs/measurements-local.md` §2 дал те же ~69k tx/s, что и drain. С текущим
порядком ограничитель работает с начала накопления, поэтому фактический
tx/s применения сравнивается с заданным темпом, а время разбора и лаг
показывают, успевает ли конвейер за темпом. Если бэклог не разобрался за
`--drain-timeout`, прогон завершается с `cleared=0`, а достигнутая скорость
всё равно попадает в отчёт.

В drain и paced отдельной warmup-фазы нет: её роль выполняет заливка
бэклога, которая не входит в окно `drain`. После заливки харнесс ждёт
стабилизации бэклога (`Duckdb_cdc_backlog_records` или
`Duckdb_cdc_pending_records`; `--settle-timeout`, по умолчанию 30 с), чтобы
`release` не обогнал чтение binlog.

### Метрики

Сэмплер снимает `SHOW GLOBAL STATUS` целиком и сохраняет все переменные,
имя которых начинается с `Duckdb_cdc`, плюс `Threads_running`,
`Threads_connected`, `Queries`, `Uptime`. Поэтому набор колонок в
`samples.csv` определяется фактическим API плагина, а не списком в коде;
`summarize.py` предупредит, если ожидаемой переменной нет.

| Метрика в отчёте | Источник | Как считается |
| --- | --- | --- |
| `applied_per_s` | `Duckdb_cdc_applied` | `delta(applied) / delta(t)` по окну; p50/p95/p99 — по секундным интервалам |
| `source_per_s` | `Duckdb_cdc_src_transactions`, иначе `Duckdb_cdc_received` | то же для прочитанных из binlog записей |
| `apply_lag_s` | `Duckdb_cdc_apply_lag_seconds` | значения gauge в окне: median/p50/p95/p99/max |
| `commit_age_s` | `Duckdb_cdc_applied_commit_timestamp` | `epoch - commit_timestamp` (секунды; мкс/мс приводятся к секундам) |
| `backlog_records` | `Duckdb_cdc_backlog_records`, иначе `Duckdb_cdc_pending_records` | gauge в окне; пустое значение — ошибка, не ноль |
| `buffered_records` | `Duckdb_cdc_buffered_records` | gauge в окне |
| `apply_us_per_tx` | `Duckdb_cdc_apply_us` | `delta(apply_us) / delta(applied)` |
| `apply_cpu_us_per_tx` | `Duckdb_cdc_apply_thread_cpu_us` | `delta(cpu_us) / delta(applied)`; если счётчика нет — см. `apply_stage_us_per_tx` |
| `apply_stage_us_per_tx` | `Duckdb_cdc_injection_us` + `Duckdb_cdc_flush_us` + `Duckdb_cdc_commit_us` | `delta(суммы стадий) / delta(applied)`, когда CPU-счётчика в сборке нет |
| `batches_per_s` | `Duckdb_cdc_batches` | `delta(batches) / delta(t)` |
| `batch_size` | `Duckdb_cdc_batch_records` | gauge: распределение размера последнего батча (mean/median/p95), а не «записей на батч по объёму» |
| `state` | `Duckdb_cdc_state` | множество значений в окне; `ERROR` показывается отдельно |

Дополнительно считаются длительности `catchup_s`, `drain_s`, `fill_s`,
`backlog_at_release`, флаг `cleared`, а для live — `sysbench` TPS/QPS и
латентности. Под транзакцию здесь понимается единица, в которой плагин
считает `Duckdb_cdc_applied`; харнесс не пересчитывает её в записи, чтобы
не смешивать семантику. Если в вашей сборке `applied` считает записи, это
видно по `batch_size` и `source_per_s`, и трактовку нужно указать в отчёте.

Имена переменных отличаются между сборками плагина: на стенде с 2.0.1-3
есть `Duckdb_cdc_backlog_records` и `Duckdb_cdc_src_transactions` (проверено
на живом стенде); в 2.0.1-2 бэклог называется `Duckdb_cdc_pending_records`,
парный счётчик источника — `Duckdb_cdc_received`. CPU-счётчик
`Duckdb_cdc_apply_thread_cpu_us` есть не во всех сборках: если его нет, а
wall-clock стадии `injection_us`/`flush_us`/`commit_us` есть, считается
`apply_stage_us_per_tx`. `summarize.py` выбирает имя **по данным**, а не по
заголовку: колонка может существовать и быть пустой (сборка отдаёт имя, но
не заполняет его), и тогда предпочтительное имя не должно заслонять
фолбэк. Пустая предпочтительная колонка уступает заполненной альтернативе,
а полностью пустая — пропускается с предупреждением; и то и другое видно в
`warnings` (`summary.md`, `summary.json`). Прогон из-за отсутствующей
необязательной метрики не падает. Если колонка есть, но в конкретном окне
значений не хватает, метрика тоже не исчезает молча — об этом пишется
предупреждение с именем окна.

### Набор 2: сценарии

| Сценарий | Что запускается | Куда идёт трафик |
| --- | --- | --- |
| A | sysbench `oltp_read_write` | client -> source:3306 напрямую |
| B | sysbench `oltp_read_write` | client -> proxysql:6033 -> hostgroup 10 (source), все правила выключены |
| C | sysbench + поток отчётных запросов | sysbench -> proxysql -> hostgroup 10; отчёты -> hostgroup 30 |
| D | 8 аналитических запросов | DuckDB: client -> replica:3306 напрямую и client -> proxysql -> hostgroup 30 |
| E | 8 аналитических запросов | InnoDB: client -> source:3306 напрямую (и опционально через ProxySQL) |

В B харнесс снимает снимок `runtime_mysql_query_rules`, выключает все
правила через `mysql_query_rules` + `LOAD ... TO RUNTIME`, после прогона
возвращает исходные `active` из снимка. В C дополнительно проверяется,
что пробный отчётный запрос и все отчёты сценария попали в hostgroup 30
(по `stats_mysql_query_digest`). В D на время прогона добавляется
временное правило `rule_id=90` с `match_pattern='^SELECT '` и
`destination_hostgroup=30`, чтобы все восемь запросов ушли в DuckDB;
после прогона правило удаляется, а исходные правила не меняются.

`rule_id=90` зарезервирован за харнессом. Если прогон убить `kill -9` в
середине D, правило останется активным, и следующий сценарий C начнёт
мерить гибридный маршрут (весь OLTP-поток, не попавший в правило 1, уйдёт в
hostgroup 30), хотя проверка маршрутизации смотрит только отчётные запросы.
Поэтому `--check` показывает активное правило 90 как FAIL, а preflight
прогона, которому нужен ProxySQL (после лока, до первой нагрузки), снимает
его и пишет в meta.json `proxy_rule90_leftover=1`. Сценарий C перед измерением
дополнительно отказывается стартовать, если правило 90 всё ещё активно.

Проверка маршрутизации сравнивает не сырой SQL с `digest_text`, а
канонические формы: ProxySQL заменяет литералы на `?` и убирает пробелы после
запятых, поэтому `tools/sql_digest.py` приводит и запрос из `queries/*.sql`,
и строку digest к одной форме (комментарии и пробелы удалены, литералы ->
`?`) и сравнивает их. Поиск `LIKE '% 100%'` по digest, который не мог совпасть
ни разу, больше не используется. Перед пробой статистика digest очищается
чтением `stats_mysql_query_digest_reset`: `DELETE` по этому view в ProxySQL
ничего не удаляет, и в проверку попадали строки прошлых прогонов.

Правило стенда (`rule_id=1`) матчит только часть запросов набора:
`01_group_by_bucket`, `03_order_by_k`, `06_group_by_k1000`,
`07_top_n_by_sum`. Поэтому сценарий C по умолчанию гоняет именно этот
поднабор (`--c-queries`), а D отправляет в DuckDB все восемь запросов через
временное правило. Так отчёт честно разделяет «что реально маршрутизирует
стенд» и «что умеет DuckDB».

Правило 1 матчит исходный текст запроса, поэтому `03_order_by_k.sql`
записан одной строкой и без пробела после запятой (`SELECT id,k FROM ...`):
перенос строки или пробел уводят запрос в hostgroup 10 (source), а не в
DuckDB-реплику.

Нагрузка в A/B/C идёт с `--rate 0` (максимум) по умолчанию; для сравнения
с фиксированным темпом задайте `--rate`. Sysbench запускается с
`--ignore-errors=1213,1020,1205,1062`, поэтому редкие deadlock'и не рвут
прогон, но видны в счётчике `ignored errors`.

### Аналитические запросы

Восемь запросов в `queries/` покрывают разные планы, которые должны
работать и на DuckDB-движке, и на InnoDB:

| Файл | Что проверяет | Матч правила ProxySQL |
| --- | --- | --- |
| `01_group_by_bucket.sql` | GROUP BY по `k % 100`, COUNT/SUM | да |
| `02_range_filter.sql` | диапазон по первичному ключу, агрегаты | нет |
| `03_order_by_k.sql` | лёгкая сортировка по `k` (индекс `k_1`) с LIMIT 20 | да, одной строкой |
| `04_join_small.sql` | join с 16-строчной derived-таблицей | нет |
| `05_aggregate_columns.sql` | фильтр + агрегаты по текстовым колонкам | нет |
| `06_group_by_k1000.sql` | 1000 групп, ORDER BY по агрегату | да |
| `07_top_n_by_sum.sql` | top-5 групп по SUM(id) | да |
| `08_scan_columns.sql` | полный скан таблицы с SUM/AVG по длинам | нет |

Запросы намеренно не используют CTE, оконные функции, hints и DDL: это
максимально переносимый между движками набор. Таблицы `sbtest1..7`
распределены по запросам, чтобы один проход не бил в одну и ту же таблицу.

Раннер внутри client-контейнера делает warmup-проход (по умолчанию 1),
затем `--repeats` измеряемых проходов, пишет каждое выполнение в
`queries-<target>.csv` (латентность, строки, статус, ошибка) и умеет
ограничивать общий бюджет `--duration` (мягко, по границе прохода).

### ProxySQL: изменения и восстановление

Все изменения правил делаются только в runtime-таблицах и не сохраняются
на диск (`SAVE ... TO DISK` не вызывается). Снимок исходных `active`
лежит в `<run>/proxy-rules-before.tsv`; `trap` на EXIT/INT/TERM
восстанавливает правила и удаляет временное правило 90 даже при ошибке.
Перед снятием снимка харнесс ничего не меняет. Если прервать процесс
`kill -9`, автоматическое восстановление не сработает: тогда вернуть
правила можно вручную из снимка или повторить `local/up.sh --no-build`
(он применяет `proxysql-apply.sql`).

Копия снимка пишется ещё и вне каталога метки — в
`local/artifacts/bench-state/proxy-rules/before-<ts>.tsv` (и
`before-latest.tsv`), потому что `--force-label` удаляет `<label>` вместе с
единственной копией исходного состояния правил. Путь к копии попадает в
`meta.json` (`proxy_rules_snapshot`), а факт восстановления — в
`proxy_rules_restored` (`1`/`0`); неудачное восстановление делает прогон
`partial`.

## Артефакты

Корень по умолчанию — `local/artifacts/bench/<label>/`; каталог
`local/artifacts/` уже исключён из git. Один сценарий с несколькими
прогонами:

```text
<label>/
  run-1/
    meta.env, meta.json      параметры прогона, версии, git commit/dirty,
                             sha256 файлов харнесса и queries/*.sql,
                             образы контейнеров, sha256 .so, железо/лимиты,
                             table_size_requested и table_size_measured
    events.jsonl             границы фаз (prepare, warmup, measure, release, cleared)
    samples.csv              метрики раз в секунду (широкая таблица)
    sampler.log              stderr сэмплера
    settings-replica.txt     duckdb% + innodb/binlog/sql_mode перед прогоном
    status-prepare.txt       SHOW GLOBAL STATUS перед прогоном
    status-end.txt           SHOW GLOBAL STATUS после прогона
    sysbench-warmup.txt      вывод warmup
    sysbench-measure.txt     вывод измерения (live и A/B/C в наборе 2)
    sysbench-fill.txt        вывод заливки бэклога (drain/paced)
    sysbench-intervals.csv   разобранные секундные строки sysbench
    queries-*.csv            по одному файлу на target в наборе 2 и в run_queries
    proxysql-digest-*.tsv    снимок stats_mysql_query_digest для маршрутизации
    summary.md, summary.csv, summary.json
  run-2/ ...
  summary.md, summary.csv, summary.json   сводка по прогонам (медиана и разброс)
```

Рядом с `local/artifacts/bench/` лежит `local/artifacts/bench-state/` —
состояние, которое должно переживать `--force-label`: сейчас там
`proxy-rules/before-<ts>.tsv` и `before-latest.tsv` (снимок правил ProxySQL
до изменений). Каталог метки `--force-label` удаляет, `bench-state` — нет.
Переопределяется переменной `BENCH_STATE_DIR`.

Если сценариев несколько (`--scenario all`), внутри `<label>/` появляются
подкаталоги `live/`, `drain/`, `paced/` (или `a/`...`e/`), каждый со своей
структурой `run-*`.
В корне такого `<label>/` лежит `summary.md` — индекс со ссылками на
сводки сценариев; отдельного объединённого rollup между разными
сценариями нет, потому что сравнивать live и drain по одной таблице
некорректно.

`summary.csv` — длинная таблица с колонками
`label,scenario,run,scope,window,metric,stat,value,unit`;
`window` — `measure`, `drain`, `fill`, `catchup`, `timing` или имя
target'а для запросов; `stat` — `mean`, `median`, `p50`, `p95`, `p99`,
`min`, `max`, `stdev`, `cv_pct`, `mad`, `n`. `summary.json` повторяет те же
агрегаты в структурированном виде и используется для машинной обработки.
`summary.md` — человекочитаемая сводка: окна, таблицы CDC, sysbench,
запросы, маршрутизация ProxySQL и предупреждения.

## Ограничения и трактовка

* Сэмплирование 1 Гц: пики короче секунды и точные края окна (±1 с) не
  различаются. Для тонких эффектов используйте `Duckdb_cdc_apply_us` и
  `Duckdb_cdc_batches`, они кумулятивные и не страдают от квантования.
* Сэмплер и события работают на часах client-контейнера. При
  `--context` на удалённом docker-хосте это по-прежнему согласовано, но
  часы контроллера для `run.log` могут отличаться; на окна это не влияет.
* Харнесс измеряет реплику и клиента, но не снимает CPU/IO хоста. Для
  длинных прогонов дополнительно используйте `ansible/roles/collect` или
  `local/status.sh`.
* `Duckdb_cdc_applied_commit_timestamp` может быть в секундах, мс или мкс;
  `summarize.py` приводит значения больше `1e12`/`1e15` к секундам и
  отмечает в предупреждениях окно, где возраст коммита получился
  отрицательным (часы плагина и сэмплера расходятся).
* sysbench с `--rate 0` создаёт максимальную нагрузку; на слабом стенде
  это может упереться в диск source, а не в CDC. Для сравнения сценариев
  фиксируйте `--rate` и `--threads`.
* Набор 2 не выключает `query_digest` и не очищает историю ProxySQL
  глобально: перед срезом читается `stats_mysql_query_digest_reset`, что
  возвращает и обнуляет накопленные digest'ы, чтобы маршрутная проверка
  относилась только к текущему прогону (`DELETE` по view ничего не удаляет).
* Правило 1 стенда матчит не все запросы набора; сценарий C гоняет только
  совпадающий поднабор, D использует временное правило. Это отражено в
  отчёте и не считается ошибкой.
* Пароли не печатаются и не передаются в argv: SQL-клиенты получают
  `MYSQL_PWD`, sysbench — `MYSQL_PWD` (libmysqlclient), python-хелперы —
  `BENCH_DB_PASSWORD` через `docker exec -e`.

## Проверки

```bash
bash bench/tests/smoke.sh
```

Проверки не трогают стенд и не создают нагрузку:

* `bash -n` для всех скриптов;
* разбор Python через `ast` (без записи `__pycache__`);
* `--help` и коды возврата 2 на неизвестные аргументы;
* `--dry-run` для всех раннеров и отказ на путь в `--label`;
* `summarize.py` на фикстурах: с именами 2.0.1-3, с именами 2.0.1-2
  (фолбэк `pending_records`/`received` и стадии вместо CPU), с пустой
  предпочтительной колонкой и с единственной пустой колонкой; проверяются
  1000 tx/s, 200 мкс/транзакция, TPS 999.5, исключение латентности ошибок и
  фильтр rollup по `status: ok`;
* фолбэки выбираются по данным: колонка есть, но пустая (предпочтительная
  уступает заполненной альтернативе; единственная пустая — пропускается с
  предупреждением), и `partial`-прогон остаётся в списке исключённых с
  причиной;
* `tools/sql_digest.py` на реальном digest-text ProxySQL (литералы -> `?`);
* блокировка: второй прогон получает 75, lock мёртвого процесса
  перехватывается, старый владелец после `--force` не сносит чужой лок,
  чужой процесс (`EPERM`) и переиспользованный PID не считаются мёртвыми,
  один демон через `--context` и `DOCKER_HOST` даёт одно имя лока; отказ
  повторного `--label` и работа `--force-label`;
* фолбэк метрик бэклога: пустое/отсутствующее значение — ошибка, не ноль;
* размер фикстуры: сверка с `--table-size` (меньше — отказ, больше —
  `partial`), состояние правила 90 (`active`/`inactive`/`absent`/`unknown`)
  и постоянный снимок правил вне каталога метки;
* гигиена: нет IPv4-литералов в коде и нет `--mysql-password=` в argv.

Дополнительно можно прогнать shellcheck, если он установлен:

```bash
shellcheck -S warning bench/*.sh bench/lib/*.sh bench/tests/*.sh
```

## Диагностика

| Симптом | Что проверить |
| --- | --- |
| `DUCKDB_CDC is not loaded` | `local/artifacts/duckdb_cdc.so`, `local/up.sh --no-build`, `SHOW PLUGINS` |
| `duckdb_cdc_enabled=0` | включить ролью `cdc_plugin` или `SET GLOBAL duckdb_cdc_enabled=ON` (`--enable-cdc`) |
| `replica: N DuckDB sbtest tables, need M` | снимок CDC ещё не создан; прогнать роль `cdc_plugin` |
| `duckdb_cdc_apply_hold is not exposed` | сборка плагина без hold; сценарии drain/paced недоступны |
| `another sysbench process is running` | в client-контейнере остался sysbench от прерванного прогона; дождаться или остановить |
| `report probe reached hostgroup 10` | правило 1 неактивно или не матчит исходный текст пробы; `local/check-routing.sh` |
| `the backlog did not clear` | темп применения ниже `--pace`/нагрузки; смотреть `apply_us_per_tx` и `batches_per_s` |
| `summarize.py: no meta.json` | указан каталог без `meta.json`; передайте `<label>` или `<label>/run-1` |
| `rule 90 (^SELECT -> hostgroup 30) is active` | остаток временного правила от убитого сценария D; preflight снимет его сам, вручную — `DELETE FROM mysql_query_rules WHERE rule_id=90; LOAD MYSQL QUERY RULES TO RUNTIME` |
| `source fixture has N rows ... --table-size M` | сверка размера фикстуры: передайте `--table-size N` или пересоздайте фикстуру `--force-fixture --table-size M` |
| `not releasing ...: it belongs to another run` | лок перехвачен `--force`; сообщение печатает старый прогон, лок второго не тронут |

## Что осталось

* `live`, `drain` и `paced` на локальном стенде уже прогнаны, числа — в
  `docs/measurements-local.md` §2. Осталось повторить `paced` с
  `reader_max_tps`, выставленным до заливки (см. выше), снять по 3–5 прогонов
  на сценарий и пересобрать числа на AWS.
* Имена `Duckdb_cdc_*` различаются между сборками плагина. Харнесс опирается
  на фактический `SHOW GLOBAL STATUS`: `Duckdb_cdc_backlog_records`
  (2.0.1-3) или `Duckdb_cdc_pending_records` (2.0.1-2),
  `Duckdb_cdc_src_transactions` или `Duckdb_cdc_received`; отсутствие
  необязательной переменной даёт предупреждение, а не падение. `--check`
  печатает, какое имя выбрано.
* Размер фикстуры сверяется с `--table-size` (допуск 5 %): меньше — отказ,
  больше — `partial` с `fixture_consistent=0`. Имена выбранных переменных
  (`cdc_backlog_var`, `cdc_source_var`) пишутся в `meta.json`, поэтому по
  артефакту видно, что именно мерили.
* Сравнение с AWS-прогонами требует одинаковых `duckdb_max_threads`,
  `vacuum_online` и размера фикстуры: харнесс пишет эти настройки в
  `settings-replica.txt` и `meta.json`, но не выравнивает их сам.
