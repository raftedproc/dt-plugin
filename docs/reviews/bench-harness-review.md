# Ревью харнесса `bench/` (CDC apply + ProxySQL)

> **Статус на 2026-12-14.** Это снимок 2026-12-13. Закрыто: H1 (лок
> появился в `bench/lib/common.sh`: имя лока — по docker-endpoint и именам
> контейнеров, второй прогон получает код 75), Q1/Q3 (проба и
> `03_order_by_k.sql` без пробела после запятой), имена счётчиков
> (харнесс понимает оба набора — `backlog_records`/`src_transactions` и
> `pending_records`/`received`). Открыто то, что относится к данным: числа в
> `docs/measurements-local.md` §2 сняты до правок харнесса и переснимаются.
> Список внесённых правок — `docs/reviews/docs-fixes-applied.md`.

- Дата: 2026-12-13
- Объект: каталог `bench/` — 20 файлов, 4047 строк (`README.md`, три раннера, `lib/common.sh`,
  `summarize.py`, два python-хелпера, 8 SQL-файлов, smoke-тесты, `tools/write_meta.py`).
- Стенд: `local/` (docker compose `cdc-bench`: source, replica, client, proxysql; MariaDB 13.2.1,
  ProxySQL 3.0.13, CDC-плагин **не загружен**, снимка `sbtest1..8` на реплике нет).
- Режим: статический разбор кода + чтение живого стенда + несколько **read-only** проб
  (SELECT через ProxySQL и 2-секундный `oltp_point_select`). Код не правился; в стенде не менялось ничего,
  кроме строк, которые сами пробы дописали в `stats_mysql_query_digest`.
- **Дерево `bench/` редактировалось параллельно** другим агентом (mtime 23:39–00:00). Ревью
  относится к снимку от 00:03: `README.md 57f21164`, `lib/common.sh 6d7e9811`,
  `run_cdc_apply.sh 2c7099f6`, `run_proxysql.sh 6ca532c8`, `run_queries.sh 5b4a6368`,
  `summarize.py 7a2f6ee7` (правка в 00:00:38 — только единица измерения у `n`, +1 строка),
  `remote/*.py 7fd70025/159442bf`, `tests/*` — без изменений с 23:43.
  Номера строк относятся к этому снимку.

## Как проверялось

| Проверка | Команда / способ | Результат |
|---|---|---|
| Синтаксис bash | `bash -n` по всем `bench/**/*.sh` | чисто |
| Синтаксис python | `ast.parse` по всем `*.py` | чисто |
| Smoke-тесты | `bash bench/tests/smoke.sh` | `OK: bench harness smoke checks passed`, rc=0 |
| Режим `--check` | `bash bench/run_cdc_apply.sh --check` | 6 FAIL: плагин не загружен, снимка нет — сообщения по делу |
| Режим `--check` | `bash bench/run_proxysql.sh --scenario a --check` / `c --check` | a: 0 fail; c: 1 fail (нет снимка) |
| Живой прогон раннера запросов | `run_queries.sh --target replica --queries 04_join_small --repeats 2` | артефакты, CSV, summary — ок |
| Частичный провал | `run_queries.sh --queries 01_group_by_bucket,04_join_small` | rc=0, `status: ok` при 1 ошибке из 2 |
| Идемпотентность | повторный запуск с тем же `--label` | `events.jsonl` дописался (4 строки на 2 запуска) |
| Маршрутизация ProxySQL | пробы `SELECT id, k …` и `SELECT id,k …` через :6033 + `stats_mysql_query_digest` | решающий эксперимент, см. Q1/Q3 |
| Digest-нормализация | `SELECT hostgroup, digest_text FROM stats_mysql_query_digest` | литералы → `?`, пробелы после запятых убраны |
| Планы запросов | `EXPLAIN` всех 8 запросов на source | 03 — `Using index`, 20 строк; 02 — полный скан PK |
| DuckDB-совместимость | запросы 01/03/04/07 на живой `ENGINE=DuckDB` таблице реплики | все четыре выполняются |
| Парсер sysbench | реальный вывод sysbench 1.0.20 → `summarize.parse_sysbench` | интервалы и финальные строки разбираются |
| Имена метрик | `plugin.cc:1170-1235` (массив `status[]`), `grep` по репозиторию | 65 переменных; 3 из 12 используемых харнессом отсутствуют |
| Схема/фикстура | `information_schema.TABLES`, `ansible/roles/{bench,cdc_plugin}` | `cdc_bench`, `sbtest1..8` — совпадает |

**Сводка: 2 blocker, 13 major, 20 minor (35 замечаний).** Блокеры: M1 (метрика бэклога называется иначе → `live`
измеряет фиктивный догон, `drain/paced` не стартуют) и Q1 (сценарий C падает на пробе перед
нагрузкой). За ними M2/M3 (две обещанные метрики не существуют), Q2 (проверка маршрутизации не
может пройти никогда), H1 (нет блокировки) и H2 (повторный прогон с той же меткой портит окна).

---

## 1. Bash: `set -euo pipefail`, обработка ошибок, идемпотентность, блокировки

| ID | Severity | Где | Суть |
|---|---|---|---|
| H1 | major | `lib/common.sh:453-461,555`; `run_proxysql.sh:299,440,529`; `run_cdc_apply.sh:403-404` | нет блокировки: два прогона на одном стенде ломают друг друга |
| H2 | major | `run_cdc_apply.sh:483-486`; `summarize.py:830-837` | повторный прогон с той же `--label` дописывает `events.jsonl`; старые `run-*` попадают в rollup |
| H3 | major | `run_cdc_apply.sh:289-304,29`; `ansible/roles/bench/defaults/main.yml:16` | `--create-fixture` не защищён от частичной фикстуры; `table_size` в meta — параметр, а не факт |
| H4 | minor | `run_cdc_apply.sh:542-544,311-319`; `lib/common.sh:313-320` | preflight до `trap`; `--enable-cdc` не откатывается; каждый прогон снимает чужой `apply_hold` |
| H5 | minor | `run_cdc_apply.sh:542`; `run_proxysql.sh:565` | `--label` не валидируется: `../` и абсолютный путь уводят артефакты |
| H6 | minor | `run_cdc_apply.sh:521`; `run_proxysql.sh:516` | падение `summarize.py` — только warning, `status` остаётся `ok` |
| H7 | minor | `lib/common.sh:170` vs `:181-190` | `started_at/finished_at` — часы контроллера, сэмплы и события — часы контейнера |
| H8 | minor | `lib/common.sh:147-155` | требуются все три пароля даже когда нужен один |
| H9 | minor | `run_cdc_apply.sh:202` | dry-run обещает `<label>/<scenario>/run-N`, при одном сценарии каталога сценария нет |
| H10 | minor | `run_proxysql.sh:216` vs `:545` | `--check` для сценария B не проверяет реплику, а `preflight` её требует |

