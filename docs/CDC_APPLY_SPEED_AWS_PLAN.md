# CDC apply speed (ветка cdc-apply-speed): план замеров на AWS

Ветка: `drrtuy/fancy-duckdb-engine` `cdc-apply-speed`, локально `~/fancy-duckdb-engine`, на момент плана HEAD `c1669d2` (2026-12-06).

> **Статус документа (2026-12-14).** Это план по состоянию ветки на 2026-12-06;
> с тех пор ветка ушла вперёд (на 2026-12-14 — HEAD `f32fc83`, «release
> 2.0.1-3 for plugin API 10»), поэтому версии и номера API ниже читайте как
> исторические. Ссылки ведут в **дерево движка**, а не в этот репозиторий:
> `docs/cdc-speed-plan.md` и `docs/cdc-apply-speed-changes.md` лежат в
> `~/fancy-duckdb-engine/docs/` (ветка `cdc-apply-speed`) и в
> `cdc-bench-infra` отсутствуют — не цитируйте их как документы этого
> репозитория (то же сказано в [bench-methodology.md](bench-methodology.md),
> §8). Перенесённые к нам документы — [bench-methodology.md](bench-methodology.md)
> и [local-stand.md](local-stand.md).

## 1. Что нашла разведка

### Код развертывания
- **Ansible** `perf_comparsion_scrpts/ansible/htap_duck/` (site.yml, site_ready.yml, инвентарь по тегу `cluster: htap-duck`).
  Это старая схема из статьи: родная репликация (CHANGE MASTER), сервер MariaDB собирается из исходников 11.4.
  Для CDC-плагина он не подходит без переделки. Из него можно взять OS-базу (perf, core dumps) и установку ProxySQL.
- **CDC-кластеры разворачивались bash-скриптами**, а не Ansible: `perf_comparsion_scrpts/deploy/cdc2_01_setup.sh` .. `cdc2_05_enable.sh` + `cdc2_lib.sh`
  (база, источник с TLS, реплика, sysbench prepare, снимок через mariadb-dump, включение CDC).
  Живы только скрипты кластера 2. Скриптов `cdc4_*`, `cdc3_*`, `cdc_lib.sh`, `cdc*_drain_session.sh`, `cdc_ckpt_queryloop.sh`,
  `rss_guard.sh`, `cdc2_chain_provision.sh` на диске больше нет (из `cdc2_*96*` остался только `cdc2_metrics96.py`).
  Остались: `cdc2_oc_drain.sh`, `cdc2_oc_drain_node.sh`, `cdc2_ckl_drain_kmb.sh`, `cdc_drain_node_fancy_kmb.sh` (умеет пару `ha_duckdb.so` + `duckdb_cdc.so`, флаг `pair`),
  и скрипты HTAP-замера в `~/bench-artifacts/cdc-limits/pr17_htap/scripts/` (run.sh, lag.sh, collect.sh, analyze.py, final_check.sh).
  Все эти файлы и `infra/cdc-limits/main.tf` не закоммичены в git.
- **Terraform** `perf_comparsion_scrpts/infra/cdc-limits/main.tf`: SG + N машин из `nodes` в tfvars.
  Воркспейсы htap-cdc, -cdc2, -cdc3, -cdc4, -cdc-pr17, -cdcbuild есть, все пустые (0 ресурсов), в AWS машин htap/cdc нет.
  Ловушка: `.terraform/environment` = `htap-cdc-pr17`, всегда задавать `TF_WORKSPACE`.
  `ssh_cidrs` по умолчанию = 18.185.171.246/32 (текущий IP управляющего хоста, проверено), ключ `orthus-bench-20260728T1639Z` существует.

### Готовые формы кластеров (tfvars)
| Имя | Источник | Реплика | Клиент | Что на нем мерили |
|---|---|---|---|---|
| `cdc-limits4-arm.tfvars` (htap-cdc4), железо статьи | m7g.2xlarge, gp3 200 GB 3000/125 | m7g.2xlarge, gp3 200 GB 3000/125 | m7g.xlarge, 40 GB | источник держит ~5-6k tx/s (упор в 3000 IOPS); drain 63-66k; стоп при компакции 15-26 с |
| `cdc-limits2.tfvars` (htap-cdc2) | m7i.8xlarge, 500 GB 16000/1000 (для saturation ресайз в m7i.24xlarge) | r7i.2xlarge, потом r7a.2xlarge (меняли tfvars) | m7i.4xlarge (для 41k: m7i.8xlarge) | drain 98.5k; live потолок источника ~41k; paced replay 52-63k; q1: 41k + запросы, реплика 94 % CPU |
| `cdc-build.tfvars` (htap-cdcbuild) | c7i.8xlarge, 300 GB | | | сборка плагина x86 |

