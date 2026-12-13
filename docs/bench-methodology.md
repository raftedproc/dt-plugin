# Методика замеров CDC и ProxySQL

Документ отвечает на два вопроса: как получить число и как понять, можно ли
ему верить. Он описывает три сценария CDC (`live`, `drain`, `paced`), набор из
пяти прогонов для ProxySQL (A–E), обязательный паспорт прогона и границы
сравнимости. Устройство стенда — в [local-stand.md](local-stand.md), план
AWS-замеров — в [CDC_APPLY_SPEED_AWS_PLAN.md](CDC_APPLY_SPEED_AWS_PLAN.md).

Всё, что ниже, опирается на реальный код ролей: `ansible/roles/bench`,
`ansible/roles/collect`, `ansible/roles/cdc_plugin`, `ansible/roles/proxysql`,
`ansible/playbooks/bench.yml` и `local/` (compose и скрипты). Legacy-скрипты
`deploy/` и `measure/` не запускаются, но остаются источником методов
расчёта — ссылки на них даны явно.

## 1. Три вопроса и три сценария

Любое число в отчёте отвечает ровно на один из трёх вопросов:

1. **Успевает ли применение?** При заданном темпе записи в источник растёт ли
   очередь CDC и на сколько отстают данные. Ответ даёт `live`.
2. **Какова предельная скорость применения?** Сколько записей в секунду
   плагин применяет на фиксированном бэклоге без помех. Ответ даёт `drain`.
3. **Что происходит при заданной скорости и вмешательстве запросов?**
   Держится ли выбранный темп, как реагируют отчёты и OLTP. Ответ даёт
   `paced`.

Ни один из сценариев не отвечает сразу на все три: это разные эксперименты с
разными знаменателями.

## 2. Сценарий `live` — успевает ли применение под нагрузкой

**Что запускается.** `ansible/roles/bench/tasks/live.yml` +
`ansible/roles/bench/files/query_stream.sh` +
`ansible/roles/bench/files/summarize.py`; сбор метрик включается
плейбуком `ansible/playbooks/bench.yml` для `collect` при
`bench_action in ['live', 'paced']`.

1. На клиенте стартует `bench_queries` потоков `query_stream.sh`; каждый
   крутит `bench_query_sql` (`SELECT k % 1000 AS b, COUNT(*), … FROM sbtest1
   GROUP BY b …` по умолчанию) через `replica.cnf`, то есть **напрямую в
   реплику**, минуя ProxySQL, и пишет по строке на запрос в `q.N` с
   латентностью в миллисекундах.
2. Запускается sysbench (`workload.lua`, `--rate=bench_rate`, `--time=bench_seconds`,
   `--threads=bench_threads`). При `bench_rate=0` это open-loop: источник
   работает настолько быстро, насколько может.
3. После остановки нагрузки роль ждёт `Duckdb_cdc_pending_records == 0`
   (опрос раз в 5 с, до `bench_catchup_timeout` = 900 с) и пишет в `meta.txt`
   `load_start`, `load_end`, `catchup_s`.
4. `summarize.py` собирает `summary.json` из `sysbench.txt` и `q.*`.

**Что измеряется.** Пропускная способность источника (tps/qps sysbench),
латентность отчётного запроса под конкуренцией с применением, время догона
после остановки нагрузки.
**Какой вывод следует.** «При N tx/s очередь не растёт (pending ≈ 0, догон
несколько секунд)» либо «при N tx/s очередь растёт, потолок применения ниже
N». Второй случай — это уже `drain`, который даёт сам потолок.

**Где он врёт.**

- `pending_records` — длина очереди, а не скорость. Если плагин быстрее
  источника, счётчик всё время 0, и о запасе мощности прогон не говорит
  ничего. Рост очереди — сигнал, ноль — только отсутствие отставания.
- `catchup_s` считается по `date +%s` (секунды) и опросу раз в 5 с:
  погрешность до 5 с в обе стороны, для быстрых прогонов это сравнимо с
  самим временем.
- Отчётные запросы идут напрямую в реплику. Это удобно (не мешает ProxySQL),
  но означает, что `live` не измеряет путь «через прокси» и не заменяет
  прогон E из раздела 5.