**Что проверено и подтвердилось.** `set -euo pipefail` есть во всех трёх раннерах; кавычки
расставлены аккуратно (единственное «подозрительное» место — намеренный идиом
`${SCENARIOS[@]+"${SCENARIOS[@]}"}`); есть `trap cleanup EXIT INT TERM` во всех раннерах; удалённый
каталог хелперов уникален (`/tmp/cdc-bench-harness/<label>-<scenario>-<run>-$$`) и удаляется по
маске; `meta.env` перезаписывается; `rule_id=90` создаётся через `DELETE`+`INSERT` (идемпотентно);
правила ProxySQL восстанавливаются из снимка даже при ошибке; пароли не попадают в argv
(`MYSQL_PWD`/`BENCH_DB_PASSWORD` через `docker exec -e`); IPv4-литералов нет.

### Детали

**H1. Два одновременных прогона не изолированы.**
Блокировки нет ни в одном раннере (`flock`/lock-файла в `bench/` нет). `bench_require_no_sysbench`
(`lib/common.sh:453`) проверяет клиент только **перед** фазой, поэтому оба процесса успешно проходят
preflight и дальше мешают друг другу: `bench_cleanup_sysbench` делает `pkill -x sysbench`
(`:460`), `bench_stop_sampler` — `pkill -f '/remote/sample_metrics.py'` (`:555`),
`run_proxysql.sh:529` — `pkill -f '/remote/run_queries.py'`; `fill_backlog` ставит
`duckdb_cdc_apply_hold=ON` (замораживает чужой `live`); сценарий B выключает **все** правила
ProxySQL (`run_proxysql.sh:396`), D стирает `stats_mysql_query_digest` (`:440`), а `trap` первого
завершившегося процесса вернёт правила/снятие hold посреди второго прогона.
Доказательство: `grep -rn flock bench/` — пусто; `run_cdc_apply.sh:306-330` (preflight) не содержит
проверки «кто-то уже идёт».
Как исправить: `flock -n $BENCH_ARTIFACTS_ROOT/.bench.lock` (или lock-файл в `/tmp` с pid+started_at
и внятным сообщением), плюс `--force` для осознанного запуска поверх; `pkill` заменить на
PID-файл конкретного прогона.

**H2. Повторный прогон с той же меткой дописывает события и оставляет старые прогоны.**
`run_one` создаёт каталог и чистит только `meta.env` (`run_cdc_apply.sh:485-486`); `events.jsonl`
и `run.log` только дописываются (`lib/common.sh:53,181-190`). `summarize.find_event` берёт **первое**
событие с нужным именем (`summarize.py:135-142`), поэтому окна считаются по прошлому запуску.
Метки в примерах README фиксированные (`--label apply-speed-2026-01`, `README.md:81`) — это ровно
тот сценарий.
Доказательство (живой запуск): `run_queries.sh --label q-ok` дважды подряд →
`wc -l events.jsonl = 4` и два `prepare_done` с разными `epoch` (1797202607.26 и 1797202609.23).
Второй эффект: `summarize.py <label>` берёт **все** `run-*` с `meta.json` (`summarize.py:830-834`),
поэтому прогоны, оставшиеся от прошлого запуска с `--runs 3`, попадут в медиану нового `--runs 1`.
Как исправить: в `run_one` — `rm -rf "$RUN_DIR"` (или `mktemp -d` + финальный `mv`), `bench_event`
начинать с `: > events.jsonl` на `prepare_start`; в `summarize` — фильтр по `meta.started_at`
или отказ, если в `run-N` уже есть события. Проще: отказывать в повторном использовании метки без
`--force`.

**H3. `--create-fixture` и размер фикстуры.**
`ensure_source_fixture` запускает `sysbench prepare` всегда, когда таблиц меньше `--tables`
(`run_cdc_apply.sh:293-303`). `prepare` в sysbench 1.0.20 не делает `DROP`, а делает `CREATE TABLE`
(`/usr/share/sysbench/oltp_common.lua:150,87`): на частичной фикстуре он упадёт на первой существующей
таблице, а отсутствующие (если дыра в начале диапазона) успеет создать — фикстура останется
полу-расширенной, а сообщение будет «sysbench prepare failed». Роль `ansible/roles/bench` этот случай
специально запрещает (`ansible/roles/bench/tasks/prepare.yml:30-37` — `assert` «0 или N», а перед `--force` вызывает
`cleanup`), харнесс — нет.
Второй дефект: `README:47` и `--table-size` (`run_cdc_apply.sh:29`, дефолт 100000) не сверяются с
фактом. Роль готовит фикстуру размером `bench_table_size: 10000000` (`ansible/roles/bench/defaults/main.yml:16`),
а на стенде сейчас 98 712 строк на таблицу. В `meta.json` пишется **запрошенный** `table_size`
(`run_cdc_apply.sh:497`), а не измеренный `COUNT(*)`: при фикстуре из роли числа будут помечены как
100k, хотя мерили 10M.
Как исправить: перед prepare — `assert count == 0` (или `--force`, тогда `sysbench … cleanup`, как в
роли); в meta писать фактическое `SELECT COUNT(*) FROM sbtest1` (и всех таблиц), а `table_size`
переименовать в `table_size_requested`.