### Что изменилось в ветке и влияет на развертывание
- Сервер должен быть ровно **MariaDB 13.2.1** (ветка мерилась на 13.2.1; фикс утечки трогает внутренности сервера, плагин не грузится на другой версии или сборке). Старые скрипты ставят 11.4.14, это надо менять.
  В архиве MariaDB для 13.2.1 noble есть `mariadb-server`, `mariadb-test`, `libmariadbd-dev`, `libmariadb-dev` для amd64 и arm64 (проверено).
- Плагин теперь **два модуля**: `ha_duckdb.so` и `duckdb_cdc.so` (на момент
  плана — версия 2.0.2, API 8, проверяют друг друга; на 2026-12-14 ветка
  `cdc-apply-speed` даёт `VERSIONS` = `2.0.1-3` и
  `DUCKDB_PLUGIN_API_VERSION 10U`, то есть `2.0.1-3;duckdb-api=10` — см.
  [local/README.md](../local/README.md), «Какие версии должны совпадать»).
  CDC грузится `plugin-load-add=DUCKDB_CDC=duckdb_cdc.so`. Пакета в CI под эту ветку нет, собираем сами: `./build.sh -D`, затем `./build.sh -t RelWithDebInfo -c` (собирает оба), SDK = 13.2.1 из того же репозитория, что и сервер.
- Подмодули `third_parties/duckdb` (8d78114e, DuckDB 2.0.1) и `duckdb-quack` в локальном checkout не инициализированы, перед сборкой `git submodule update --init`. Репозиторий приватный: исходники везем на хост сборки rsync с управляющего хоста, не git clone.
- Рекомендованные настройки CDC (из `docs/cdc-apply-speed-changes.md` — дерево движка, не этот репозиторий): inject_workers 4, apply_pipeline ON, apply_accumulate ON, native_decode ON, checkpoint_wal_bytes 256 MiB,
  checkpoint_threshold 16 GiB, vacuum_swap ON, vacuum_every 4, batch_bytes 32 MiB, batch_timeout_ms 200, disabled_compression dict_fsst,fsst, vacuum_online ON на медленном диске.
- `drain.py` (`mysql-test/duckdb/speed-bench/`) запускает источник и реплику **на одной машине** (порты 25591/25592), берет `build/ha_duckdb.so` и `build-cdc/duckdb_cdc.so`,
  варианты задаются `name|engine.so|cdc.so|flags`. Режимы: `prepare`, `drain`, `live`, `threads` (live + агрегации + список `duckdb_max_threads`).
  Нужны sysbench 1.0.20 и TLS-сертификаты из `mariadb-test` (`/usr/share/mariadb/mariadb-test/std_data`).

## 2. Что разворачиваем

Три стенда, независимые, могут работать параллельно (на каждом свой лок, ничего не гоняем вдвоем на одном стенде).

| Стенд | Воркспейс / tfvars | Машины | Зачем |
|---|---|---|---|
| **S1: одна машина под drain.py** | `htap-cdc-as1` / новый `cdc-as1.tfvars` | `bench`: m7i.8xlarge (32 vCPU), gp3 200 GB **3000 IOPS / 125 MB/s** | сборка x86 и эксперимент 1 (шаги 2 и 4): медленный диск + больше ядер, ровно как требует док |
| **S2: железо статьи, arm64** | `htap-cdc4` / `cdc-limits4-arm.tfvars` (как есть) | src m7g.2xlarge, rep m7g.2xlarge (сборка arm на нем как c7g.8xlarge, потом ресайз), cli m7g.xlarge, все gp3 3000/125 | эксперименты 2, 4, 5 на медленном диске; сравнение с прошлыми цифрами кластера 4 |
| **S3: быстрый x86** | `htap-cdc2` / `cdc-limits2.tfvars` с rep r7a.2xlarge | src m7i.8xlarge (на saturation ресайз в m7i.24xlarge), rep r7a.2xlarge, cli m7i.4xlarge (на saturation m7i.8xlarge) | эксперименты 2, 3, 4, 5 на быстром диске; saturation |

Сборка x86 делается на S1 (там тот же 13.2.1 SDK), отдельный build-хост не нужен. arm-сборка на реплике S2, как в прошлый раз.

## 3. Шаги