- Сэмплеров внутри `live.yml` нет: `cdc.raw` не создаётся, `summary.json`
  останется без блока `cdc`. Ряды надо брать из каталога `collect`
  (`cdc_status.txt` и `collect.out`). Если запускать `live` не
  через `bench.yml`, а вручную, метрик не будет вовсе.
- Первые десятки секунд после `prepare` буферный пул источника холодный;
  без прогрева и без отбрасывания первого прогона tps занижен.

## 3. Сценарий `drain` — предельная скорость применения

**Что запускается.** `ansible/roles/bench/tasks/drain.yml` +
`ansible/roles/bench/files/drain_node.py`.

1. Реплика догоняется до `pending_records = 0`, запоминается `applied`.
2. `SET GLOBAL duckdb_cdc_apply_hold=ON` — применение стоит, читатель
   продолжает разбирать binlog. Роль ждёт, пока
   `Duckdb_cdc_received >= bench_drain_transactions`, где
   `bench_drain_transactions` — фактическое число транзакций из лога заливки
   (`transactions:` в `fill.txt`).
3. Источник один раз заливается нагрузкой `workload.lua` с
   `--events=bench_drain_tx`.
4. CDC выключается, MariaDB останавливается, datadir копируется в
   `bench_drain_snapshot_dir`.
5. `drain_node.py` для каждого прогона: восстановить копию в datadir,
   сбросить кэш, поднять сервер, включить CDC, дождаться, пока читатель
   упрётся в тот же бэклог, затем `apply_hold=OFF` и замер скорости
   применения до `applied >= received`.