**H4. Побочные эффекты вне зоны восстановления.**
`preflight` вызывается **до** установки `trap` (`run_cdc_apply.sh:543-544`), а внутри него
`--enable-cdc` делает `SET GLOBAL duckdb_cdc_enabled=ON` (`:311-319`) без `BENCH_CDC_TOUCHED` и без
отката: после любого прогона с `--enable-cdc` (и даже после падения в preflight) CDC остаётся
включённым. Кроме того `prepare_run` → `bench_cdc_reset_pacing` (`lib/common.sh:313-320`) **перед
каждым** прогоном снимает `apply_hold`/`reader_max_tps`, даже если их выставил оператор; это
задокументировано (`README:116-117`), но в отчёте не фиксируется, что состояние было перезаписано.
Как исправить: поднять `trap` выше `preflight`, вести `BENCH_CDC_TOUCHED` для `enabled` и писать в meta
исходные значения перед сбросом.

**H5-H10 (кратко).** H5: `BASE_DIR="$BENCH_ARTIFACTS_ROOT/$LABEL"` + `mkdir -p` — метка `../../x` или
`/etc/x` уводит запись за пределы артефактов; валидировать `[A-Za-z0-9._-]+`. H6: `summarize.py`
падает → `bench_warn`, а `status=ok` и прогон считается годным, хотя `summary.*` нет. H7:
`started_at`/`finished_at` пишутся часами контроллера (`bench_iso_utc`), окна — часами клиента; при
удалённом docker context они разъедутся. H8: `bench_load_env` требует `MONITOR_PASSWORD` и
`PROXYSQL_ADMIN_PASSWORD` даже для `run_queries.sh --target replica`. H9: `print_plan`
(`run_cdc_apply.sh:202`) обещает `<base>/<scenario>/run-N`, но при одном сценарии `LABEL_DIR=BASE_DIR`
(`:535-539`). H10: `run_checks` для B не требует реплику (`run_proxysql.sh:216`), а `preflight` — требует
(`:545`), т.е. `--check` может быть зелёным перед падением.

---

## 2. Python: сэмплинг, гонки, пропуски, формулы

| ID | Severity | Где | Суть |
|---|---|---|---|
| P1 | major | `summarize.py:484-494` | латентность **упавших** запросов попадает в median/p95 |
| P2 | major | `remote/run_queries.py:234`; `run_queries.sh:196-198` | частичный провал = rc 0 и `status: ok` |
| P3 | minor | `remote/sample_metrics.py:125` | набор колонок фиксируется по первому сэмплу |
| P4 | minor | `remote/sample_metrics.py:114-129` | `SHOW GLOBAL STATUS` читается неатомарно, `epoch` — до запроса |
| P5 | minor | `remote/run_queries.py:181-183` | на warmup соединение на каждый запрос не закрывается |
| P6 | minor | `summarize.py:332-335` | предупреждение только про **первую** отсутствующую колонку |
| P7 | minor | `summarize.py:225-226` vs `:211-222` | gauge — строгое окно, счётчики — ±1.5 с |
| P8 | minor | `summarize.py:169,284-298` | `UNKNOWN` в лаге/возрасте молча отбрасывается |

**Формулы, которые реально считаются** (`summarize.py`):

* `applied_per_s`, `source_per_s`, `batches_per_s` — `counter_metrics` (`:229-251`):
  `mean = (last−first)/(t_last−t_first)` по сэмплам в окне ±1.5 с; `p50/p95/p99` — по **интервальным**
  скоростям `(Δcounter/Δt)` между соседними сэмплами; `n` — число интервалов. Ресемплинг не
  делается, пропущенный сэмпл просто удлиняет интервал (скорость остаётся верной, точек меньше).
* `apply_lag_s`, `backlog_records`, `buffered_records` — `gauge_metrics` (`:225-226`): значения как
  есть, **без** допуска на края окна; median/p50/p95/p99/max.
* `apply_us_per_tx`, `apply_cpu_us_per_tx`, `batch_size` — `ratio_metrics` (`:254-281`):
  `Δчислитель/Δзнаменатель` по соседним сэмплам + `mean` по всему окну; интервалы с `Δзнаменатель=0`
  пропускаются; защита от сброса счётчика (`delta<0` → метрика не считается) есть.
* `commit_age_s` (`:284-298`): `epoch_сэмпла − Duckdb_cdc_applied_commit_timestamp`; значения
  `>1e15` делятся на `1e6`, `>1e12` — на `1e3` (мкс/мс → с). Отрицательный возраст теперь даёт
  предупреждение (`:357-361`).
* Окна (`:301-321`) строятся только из `events.jsonl`; `drain` закрывается по `cleared`, иначе по
  последнему сэмплу, а `cleared=0` попадает в `timings` (`:372-376`).

**Гонок не найдено.** Сэмплер — отдельный процесс, пишет файл построчно с `flush`
(`sample_metrics.py:130`); `summarize` читает его после `bench_stop_sampler`, т.е. после остановки.
В `run_queries.py` общий список результатов и выдача задач защищены `threading.Lock`
(`:104-119,142`), у каждого воркера своё соединение. Единственный «конкурентный» побочный эффект —
сценарий C, где поток отчётов и sysbench идут одновременно, но это замысел.

### Детали

**P1. Ошибки попадают в статистику латентности.**
`collect_queries` добавляет `latency_ms` в список **до** проверки статуса (`summarize.py:484-488`).
Доказательство (живой прогон `01_group_by_bucket,04_join_small` на реплике, где `sbtest1` нет):
в `summary.md` запрос `01_group_by_bucket` показан как `median 3.06 ms`, при этом единственное
исполнение — ошибка `Table 'cdc_bench.sbtest1' doesn't exist`, а в CSV `errors=1`. Читатель видит
«быстрый запрос», которого не было.
Как исправить: складывать латентности только для `status == 'ok'`, ошибки считать отдельно
(`errors`, `error_rate`); при `errors > 0` печатать в `summary.md` предупреждение.

**P2. Частичный провал выглядит как успех.**
`run_queries.py:234`: `return 0 if measured_rows and len(errors) < len(measured_rows) else 1` — то есть
rc=0, пока хоть один запрос прошёл. `run_queries.sh:196-198` на rc=0 пишет `status ok`.
Доказательство: тот же прогон — 1 ошибка из 2, `rc=0`, `meta.json: "status": "ok"`.
В сценарии D это значит, что «набор из 8 запросов в DuckDB» может фактически выполниться на одной
таблице из восьми и остаться в отчёте без пометки. Как исправить: rc≠0 при `errors>0` (или отдельный
код 3 = partial), `status: partial` в meta, и требовать полный набор таблиц (см. S1).