### Шаг 0. Подготовка (на управляющем хосте, ничего платного)
1. `cd ~/fancy-duckdb-engine && git submodule update --init` (DuckDB 8d78114e, quack 3bc63c01).
2. Скопировать `deploy/cdc2_0*.sh` + `cdc2_lib.sh` в новый набор `deploy/cdcas_*` (cdc2 не править), изменения:
   - репозиторий `archive.mariadb.org/mariadb-13.2.1`, ставить `mariadb-server mariadb-test` и для сборки `libmariadbd-dev libmariadb-dev zlib1g-dev`;
   - вместо `apt-get install ./mariadb-plugin-duckdb-*.deb` положить `ha_duckdb.so`, `duckdb_cdc.so` и `duckdb.cnf` движка из ветки;
   - `z90-duckdb-cdc.cnf`: `plugin-load-add=DUCKDB_CDC=duckdb_cdc.so` + рекомендованные настройки выше (vacuum_online ON только на S2);
   - IP из `terraform output` в `cdcas_lib.sh` (свой для S2 и S3), отдельные локи;
   - на клиенте `--rand-seed=$(date +%s)` (дефект фиксированного seed из `DRAIN_HARNESS.md`).
3. Восстановить из `pr17_htap/scripts/` сбор метрик: `collect.sh` (mpstat, iostat, pidstat -t, RSS), `lag.sh` (Duckdb_cdc_* раз в 1 с), `analyze.py`, сверку sha256 всех 8 таблиц (`final_check.sh`).
4. Написать раннер drain-сессии под пару .so на основе `cdc2_oc_drain.sh` + `cdc_drain_node_fancy_kmb.sh` (флаг `pair`): бэклог при `duckdb_cdc_apply_hold=ON`, копия datadir, N прогонов с восстановлением, сверка.
5. На управляющем хосте 56 ГБ свободно (89 % занято): перед стартом освободить хотя бы до 100 ГБ, сырые данные класть в `~/bench-artifacts/cdc-limits/apply_speed/`.

### Шаг 1. S1: сборка и шаги 2 и 4 (решение уже принято в доке: нет эффекта = удаляем)
1. `TF_WORKSPACE=htap-cdc-as1 terraform apply -var-file=cdc-as1.tfvars`.
2. Поставить MariaDB 13.2.1 (server, test, SDK), sysbench 1.0.20; rsync исходников; `./build.sh -D`; собрать 5 вариантов (каждый в своей build-dir, DuckDB-библиотеку переиспользовать):
   `c1669d2` (HEAD), `10edacc^`, `10edacc` (шаг 2, zlib CRC32), `5322e30^`, `5322e30` (шаг 4, spool mutex). Записать sha256 всех .so.
3. `drain.py prepare` на стандартной фикстуре (8 x 200 000, бэклог 1.11M tx, как в доке) на gp3 3000/125.
4. `drain.py drain --variants 'pre2|..,step2|..' --runs 5` и то же для шага 4; затем `drain.py live --rate 15000` для обеих пар, 5 прогонов вперемешку.
5. Повторить пп. 3-4 с `--cpus 0-15` (16 vCPU, как локальная машина) для сравнения "больше ядер против как локально".
6. Метрики: drain tx/s, CPU мкс на транзакцию, live CPU на транзакцию. Шаг остается, только если выигрыш больше шума одинакового кода (~10 %).
7. Заодно на HEAD: write mix, фикстура DECIMAL (`--decimal-table`), insert-only (`--workload insert`), 5 прогонов, хеши. Это эксперимент 2 на одной машине, для сравнения с таблицей дока.
8. Результат: таблица по вариантам, вывод "оставить / удалить" для шагов 2 и 4.

### Шаг 2. S2 (железо статьи, arm64): числа ветки, долгий прогон, компакция
1. `TF_WORKSPACE=htap-cdc4 terraform apply -var-file=cdc-limits4-arm.tfvars` (реплика сначала c7g.8xlarge для сборки, потом ресайз в m7g.2xlarge и проверка дисков `describe-volumes`, как в CLUSTER4_ARM.md).
2. Развернуть `cdcas_01..05`: источник 13.2.1 с TLS и настройками кластера 4 (buffer pool 20G, redo 4G, io_capacity 2000/3000, group commit 16 / 1000 мкс, P1: flush_neighbors 0), 8 x 10M, снимок, CDC.
3. Гейт: sha256 всех 8 таблиц равны, COUNT = DISTINCT = 10M.
4. Drain: бэклог 3M tx, 3 прогона на HEAD; сравнить с прошлыми 63-66k (cdc-final) на том же железе.
5. Live-лесенка 2000 / 4000 / 5500 (потолок источника ~5-6k): применено, возраст p50/p99, догон, сверка.
6. **Долгий прогон** (эксперимент 4): 5000 tx/s на 30+ минут с компакцией (vacuum_online ON): RSS, рост файлов DuckDB и spool, все паузы > 2 с с причиной (компакция / checkpoint), дрейф возраста данных. Метрики раз в 1 с, в отчете среднее, p95, max.
7. **Большая таблица под нагрузкой** (эксперимент 5): одна таблица источника 20M строк (до лимита `duckdb_cdc_vacuum_max_table_rows` = 20M), живая нагрузка 4000 tx/s, держать снимок читателя на реплике (длинный SELECT в открытой транзакции) через первую компакцию, потом отпустить. Мерить длину паузы swap, падали ли checkpoint'ы, рост WAL, сверка в конце.
8. Сравнение online compaction со старым copy-and-swap: та же лесенка 5000 с `vacuum_online` OFF и ON, по 2 прогона.