**Что измеряется.** Записи в секунду на фиксированном бэклоге без писателя и
без запросов; микросекунды CPU на запись; структура провалов (самая длинная
пауза без продвижения, компакции, checkpoint'ы, свопы/вакуумы).
**JSON прогона** (`drain_node.py`): `records`, `secs`, `records_per_s`,
`first_half_records_per_s`, `second_half_records_per_s`,
`cpu_us_per_record`, `longest_no_progress_s`, `compactions`,
`background_checkpoints`, `max_compaction_swap_s`,
`max_vacuum_checkpoint_s`, `state`.
**Какой вывод следует.** Верхняя граница применения и её зависимость от
размера бэклога/состава записей: если вторая половина медленнее первой —
растёт стоимость компакции/checkpoint, а не скорость декодирования.

**Где он врёт.**

- Ожидание «читатель забрал бэклог» сравнивает `Duckdb_cdc_received` с
  числом **транзакций** sysbench (`bench_drain_transactions`), а
  `--target-records` передаёт то же число в `drain_node.py`. Если `received`
  считает записи (строки/события), а не транзакции, порог срабатывает
  раньше, чем закончился бэклог, и `records_per_s` считается по его части.
  Семантика счётчиков в этом репозитории не описана — перед публикацией
  чисел проверьте на стенде, что именно инкрементирует `received`, и
  фиксируйте определение в паспорте прогона.
- `drop_caches` в контейнере не срабатывает (proc смонтирован read-only), а
  сразу после этого `drain_node.py` читает файлы DuckDB, чтобы прогреть их в
  кэш. Задуманный холодный старт на деле тёплый, и второй прогон не равен
  первому.
- Восстановление идёт из **одной и той же** копии datadir: файлы DuckDB
  идентичны во всех прогонах, варьируется только состояние кэшей.
- Нет ни писателя, ни отчётных запросов. Числа `drain` — это потолок
  «в вакууме», а не скорость в эксплуатации; складывать их с `live` нельзя.
- В Docker стенд `drain` в текущем виде не проходит (нет systemd, datadir
  копируется у работающего сервера) — см.
  [local-stand.md](local-stand.md), раздел 6.

## 4. Сценарий `paced` — заданный темп плюс запросы

**Что запускается.** `ansible/roles/bench/tasks/paced.yml` +
`ansible/roles/bench/files/sample_cdc.sh` +
`ansible/roles/bench/files/query_stream.sh` +
`ansible/roles/bench/files/summarize.py`.

1. `duckdb_cdc_apply_hold=ON`, `duckdb_cdc_reader_max_tps=0`,
   `duckdb_max_threads=bench_paced_max_threads`, затем заливка бэклога
   `rowupd.lua` (`CDC_N=10`, то есть по 10 подряд идущих строк на событие) в
   течение `bench_paced_fill_seconds`.
2. Фиксируется бэклог (`pending_records`, `pending_bytes`, `state`).
3. На реплике стартует `sample_cdc.sh` (раз в секунду `SHOW GLOBAL STATUS
   LIKE 'Duckdb_cdc_%'` в `cdc.raw`), на клиенте — потоки `query_stream.sh`.
4. Отпускается применение: `duckdb_cdc_reader_max_tps=bench_paced_tps`,
   `apply_hold=OFF`; измерение длится `bench_paced_measure_seconds`.
5. `summarize.py` считает `per_sec` для `applied`, `received`,
   `pending_records` и латентность запросов.

**Что измеряется.** Держится ли выбранный темп (ограничитель чтения) при
конкуренции с отчётами; как отчёты реагируют на применение; есть ли рост
очереди на заданном темпе.
**Какой вывод следует.** «Темп T держится, очередь стабильна, отчёты стоят
X мс» либо «на темпе T очередь растёт → выбранный темп выше возможностей
реплики при такой нагрузке».

**Где он врёт.**

- Ограничитель `duckdb_cdc_reader_max_tps` — то, что вы измеряете. Если
  бэклог кончился посреди окна, дальше измеряется не применение, а простой:
  смотрите `pending_records` во времени, а не только итоговый `per_sec`.
- Заливка идёт только `rowupd.lua` (обновления по 10 строк), а `live` —
  полным `workload.lua` (insert/update/delete в одной транзакции). Смеси
  записей разные, напрямую `paced` и `live` не сравниваются.
- `sample_cdc.sh` и `collect` сами опрашивают MariaDB раз в секунду и пишут
  файлы на тот же диск. На стенде с одним NVMe это заметная добавка к
  профилю I/O, особенно на коротких окнах.
- `bench_paced_max_threads: 0` означает `duckdb_max_threads=0` («авто»), и
  число потоков молча зависит от ядер хоста. Для сравнимых прогонов потоки
  надо фиксировать числом.

## 5. Набор A–E для ProxySQL

Задача набора — отделить друг от друга три вещи, которые обычно сваливают в
одну цифру: стоимость самого прокси, стоимость присутствия правила и
стоимость отчётов на DuckDB-реплике.

| Прогон | OLTP идёт | Отчёты идут | Правило | Что доказывает |
|---|---|---|---|---|
| **A** | напрямую в source | нет | не важно | база: возможности источника без прокси |
| **B** | через ProxySQL (hostgroup 10) | нет | удалено | чистая стоимость прокси-хопа |
| **C** | через ProxySQL (hostgroup 10) | нет | включено | цена присутствия правила и проверка, что OLTP не уезжает в 30 |
| **D** | через ProxySQL (hostgroup 10) | напрямую в реплику (`replica.cnf`) | включено | вмешательство отчётов без прокси-хопа для них |
| **E** | через ProxySQL (hostgroup 10) | через ProxySQL в 30 (DuckDB) | включено | **главный прогон**: полный путь, как в эксплуатации |

A — это база сравнения, с которой считается всё остальное; E — конфигурация,
которую мы защищаем (полный путь «клиент → ProxySQL → DuckDB»). B, C, D нужны
только чтобы разложить разницу E−A на части.

**Что считать оверхедом** (по медианам, одинаковые фикстура, seed, потоки,
длительность и число потоков отчётов):

- стоимость прокси для OLTP: `100 * (tps_A - tps_B) / tps_A` и
  `p95_B - p95_A`;
- стоимость правила: `100 * (tps_B - tps_C) / tps_B` (в норме ~0, любая
  заметная разница — повод искать лишние правила или матчинг);
- вмешательство отчётов: `100 * (tps_C - tps_D) / tps_C` плюс латентность
  отчётов из `q.*`;
- хоп для отчётов: `p95_E(q) - p95_D(q)` и `100 * (tps_D - tps_E) / tps_D`;
- полный эффект HTAP: `100 * (tps_A - tps_E) / tps_A`.

**Как запускать.**

- A: `-e bench_use_proxysql=false` — в `ansible/group_vars/client.yml` по
  умолчанию `true`, поэтому на клиенте его надо выключать явно.
- B и C: OLTP в ProxySQL. В роли для `bench_use_proxysql=true` хост
  захардкожен как `127.0.0.1`; это годится на AWS, где ProxySQL стоит на
  клиенте, но не в контейнере `client`. Локально передавайте
  `-e bench_target_host=proxysql -e bench_target_port=6033 -e bench_target_user=app`.
- C: удалить правила админским SQL (`DELETE FROM mysql_query_rules; LOAD MYSQL
  QUERY RULES TO RUNTIME; SAVE MYSQL QUERY RULES TO DISK;`), прогнать C,
  вернуть правила из `local/runtime/proxysql/apply.sql` (его генерирует
  `local/up.sh`) или прогоном роли `proxysql`.
  Альтернатива для AWS: `-e proxysql_enable_report_rules=false` и прогон
  роли `proxysql`.
- D: `bench_queries > 0` при OLTP через ProxySQL — это ровно то, что делает
  `live.yml` (его `query_stream.sh` всегда ходит напрямую в реплику).
- E: в роли **нет** шаблона `proxy.cnf` и нет варианта `query_stream.sh`
  через ProxySQL. Нужен `[client]` с `host=proxysql port=6033 user=app` и тот
  же `query_stream.sh` с этим файлом — это несколько строк, но пока E
  запускается вручную или отдельной обёрткой.

**Правила честности набора.** Прогоны перемежать (A,B,C,D,E,E,D,C,B,A или
случайный порядок), а не делать сериями; сравнивать только медианы внутри
одного захода; число потоков отчётов держать одинаковым в D и E; не
переиспользовать числа из другого дня. `transaction_persistent=1` у
пользователя `app` (`local/config/proxysql.cnf.tmpl`) обязателен: иначе
отчёт может уехать в середину OLTP-транзакции.

## 6. Что фиксировать обязательно

Без этих полей число не результат, а наблюдение. Паспорт прогона (заполнять
до запуска, дополнять после):

```text
label            bench_run_label (уникальный, например live-13.2.1-8x10m-r3)
mode             run | live | paced | drain | набор A..E
commit           git rev-parse HEAD
стенд            local / AWS (тип инстанса, IOPS тома, число vCPU, RAM, диск)
версии           MariaDB, пакет движка, sha256 ha_duckdb.so и duckdb_cdc.so,
                 ProxySQL, sysbench, duckdb_max_threads, duckdb-memory-limit
данные           bench_tables, bench_table_size, реальный размер datadir,
                 bench_rand_seed; для snapshot — позиция binlog
нагрузка         bench_threads, bench_rate, bench_seconds (или --events),
                 bench_lua / rowupd CDC_N, bench_queries и текст запроса
прогоны          n, порядок, какой прогон признан прогревом и отброшен
результат        медиана [min..max], p95, окно усреднения
сырые данные     путь к каталогу results/<label>, collect/<label>
```

Минимум, который надо снять руками и положить рядом с результатами:

```bash
git rev-parse HEAD
docker compose -f local/compose.yaml exec -T source mariadb -N -e \
  "SELECT @@version, @@version_comment"
docker compose -f local/compose.yaml exec -T replica mariadb -N -e \
  "SELECT PLUGIN_NAME, PLUGIN_VERSION, PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME LIKE 'DUCKDB%'"
docker compose -f local/compose.yaml exec -T replica mariadb -N -e \
  "SELECT @@duckdb_max_threads, @@duckdb_memory_limit"
sha256sum local/images/mariadb/duckdb-pair/*.so local/artifacts/*.so 2>/dev/null
docker compose -f local/compose.yaml exec -T proxysql proxysql --version
docker compose -f local/compose.yaml exec -T client sysbench --version
nproc; free -g; df -h .
```

Куда что пишет сам стенд:

| Файл | Кто пишет | Что внутри |
|---|---|---|
| `meta.txt` | `bench/tasks/{run,live,paced}.yml` | label, mode, rate, threads, seconds, tables, target; в `live` дополнительно `load_start`, `load_end`, `catchup_s` |
| `sysbench.txt` | sysbench | итоговые `transactions:`, `queries:`, `Latency`, `95th percentile`, `ignored errors` |
| `q.N` | `query_stream.sh` | по строке `Q ok\|error <ms> <epoch>` на запрос |
| `cdc.raw` | `sample_cdc.sh` (только `paced`) | `epoch\|Counter\|value` раз в секунду |
| `cdc_status.txt` | `collect_node.sh` (только source/replica) | `T`, `RSS`, `WAL`, `DB` и все `Duckdb_cdc_*` раз в секунду |
| `collect.out` | `collect_node.sh` | вывод `mpstat`, `iostat -x`, `vmstat`, `sar -n DEV` и `pidstat -t` в одном файле, без разделителей: legacy-анализатору нужен фильтр по строкам инструмента |
| `summary.json` / `summary.md` | `summarize.py` | sysbench, запросы, счётчики CDC |
| `run_N.json` | `drain_node.py` | результат drain-прогона (см. раздел 3) |
| `fill.txt` | sysbench в `drain`/`paced` | лог заливки бэклога |
| `DONE` | `drain.yml` | маркер завершённой сессии |

`drain` не пишет `meta.txt` — конфигурацию сессии (число транзакций, потоки,
`bench_drain_extra_cnf`) фиксируйте в паспорте вручную.

Legacy-анализатор `deploy/cdcas_analyze.py` ждёт раскладку `run/src`,
`run/rep`, `run/cli` с отдельными `mpstat.txt` и `pidstat.txt`; роль пишет
`collect.out`, а каталоги называет по именам хостов инвентаря. Метод расчёта
оттуда брать можно, запускать как есть — нельзя.

## 7. Как не обмануть себя

- **Один прогон — не результат.** sysbench даёт разброс, у одинакового кода
  в плане замеров принят шум около 10 % (`CDC_APPLY_SPEED_AWS_PLAN.md`,
  раздел 3a), у drain на одном железе CV около 1,2 %. Минимум 3 прогона
  вперемешку, медиана и размах; разница меньше размаха — не вывод.
- **Прогрев.** Первый прогон после `prepare`/рестарта идёт на холодном
  buffer pool (локально — 512M, на AWS — 20G/64G по профилю
  `mariadb_source_tuning`). Либо отбрасывайте первый прогон, либо
  прогревайте фиксированное время; legacy-анализатор
  `deploy/cdcas_analyze.py` по умолчанию отрезает первые 60 с окна
  (`warm=60`).
- **Кэши.** В контейнере `drop_caches` не работает, `drain_node.py` сам
  прогревает файлы DuckDB перед стартом. Любой «холодный» прогон локально
  надо проверять по факту, а не по названию.
- **Лимиты CPU.** В `local/compose.yaml` нет `cpus`/`mem_limit` — контейнеры
  делят ядра хоста. На AWS роли разнесены по инстансам. Если на homelab идёт
  сборка (как сейчас — пара собирается в отдельном контейнере), числа
  проседают; фиксируйте `uptime`, число конкурирующих процессов или
  ограничивайте контейнеры через `cpuset`.
- **Диск.** Drain и компакция упираются в диск. Локальный NVMe быстрее gp3
  3000 IOPS / 125 MB/s из статьи, поэтому локальный `drain` оптимистичен.
- **Единые настройки движка.** `duckdb_max_threads`, `duckdb-memory-limit`,
  `duckdb-checkpoint-threshold` должны быть одинаковы во всех прогонах
  серии. `0` (авто) — это тоже значение, которое надо записать.
- **Счётчики.** Все `Duckdb_cdc_*` — накопительные с момента старта сервера;
  считать только разности. После рестарта (в `drain` — каждого) они
  начинаются заново. `1 Гц` сэмплирование сглаживает паузы короче секунды,
  `0,5 с` в `drain_node.py` — паузы короче полусекунды.
- **Время.** `live` пишет `load_start`/`load_end` через `date +%s` (секунды,
  стенное время), `drain_node.py` — через `time.monotonic()`. Не смешивайте
  источники времени в одной формуле.
- **Сайд-эффект сэмплера.** `sample_cdc.sh` и `collect_node.sh` раз в секунду
  опрашивают сервер и пишут на диск; на коротких окнах это заметная доля
  накладных расходов.
- **Ошибки sysbench.** `--mysql-ignore-errors=1213,1020,1205,1062`
  (1213 — deadlock, 1020 — запись изменилась между чтением и записью,
  1205 — lock wait timeout, 1062 — duplicate) скрывает часть проблем; смотрите `ignored errors` в `sysbench.txt` и строки `CDC_RETRY` в
  `sysbench.txt` (их пишет `workload.lua`). Много ретраев — источник не
  держит нагрузку, а tps не сравним с соседним прогоном.
- **Фикстура не в binlog.** `workload.lua` переопределяет `create_table` и
  делает `SET SESSION sql_log_bin=0` — подготовка данных не попадает в
  binlog. Это правильно для чистоты CDC, но означает, что данные на реплику
  приходят только через snapshot; сравнение «до/после» без snapshot
  бессмысленно.
- **Счётное поле — транзакции, а не запросы.** tps берётся из строки
  `transactions:`, qps — из `queries:`; в `workload.lua` на транзакцию
  несколько запросов, поэтому tps и qps нельзя подставлять друг вместо
  друга.
- **`summary.json` не всё показывает.** `parse_cdc` в `summarize.py`
  приводит значения к `int` и отбрасывает нечисловые, поэтому `cdc.states`
  всегда пустой, а `Duckdb_cdc_error` в summary не попадает. Состояние
  смотрите в `cdc.raw`/`cdc_status.txt`.

## 8. Что нельзя сравнивать напрямую

| С чем | Почему |
|---|---|
| локальные числа и AWS-числа из `docs/CDC_APPLY_SPEED_AWS_PLAN.md` (drain 63–66k на m7g.2xlarge/gp3 и 98,5k на быстром x86; потолок источника ~5–6k и ~41k; paced 52–63k) | разное железо, диск, число vCPU, фикстура (8×10M на AWS против 8×100k локально) и отсутствие лимитов у контейнеров |
| `docs/cdc-apply-speed-changes.md` | этого файла **нет в репозитории**: на него ссылается план (раздел 1) как на документ ветки движка. Его выводы и рекомендованные настройки уже перенесены в defaults роли `cdc_plugin`, но как артефакт репозитория он не существует — не цитируйте его как источник |
| сборки с разным plugin API | `ha_duckdb.so` из пакета 2.0.1 и `duckdb_cdc.so` из ветки могут не сойтись; сравнивать имеет смысл только пары из одного дерева (`analytics-pair`). Номер API в репозитории нигде не назван — есть только упоминание переменной `DUCKDB_PLUGIN_API_VERSION` в комментарии `local/images/mariadb/Dockerfile` |
| разные версии MariaDB | `ansible/group_vars/all.yml`: 13.2.1 — единственная версия, к которой привязаны плагин и прошлые замеры; 12.3.4 — демо-запасной вариант, и его надо выбирать явно |
| Debug/RelWithDebInfo/Release сборки `.so` | разница в разы, а не в проценты |
| `run` (чистый OLTP) и `live` (OLTP + отчёты) | в `live` другой профиль конкуренции; `run` измеряет только источник/прокси |
| `paced` и `live` | разные смеси записи (`rowupd.lua` против полного `workload.lua`) и разные знаменатели |
| `drain` на одной машине (`drain.py` из ветки движка ставит источник и реплику на один хост) и `drain` на двух инстансах | конкуренция за ядра и диск меняет картину |
| ProxySQL через loopback/контейнерную сеть и через сеть AWS | сетевая задержка хопа и MTU; локально это доли миллисекунды |
| arm64 и x86 | разное железо и часто разные сборки `.so` |

Отдельно: локальные числа годятся для **корректности, регрессий и формы
кривой**, но не для отчёта о производительности. Это же сказано в
`docs/infra-review.md` (раздел 8.6): «локально — корректность и регрессии,
AWS — цифры для отчёта».

## 9. Метрика, источник, формула

| Метрика | Откуда | Как считается |
|---|---|---|
| tps / qps источника | `sysbench.txt` | строки `transactions: N (X per sec)` и `queries: N (X per sec)`; `summarize.py` берёт первое вхождение |
| латентность OLTP | `sysbench.txt` | `avg`, `95th percentile`, `max` из блока `Latency (ms)`; `--percentile=95` задан в `run.yml`/`live.yml` |
| ошибки/ретраи | `sysbench.txt` | `ignored errors: N` и строки `CDC_RETRY sql_errno=` из `workload.lua` |
| латентность отчёта | `q.N` | `ms` из `Q ok\|error <ms> <epoch>`; в `summarize.py` — `runs`, `errors`, `mean_ms`, `p95_ms` (индекс `int(n*0.95)-1`), `max_ms` |
| скорость применения | `cdc.raw` / `cdc_status.txt` | `(applied_end - applied_start) / (t_end - t_start)`; в `summary.json` — `cdc.counters.Duckdb_cdc_applied.per_sec` |
| скорость чтения binlog | там же | то же для `Duckdb_cdc_received` |
| очередь | там же | `Duckdb_cdc_pending_records` (длина) и `Duckdb_cdc_pending_bytes` (объём) |
| возраст данных | `pending_records` / темп источника | `age = pending_records / source_tps`; метод — `deploy/cdc2_age.py` (mean/p50/p99/max) и `deploy/cdcas_analyze.py` (mean/p95/max). Приближение: в числителе записи, в знаменателе транзакции |
| наклон очереди | ряд `pending_records` | МНК-наклон `pending_slope_per_s` (`deploy/cdcas_analyze.py`); положительный — применение не успевает |
| самая длинная пауза | ряд `applied` | длиннейшая серия одинаковых значений; шаг `0,5 с` в `drain_node.py`, `1 с` в анализаторах |
| CPU на запись | `drain_node.py` | `(utime+stime mariadbd) / records * 1e6` мкс |
| загрузка CPU | `collect`: `collect.out` (блок `mpstat`) | `100 - idle` по строке `all`; усреднение по окну (`cdcas_analyze.py` умеет считать mean/p95 и по узлам) |
| CPU по потокам | `collect`: `collect.out` (блок `pidstat -t`) | средний CPU на `tid`/имя потока, топ-4 (`cdcas_analyze.py`) |
| RSS | `collect`: `cdc_status.txt` | `VmRSS` из `/proc/<pid>/status`, кБ → ГБ |
| размер БД и WAL | `collect`: `cdc_status.txt` | `stat -c %s` файлов `/var/lib/mysql/__duckdb.db` и `.wal` |
| компакции/checkpoint'ы | `Duckdb_cdc_compactions`, `Duckdb_cdc_background_checkpoints` | разность за окно; длительности — `*_max_*_us` / 1e6 |
| маршрутизация ProxySQL | `stats_mysql_query_digest`, `runtime_mysql_query_rules` | `hostgroup`, `digest_text`, `count_star`; отдельно `runtime_mysql_servers` — что hostgroup 30 существует |
| стоимость прокси/правила/хопа | производные | формулы из раздела 5; всегда подписывать как «производная от A…E», а не как измерение |
| состояние CDC | `Duckdb_cdc_state`, `Duckdb_cdc_error` | `RUNNING`/`STOPPED`/`ERROR`; любой `ERROR` обнуляет прогон |

Не все счётчики существуют в каждой сборке: в текущих ролях используются
перечисленные выше; legacy-скрипты знают ещё `Duckdb_cdc_apply_lag_seconds`,
`Duckdb_cdc_pending_age_seconds`, `Duckdb_cdc_committer_*`, которых может не
быть в вашей сборке. Перед использованием — `SHOW GLOBAL STATUS LIKE
'Duckdb_cdc_%'` на живом стенде.

## 10. Правила публикации

1. Каждое число — медиана и размах по n прогонам, с окном и подписанной
   конфигурацией из раздела 6. Одиночные значения — только в приложении.
2. Отделяйте измеренное от вычисленного: tps и латентность измерены,
   «оверхед прокси» и «возраст данных» — производные, у них есть формула.
3. Указывайте каталог сырых данных (`results/<label>`, `collect/<label>`) —
   без него число не проверить.
4. Прогон с `Duckdb_cdc_state=ERROR` или с расхождением `COUNT(*)` в отчёт не
   идёт; сначала чинится стенд.
5. Отрицательный результат — тоже результат: «на темпе T очередь растёт»
   ценнее, чем отсутствие цифры.
6. Не переносите цифры между стендами, версиями и сборками: раздел 8 —
   список запретов, а не пожеланий.