**P3-P8 (кратко).** P3: заголовок CSV строится по первому сэмплу (`sample_metrics.py:125`), позже
появившиеся переменные молча теряются, `--require-prefix` проверяет только первый сэмпл
(`:121-124`). P4: `epoch` берётся **до** `SHOW GLOBAL STATUS` (`:114-119`), а переменные читаются не
одним снапшотом — `applied` и `pending` могут быть сняты с разницей в длительность запроса (мс).
P5: `run_one([None], "warmup", …)` создаёт соединение и выбрасывает список-держатель — на каждый
warmup-запрос утекает соединение (`run_queries.py:181-183,164-166`). P6: цикл проверки колонок
делает `break` на первой отсутствующей (`summarize.py:332-335`); на симуляции с реальными именами
плагина предупреждение назвало только `src_transactions`, а `backlog_records` и
`apply_thread_cpu_us` исчезли без единого слова — именно поэтому M1-M3 не были замечены smoke-тестом.
P7: gauge-метрики считаются по строгому окну, счётчики — с допуском; для окон короче 2 с lag/backlog
могут не посчитаться вовсе. P8: `Duckdb_cdc_apply_lag_seconds`/`pending_age_seconds` возвращают строку
`UNKNOWN` при отсутствии соединения (`metrics.h:35-47`), `as_float` даёт `None`, сэмпл пропускается —
без предупреждения, и лаг может «исчезнуть» из отчёта целиком.

---

## 3. Метрики против реального кода плагина

Источник истины: `/private/tmp/rev3/dt-plugin/cdc/plugin.cc:1170-1235` — массив `status[]`,
65 переменных `Duckdb_cdc_*` (release-pair 2.0.1-2). Дополнительно сверено с `deploy/*.sh`
(legacy-скрипты проекта ходят в тот же плагин) и `docs/bench-methodology.md`.

| ID | Severity | Где | Суть |
|---|---|---|---|
| M1 | **blocker** | `lib/common.sh:371,407`; `run_cdc_apply.sh:328,362,429,462`; `summarize.py:35`; `README:141,174` | `Duckdb_cdc_backlog_records` **не существует** → `live` «догоняет» мгновенно, `drain/paced` не стартуют |
| M2 | major | `summarize.py:32`; `README:171` | `Duckdb_cdc_src_transactions` не существует (реально `Duckdb_cdc_received`) → `source_per_s` не считается |
| M3 | major | `summarize.py:38,349`; `README:177` | `Duckdb_cdc_apply_thread_cpu_us` не существует и не выводится плагином → `apply_cpu_us_per_tx` не считается |
| M4 | major | `summarize.py:352`; `plugin.cc:767` | `batch_size` = отношение **дельт gauge-метрики**, а не записей на батч |
| M5 | minor | `summarize.py:31`; `README:170-171,187` | `applied`/`received` — номер записи спула, не «транзакции»; единицы надо фиксировать явно |

**Что из используемого существует** (проверено по `status[]`): `Duckdb_cdc_state`,
`Duckdb_cdc_error`, `Duckdb_cdc_applied`, `Duckdb_cdc_buffered_records`,
`Duckdb_cdc_apply_lag_seconds`, `Duckdb_cdc_applied_commit_timestamp`, `Duckdb_cdc_apply_us`,
`Duckdb_cdc_batches`, `Duckdb_cdc_batch_records`. Настройки `duckdb_cdc_apply_hold`,
`duckdb_cdc_reader_max_tps`, `duckdb_cdc_enabled` — тоже реальные (`plugin.cc:1082,1127,1160`);
значения состояния `RUNNING/STOPPED/ERROR` совпадают (`plugin.cc:325-638,846`).

### Детали

**M1 (blocker). Бэклога с таким именем нет.**
В `status[]` есть `Duckdb_cdc_pending_records` (`plugin.cc:1178`), `Duckdb_cdc_pending_bytes`
(`:1179`), `Duckdb_cdc_buffered_records` (`:1202`) — и нет ничего с `backlog`. `grep -rn backlog_records`
по репозиторию: только `bench/*` и одна старая заметка `docs/features-local-bench.md:643`. При этом
`deploy/cdc2_oc_drain.sh:61`, `deploy/cdcas_live3.sh:34` и `docs/bench-methodology.md:46,373` ждут
именно `Duckdb_cdc_pending_records` — то есть это опечатка, а не другая сборка.
Последствия:
1. `bench_cdc_wait_caught_up` сравнивает `[ "${backlog:-0}" = "0" ]` (`lib/common.sh:374`): пустая
   строка превращается в `0`, и функция **возвращает успех через 2-4 с** независимо от реального
   бэклога. Значит `prepare_run` (`run_cdc_apply.sh:508`) не ждёт пустого бэклога, а `live` пишет
   `caught_up` и `catchup_s ≈ 2-4 с` даже если реплика отстала на часы — измерение неверно.
2. В `bench_wait_backlog_zero` (`lib/common.sh:410`) дефолт наоборот `${backlog:-1}`, поэтому
   `drain/paced` не могут дождаться нуля; до этого, правда, не доходит — preflight падает
   (`run_cdc_apply.sh:328-329`) с сообщением «needs Duckdb_cdc_backlog_records in SHOW GLOBAL STATUS»,
   которое выглядит как проблема стенда, а не как опечатка в харнессе.
3. `backlog_records` в отчёте не появляется никогда; `backlog_at_release` пишется пустым.
4. В `run_drain/run_paced` (`run_cdc_apply.sh:420-428`) пустой `Duckdb_cdc_applied` превращается в 0, дельта = 0,
   и ставится `hold_effective=1` — «hold сработал» без единого измерения.
Как исправить: `Duckdb_cdc_backlog_records` → `Duckdb_cdc_pending_records` в `lib/common.sh`,
`run_cdc_apply.sh`, `summarize.py`, `README`, `tests/make_fixture.py`; в `wait_*` различать
«переменная пуста» и «ноль» (`[ -n "$backlog" ] && [ "$backlog" = 0 ]`, иначе `bench_die`).
Дополнительно: в `--check` сверять полный ожидаемый набор имён с фактическим `SHOW GLOBAL STATUS`.