### Шаг 3. S3 (быстрый x86): числа ветки, saturation, длинный прогон
1. `TF_WORKSPACE=htap-cdc2 terraform apply -var-file=cdc-limits2-r7a.tfvars`.
2. Развернуть `cdcas_01..05` (источник как в кластере 2: buffer pool 64G, redo 8G, io 8000/16000, group commit 16 / 1000 мкс).
3. Drain 4M tx, 3 прогона на HEAD: сравнить с 98.5k (cdc-final) на r7a.2xlarge.
4. Live-лесенка 10k / 20k / 30k / 40k без запросов.
5. **Saturation** (эксперимент 3, случай коллеги 100k -> 50k):
   - ресайз источника в m7i.24xlarge и клиента в m7i.8xlarge, рецепт источника из FINAL_REPORT 5.1 (pool-of-threads, thread_pool_size 48, binlog_gtid_index OFF, 24 sysbench x 32 потока);
   - live 40k рядом с 2 и 4 потоками агрегации на реплике (R1/R2/R3 из статьи или запрос из q1), `duckdb_max_threads` = 0, 7, 6 (8 vCPU реплики), по 2 прогона, порядок вперемешку;
   - paced replay через `duckdb_cdc_reader_max_tps` 60k / 80k / 100k с теми же агрегациями (на кластере 2 paced replay работал, локально нет);
   - отчет: применено, возраст p50/p99, время запросов, CPU реплики и самого занятого потока, все как отношение к `max_threads=0` в том же заходе.
6. Долгий прогон 30+ мин на 30k (или 80 % от найденного потолка) с компакцией, как на S2.
7. Компакция большой таблицы (как шаг 2 п. 7) под нагрузкой 20k.

### Шаг 4. Отчет и уборка
1. Сводный отчет `~/bench-artifacts/cdc-limits/apply_speed/REPORT.md`: таблицы по экспериментам, вывод по шагам 2 и 4, цифры ветки на AWS против таблицы дока, saturation, долгий прогон, компакция. В тексте каждой цифры: среднее/медиана/p95 и окно.
2. Сырые данные и использованные скрипты сохранить, потом решение по стендам за тобой (не гасим без твоего слова).

## 3a. Сокращения (требование пользователя 2026-12-07: без многочасовых серий, быстрее, но без потери качества)
- Три стенда работают одновременно: S1 (шаги 2 и 4 и фикстуры), S2 и S3 идут параллельно, на каждом свой лок.
- Повторы: 3 прогона вперемешку вместо 5 там, где разброс одинакового кода уже известен (drain: CV 1.2 %, `DRAIN_HARNESS.md`). Для шагов 2 и 4 остаются 5 прогонов: эффект ищется на уровне шума ~10 %.
- Не делаем: повтор шагов 2 и 4 на 16 vCPU (достаточно 32 vCPU + медленный диск), лесенки live ниже 4000 tx/s, второй прогон с `vacuum_online` OFF на S3, сравнение online compaction со старым copy-and-swap на S3 (одного S2 хватает: медленный диск был единственным местом сравнения).
- Долгий прогон: один на S2 и один на S3, 30 минут каждый, одновременно, вместо серий по часу. Компакция большой таблицы: один прогон на стенд, совмещаем с долгим прогоном, а не отдельно.
- Saturation: по 2 прогона на каждую из трех установок `duckdb_max_threads` (0, cores-1, cores-2), без 4 потоков агрегации на первом заходе; 4 потока только если на 2 реплика не насыщена.

## 4. Нужно твое подтверждение
- Создание трех стендов: S1 (1 x m7i.8xlarge), S2 (3 x m7g/c7g, железо статьи), S3 (m7i.8xlarge -> m7i.24xlarge, r7a.2xlarge, m7i.4xlarge -> m7i.8xlarge). Все on-demand, us-east-1c.
- Что делать с выводом по шагам 2 и 4: код ветки не наш (drrtuy), удаление коммитов на его ветке без его согласия не делаем; в отчет идет рекомендация.

## 5. Не проверено
- Соберется ли ветка на 13.2.1 SDK из архива MariaDB на arm64 (локально собирали на x86).
- Работает ли `drain.py` на AWS как есть (жестко заданы `/usr/sbin/mariadbd` и пути к `build/`, ожидает запуск из корня checkout).
- Даст ли источник m7g.2xlarge на 13.2.1 те же ~5-6k, что на 11.4.14.