**M2. `Duckdb_cdc_src_transactions` не существует.**
Ближайший реальный счётчик — `Duckdb_cdc_received` (`plugin.cc:1199`): «номер последней записи,
принятой от источника» (`plugin.cc:413,453`). Поэтому `source_per_s` (`summarize.py:338`) не считается
никогда: колонки в `samples.csv` нет, `ratio`/`counter_metrics` возвращают `{}`, а предупреждение
(`:332-335`) срабатывает только если этой колонки нет — что и происходит, но тонет в общем списке.
Исправление: `SRC_TX = 'duckdb_cdc_received'` (и подпись «прочитано записей/транзакций из binlog»).

**M3. `Duckdb_cdc_apply_thread_cpu_us` не существует.**
В `status[]` нет ни одного CPU-счётчика: есть только wall-clock стадии `apply_us`, `injection_us`,
`flush_us`, `commit_us` (`plugin.cc:1192-1195`). Метрика не просто не считается — её нечем считать;
`README:177` обещает число, которого плагин не отдаёт, а `ROLLUP_KEYS` (`summarize.py:88`) выводит его в сводку.
Исправление: либо убрать метрику и строку README, либо переопределить как
`(Δinjection_us+Δflush_us+Δcommit_us)/Δapplied` и назвать «время стадий на запись», а не «CPU».

**M4. `batch_size` считается из gauge.**
`Duckdb_cdc_batch_records` — это **размер последнего** батча: `statistics.batch_records= records.size();`
(`plugin.cc:767`), а не накопительный счётчик; `Duckdb_cdc_batches` — накопительный. Харнесс делает
`ratio_metrics(BATCH_RECORDS, BATCHES)` (`summarize.py:352`), т.е. `Δ(размер последнего батча)/Δ(число
батчей)` — величина без смысла (при стабильном размере батча ≈0, при флапающем — случайная).
Исправление: `gauge_metrics(BATCH_RECORDS)` (mean/median/p95 размера батча) либо убрать метрику;
если нужен именно «записей на батч по объёму», такого счётчика в плагине нет.

**M5. Единицы `applied`.**
`Duckdb_cdc_applied = checkpoint.sequence` (`plugin.cc:414,524`), а `sequence` — номер записи спула
(`spool.cc:316-365`): одна запись на payload, принятый от источника. `reader_max_tps` ограничивает вызовы
`append()` (`plugin.cc:479-500`), т.е. «транзакции» в `pace` — это записи, а не SQL-транзакции
напрямую. Формально `applied_per_s` — «записей/с», и трактовка «tx/s» требует оговорки, которую
`README:184-187` делает только намёком. Как исправить: в README и в подписях писать «записей спула
(= групп изменений от источника) в секунду» и указать, что `Duckdb_cdc_received` — парный счётчик
для скорости источника.

---

## 4. Схема `cdc_bench` и таблицы `sbtest1..8`

| ID | Severity | Где | Суть |
|---|---|---|---|
| S1 | minor | `run_queries.sh:146-150` | достаточно **одной** DuckDB-таблицы: сценарий D бежит на полупустой реплике |
| S2 | minor | `run_cdc_apply.sh:29,497`; `ansible/roles/bench/defaults/main.yml:16` | размер фикстуры не подтверждается фактом (дубль H3) |

**Что подтвердилось.** База везде `cdc_bench`: `ansible/group_vars/all.yml:33` (`bench_database: cdc_bench`) →
`cdc_database` → `cdc_plugin_database`; `local/config/{source,replica}-init.sql.tmpl:1`;
`BENCH_DATABASE` в `lib/common.sh:24`. Таблицы `sbtest1..8`: `bench_tables: 8` (`ansible/roles/bench/defaults/main.yml:15`),
`cdc_plugin_tables` — `sbtest1..8` (`ansible/roles/cdc_plugin/defaults/main.yml:62`); на source фактически 8 таблиц
InnoDB (`information_schema.TABLES`), снимок реплики делает `SHOW CREATE TABLE` → замена `ENGINE=InnoDB`
на `ENGINE=DuckDB` (`ansible/roles/cdc_plugin/files/snapshot_create.sh:6`), т.е. схема (id,k,c,pad) сохраняется —
запросы 05/06/08 рассчитывают именно на неё. Проверка движка в харнессе
(`ENGINE = 'DuckDB'`, `lib/common.sh:444`) работает: `ENGINE` в `information_schema` регистронезависим.
Пользователи `bench/app/monitor` и их гранты совпадают с `local/config/source-init.sql.tmpl:2-9`.

**S1.** `run_queries.sh` требует `count >= 1` (`:146-150`), а не полный набор. Сейчас на реплике только
`sbtest3` (1 строка, создана `replica-init.sql.tmpl`), и сценарий D формально «работает»: 7 из 8 запросов
падают, но P2 превращает это в rc=0. Как исправить: требовать столько же DuckDB-таблиц, сколько
`sbtest` на source (или `--tables`), и падать, если снимок CDC неполный.

---

## 5. Порты и хосты

| ID | Severity | Где | Суть |
|---|---|---|---|
| N1 | minor | `lib/common.sh:243-273`; `run_cdc_apply.sh:301`; `run_proxysql.sh:389` | порты 3306/6033/6032 зашиты, переопределяются только имена контейнеров |

**Что подтвердилось.** `local/compose.yaml`: `source` 13306→3306, `replica` 13307→3306, `proxysql`
16033→6033 и 16032→6032, сеть `cdc-bench-net`, hostname'ы `source/replica/client/proxysql`.
Харнесс использует **только** DNS-имена внутри сети и порты контейнеров (`source:3306`, `replica:3306`,
`proxysql:6033`, админка `localhost:6032` **внутри** контейнера proxysql) — хост-порты 13306/13307/16032/16033
не нужны, что соответствует `README:9-12`. `cdc-bench-*` имена контейнеров совпадают с compose
(`container_name`). `docker exec … mariadb -h source -P 3306` и `-h proxysql -P 6033` работают (проверено).

**N1.** Хосты/порты в раннерах — литералы (`bench_sysbench_target source 3306 bench`,
`bench_client_sql proxysql 6033 app`, `bench_proxy_sql … -P 6032`), хотя имена контейнеров
переопределяемы через `BENCH_*_CONTAINER`. Если стенд переедет на другие порты внутри сети, придётся
править код. Как исправить: вынести в `BENCH_SOURCE_PORT/BENCH_PROXY_PORT/BENCH_PROXY_ADMIN_PORT`
с дефолтами и валидировать в `--check`.

---

## 6. Аналитические запросы и маршрутизация

| ID | Severity | Где | Суть |
|---|---|---|---|
| Q1 | **blocker** | `run_proxysql.sh:300` | проба маршрутизации написана с пробелом → правило 1 не матчит → сценарий C падает |
| Q2 | major | `run_proxysql.sh:324-327` | `digest_text LIKE '… % 100 …'` не совпадёт никогда: литералы в digest → `?` |
| Q3 | major | `queries/03_order_by_k.sql:4-7`; `run_queries.sh:142`; `README:229` | 03 не матчит правило 1 (пробел + переносы), README утверждает «да», проба `run_queries` даёт ложный плюс |
| Q4 | minor | `queries/*`; `README:222-238` | 01/06/07 — один и тот же план; 02 вырождается в полный скан; 03 индексирован, а не «неиндексирован» |
| Q5 | minor | `queries/*` vs `TABLES=8` | 8 запросов на 7 таблиц, `sbtest8` не используется |

### Детали

**Q1 (blocker). Сценарий C не стартует.**
Правило стенда (одинаково в `local/config/proxysql.cnf.tmpl:32` и `proxysql-apply.sql.tmpl:23`):
`^SELECT (k % 100 AS bucket|k % 1000 AS b,|id,k FROM sbtest[0-9]+ ORDER BY k)`. В пробе —
`SELECT id, k FROM sbtest1 ORDER BY k LIMIT 20` (пробел после запятой), и это **другой текст**.
Живой эксперимент (стенд поднят, правило активно):
```
probe A  SELECT id, k FROM sbtest1 ORDER BY k LIMIT 20  -> строки 57278/16283/… (это source, hostgroup 10)
probe B  SELECT id,k  FROM sbtest1 ORDER BY k LIMIT 20  -> ERROR 1146 'cdc_bench.sbtest1' doesn't exist (реплика, hostgroup 30)
digest   hostgroup 10: SELECT id,k FROM sbtest1 ORDER BY k LIMIT ?
         hostgroup 30: SELECT id,k FROM sbtest1 ORDER BY k LIMIT ?   <- одинаковый digest_text, разная маршрутизация
```
То есть ProxySQL матчит **исходный текст**, а не нормализованный digest (вопреки `local/README.md:281`),
и одна запятая решает исход. `proxy_route_check` получает `hostgroup=10`, пишет `route_ok=0` и
`bench_die` (`run_proxysql.sh:410`) — сценарий C не доходит до нагрузки.
Как исправить: писать пробу в нормализованной форме правила — `SELECT id,k FROM sbtest1 ORDER BY k LIMIT 1`
(как `local/check-routing.sh:77`), либо сделать правило терпимым к пробелам
(`id,\s*k FROM`), либо матчить по digest (`match_digest`) с заведомо нормализованным текстом.
После правки — прогонять `local/check-routing.sh` в `--check`.

**Q2. Проверка маршрутизации отчётов не может пройти.**
`proxy_verify_report_digests` ищет `digest_text LIKE 'SELECT k % 100 AS bucket%COUNT(*)%'` и т.п.
Реальный `digest_text` (получен с живого ProxySQL):
`SELECT k %? AS bucket,COUNT(*) AS n_rows,SUM(id) AS sum_id FROM sbtest1 GROUP BY bucket ORDER BY bucket`.
Литералы заменены на `?`, пробелы после запятых убраны — `% 100` в тексте не встречается никогда,
поэтому для 01/06/07 будет «no digest for …», `route_ok=0` и предупреждение, **даже если маршрутизация
идеальна**. Как исправить: паттерны в нормализованной форме (`SELECT k %? AS bucket,COUNT(*)%`), либо
сравнивать по `digest` (MD5 нормализованного текста), либо перед прогоном очищать digest'ы и сверять
`hostgroup` по конкретному `digest`, вычисленному из тех же SQL-файлов.

**Q3. `03_order_by_k.sql` не маршрутизируется правилом 1.**
В файле тело `SELECT id, k\nFROM sbtest1\nORDER BY k\nLIMIT 20` — пробел после запятой **и** переносы
строк; ветка правила требует `id,k FROM sbtest[0-9]+ ORDER BY k` (без пробела, с пробелом-разделителем).
Итог: в сценарии C этот отчёт уйдёт в hostgroup 10 (InnoDB) и вернёт строки из source, а не из DuckDB;
проверка `proxy_verify_report_digests` для него как раз сработает (паттерн без литералов) и покажет
`03 went to hostgroup 10`. `README:208-212,229` при этом утверждает, что правило матчит набор
`01,03,06,07`.
Та же ошибка в `run_queries.sh:142`: проба `SELECT id, k FROM sbtest1 …` идёт в hostgroup 10,
читает **source** и создаёт ложное впечатление, что «routed report query» работает на реплике;
дальше `--target proxysql` меряет смесь движков (01/06/07 — DuckDB, 03 — InnoDB).
Как исправить: в `03_order_by_k.sql` писать `SELECT id,k` в одной строке (или расширить правило до
`id,\s*k\s+FROM\s+sbtest[0-9]+\s+ORDER BY k` с `(?s)`), в `run_queries.sh:142` — нормализованную
пробу, в README — привести таблицу соответствия к факту.

**Q4/Q5. Набор запросов.**
`EXPLAIN` на source (98 712 строк, индексы `PRIMARY(id)` и `k_1(k)`):
```
01  index k_1, 98712, Using index; Using temporary; Using filesort
02  index PRIMARY/k_2, 98712, Using where; Using index      <- диапазон 1000..250000 покрывает ~98% строк
03  index k_1, 20, Using index                              <- лёгкий, 20 строк
04  index k_3, 98712 + derived 16 строк, Using temporary; Using filesort
05  ALL, 98712, Using where                                <- тяжёлый (c/pad)
06  ALL, 98712, Using temporary; Using filesort            <- тяжёлый
07  index k_6, 98712, Using temporary; Using filesort
08  ALL, 98712                                             <- тяжёлый
```
Вывод: «тяжёлые/лёгкие» есть (05/06/08 против 03), но 01/04/07 — фактически один план
(сканирование covering-индекса + temporary + filesort), а 06 — тот же план без индекса. 02 не проверяет
узкий диапазон: при `--table-size 100000` предикат `id BETWEEN 1000 AND 250000` выбирает почти всю таблицу,
и оптимизатор уходит в полный скан PK. `README:222` («покрывают разные планы») это преувеличивает.
Кроме того `README:229` называет `k` «неиндексированным», хотя sysbench создаёт `KEY k_1 (k)`, и 03
реально идёт по индексу. `sbtest8` не используется ни одним запросом (7 таблиц на 8 запросов) — при
`--tables 8` одна таблица всегда простаивает.
Как исправить: сузить диапазон в 02 (например `BETWEEN 1000 AND 5000`), заменить 01 или 07 на запрос с
другим планом (например сортировка с `LIMIT` по `c` без агрегата, или join с реальной второй таблицей),
поправить README.

**DuckDB-совместимость (проверено частично).** На живой `ENGINE=DuckDB` таблице реплики (`sbtest3`,
колонки id,k) успешно выполнились 01, 03, 04, 07 — включая `GROUP BY` по алиасу, `ORDER BY` по агрегату,
`%` по целым и `JOIN` с `UNION ALL`-derived-таблицей. 05/06/08 используют только `LENGTH/AVG/SUM/COUNT`
по `char`-колонкам и не проверялись живьём (на реплике нет `c`/`pad` до снимка CDC) — по коду
конструкций, которых DuckDB не знает (CTE, оконные функции, hints, DDL), в наборе нет.

---

## 7. Воспроизводимость: можно ли понять, что мерили

| ID | Severity | Где | Суть |
|---|---|---|---|
| R1 | major | `run_cdc_apply.sh:491`; `lib/common.sh:12` | `git_commit` не идентифицирует харнесс (`bench/` не в git), `BENCH_VERSION` не пишется |
| R2 | major | `lib/common.sh:620-630`; `run_cdc_apply.sh:281-287` | нет железа, лимитов, дайджестов образов, sha256 `.so`; `settings-replica.txt` — только `duckdb%` |
| R3 | minor | `summarize.py:824-837` | в rollup попадают прогоны со `status: failed` (см. D1) |

**Что пишется сейчас** (проверено на живом прогоне `run_queries.sh`): `meta.json` с `label/scenario/run/
started_at/finished_at/status/git_commit/source_version/replica_version/client_sysbench/proxysql_version/
threads/rate/duration/tables/table_size/seed/repeats/warmup/concurrency/...`, `events.jsonl`,
`samples.csv`, `status-prepare.txt`/`status-end.txt`, `settings-replica.txt` (`SHOW VARIABLES LIKE 'duckdb%'` —
там `duckdb_max_threads`, `vacuum_online` и прочие параметры движка). Этого достаточно, чтобы понять
**параметры**, но не «на чём» и не «чем».

**R1.** `git -C "$BENCH_REPO_ROOT" rev-parse --short HEAD` даёт `4ce6fec`, но `bench/` — untracked
(`git status: ?? bench/`): коммит не содержит ни одной строки харнесса, и по нему нельзя восстановить
код. `BENCH_VERSION="0.1.0"` (`lib/common.sh:12`) не используется нигде (`grep BENCH_VERSION` — одно
вхождение). Как исправить: писать `bench_version`, `sha256` каждого файла харнесса (или
`git describe --dirty` после коммита `bench/`), `sha256` `bench/queries/*.sql` и `sysbench lua`.

**R2.** Нет ни одного признака железа и окружения: CPU/память/диск контроллера и хоста, лимиты
контейнеров (`compose.yaml` их не задаёт), дайджесты образов `cdc-bench/mariadb:13.2.1-duckdb`/`proxysql:3.0.13`,
sha256 `ha_duckdb.so`/`duckdb_cdc.so` (пара версионируется отдельно от MariaDB —
`local/README.md`, раздел «Какие версии должны совпадать»), версия ядра. `README:308-309` честно говорит, что харнесс не снимает CPU/IO хоста,
но тогда в meta должна быть хотя бы команда/файл, которым это сняли. Как исправить: добавить в
meta `nproc`, `MemTotal`, `docker image inspect` (Id), `sha256sum` модулей, `uname -a`; `ansible/roles/collect`
уже умеет это снимать — вызывать его до/после прогона и класть артефакт рядом.

---

## 8. Явные баги и опасности

| ID | Severity | Где | Суть |
|---|---|---|---|
| D1 | major | `summarize.py:824-837` | упавшие/неполные прогоны попадают в медианы rollup |

Остальные опасности разобраны выше и дублируются здесь только ссылкой: глобальные побочные эффекты
(`pkill`, `SET GLOBAL`, выключение всех правил ProxySQL, `DELETE FROM stats_mysql_query_digest`) — H1;
перезапись/дописывание артефактов — H2; `sysbench prepare` на частичной фикстуре — H3; отсутствие отката
`duckdb_cdc_enabled` — H4; ложный `hold_effective=1` при пустом счётчике — M1.

**D1.** `main()` собирает все `run-*` с `meta.json` без фильтра по `status` (`summarize.py:830-834`), а
`rollup` считает медианы по всем (`:767-821`). Прогон, упавший на середине (например `bench_die` по
таймауту догона), останется в каталоге с `status: failed` и попадёт в сводку как полноценный.
Как исправить: исключать `status != ok` (или помечать такие строки в rollup), печатать их число в
`summary.md`.

---

## Что проверено и подтвердилось

1. **Bash-каркас.** `set -euo pipefail` во всех трёх раннерах; `bash -n` — чисто; `trap cleanup EXIT INT
   TERM` есть; удалённые хелперы кладутся в уникальный `/tmp/cdc-bench-harness/<slug>-$$` и удаляются по
   маске; `meta.env` перезаписывается; правила ProxySQL снимаются и восстанавливаются из
   `proxy-rules-before.tsv`; правило 90 создаётся идемпотентно (`DELETE`+`INSERT`+`LOAD … TO RUNTIME`);
   секретов в argv нет (`MYSQL_PWD`, `BENCH_DB_PASSWORD` через `docker exec -e`); IPv4-литералов нет.
2. **Smoke-тесты.** `bash bench/tests/smoke.sh` — 22 PASS, rc=0 (синтаксис, `--help`, коды 2 на мусор,
   `--dry-run`, фикстура `summarize.py`, `write_meta.py`, гигиена). Тесты **не ловят** M1-M3: фикстура
   `tests/make_fixture.py:31-39` использует те же несуществующие имена, что и код.
3. **Режимы без нагрузки.** `--dry-run` не трогает стенд (проверено); `--check` для set 1 честно
   показывает «DUCKDB_CDC is not loaded», «replica: 1 DuckDB tables, need 8» и т.д.; `--check` для
   `run_proxysql --scenario a` — 0 fail; для `c` — 1 fail (нет снимка).
4. **Порты и имена.** source:3306, replica:3306, proxysql:6033 (админка 6032) внутри сети; хостовые
   13306/13307/16032/16033 харнесс не использует; имена контейнеров `cdc-bench-*` и hostname'ы
   `source/replica/client/proxysql` совпадают с `local/compose.yaml`.
5. **Схема и фикстура.** `cdc_bench` и `sbtest1..8` совпадают у prepare (роль), снимка CDC и харнесса;
   пользователи `bench/app/monitor` и гранты — как в `local/config/*-init.sql.tmpl`; клиентский образ
   содержит sysbench 1.0.20, pymysql 1.0.2, mariadb-client (проверено в контейнере).
6. **Имена статус-переменных.** 65 переменных в `status[]` плагина; 9 из 12 используемых харнессом
   существуют и семантически подходят; настройки `duckdb_cdc_apply_hold`, `duckdb_cdc_reader_max_tps`,
   `duckdb_cdc_enabled` реальны; значения `state` (`RUNNING/STOPPED/ERROR`) обрабатываются.
7. **Сэмплер.** 1 Гц с коррекцией дрейфа, останов по файлу/таймауту/SIGTERM, переподключение при
   ошибке, строка на сэмпл с `flush`; часы — контейнера клиента, как и у событий (окна согласованы).
8. **Формулы.** `applied_per_s` = `Δapplied/Δt` по окну, p50/p95/p99 — по интервалам; `apply_us_per_tx` =
   `Δapply_us/Δapplied`; защита от сброса счётчика и от `Δ=0` есть; отрицательный `commit_age` даёт
   предупреждение. На smoke-фикстуре проверены 1000 tx/s и 200 мкс/tx; на реальном стенде `run_queries`
   дал корректные артефакты и CSV.
9. **Парсер sysbench.** Проверен на реальном выводе sysbench 1.0.20 в клиентском контейнере: интервальные
   строки `[ Ns ] thds/tps/qps/lat/err` и финальный блок (transactions/tps/queries/latency) разбираются
   полностью.
10. **Запросы.** Конструкции переносимы (нет CTE, оконных функций, hints, DDL); 01/03/04/07 реально
    выполняются на DuckDB-движке; 02/03 используют индексы, 05/06/08 — полный скан; тяжёлые и лёгкие
    запросы в наборе есть.
11. **Маршрутизация.** Правило 1 действительно отправляет 01/06/07 в hostgroup 30 (проверено запросом
    через ProxySQL и записью в `stats_mysql_query_digest`); сценарий B корректно выключает и
    восстанавливает правила; сценарий D добавляет и снимает временное правило 90.
12. **Идемпотентность там, где она реализована.** `meta.env` и `sysbench-*.txt` перезаписываются;
    правило 90 пересоздаётся; снимок правил пишется заново; `--artifacts` можно направить в отдельный
    каталог (проверено, артефакты легли в `/tmp`).

## Что не проверено (ограничения ревью)

* **Живой CDC-путь** (`live/drain/paced`): `duckdb_cdc.so` не загружен, снимка `sbtest1..8` на реплике нет.
  Все выводы по M1-M5 — из исходников плагина и из `deploy/*.sh`, а не из прогона.
* **Сценарии C/D/E end-to-end**: нужен полный снимок и активное правило 1 (Q1 можно проверить одной
  командой, она проверена).
* **DuckDB для 05/06/08**: на реплике нет колонок `c`/`pad` до снимка CDC.
* **shellcheck**: не установлен (`command -v shellcheck` пусто), поэтому стилевые замечания shellcheck
  не учтены; `bash -n` и ручное чтение — всё, что было.
* **Версия плагина**: сверка шла по исходникам `/private/tmp/rev3/dt-plugin` (release-pair 2.0.1-2), а
  роль ставит `cdc_plugin_version: "2.0.2"`. Имена в `deploy/` и в документации совпадают, но на стенде
  это стоит подтвердить одной командой после загрузки плагина:
  `SHOW GLOBAL STATUS LIKE 'Duckdb_cdc%'` → diff с ожидаемым списком.

## Порядок исправлений до первого прогона

1. **M1** — заменить `Duckdb_cdc_backlog_records` → `Duckdb_cdc_pending_records` во всех пяти местах и
   убрать «пусто = 0» в `wait_*`; **M2** — `src_transactions` → `received`; **M3** — убрать/переопределить
   `apply_thread_cpu_us`; **M4** — `batch_size` через gauge.
2. **Q1** — нормализовать пробу маршрутизации (`SELECT id,k …`), **Q3** — поправить
   `03_order_by_k.sql` и пробу в `run_queries.sh:142`, **Q2** — паттерны digest с `?`.
3. **H1** — flock; **H2** — очистка `run-N`/событий; **H3** — `assert count==0` перед prepare и
   фактический размер фикстуры в meta.
4. **R1/R2** — версия и хеши харнесса, железо/образы/.`so` в `meta.json`.
5. **P1/P2/D1** — не считать латентность ошибок, `status: partial` и rc≠0 при ошибках, не мешать
   `failed`-прогоны в rollup.
6. Мелкое: N1, S1, Q4, H4-H10, P3-P8.
