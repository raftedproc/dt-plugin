# Ревизия инфраструктуры `cdc-bench-infra`

**Ревизия:** ветка `infra/rework`, коммит `28cbcee` (initial import), 135 файлов в git.
**Дата анализа:** 2026-12-13.
**Что это:** анализ существующего стенда перед переписыванием на Terraform-модули + Ansible-роли + `local/`. Ничего не удалялось, не переписывалось и не запускалось; создан только этот файл.

> Важно: пока шёл анализ, репозиторий уже перестраивали другие агенты. В рабочем дереве `terraform/main.tf` удалён, а tfvars перенесены в `terraform/envs/...` (staged, не закоммичено). Этот отчёт описывает **состояние коммита `28cbcee`** — именно его ревизовали; в разделе 4 отмечено, что из legacy-структуры куда переезжает.

## 0. Как читать отчёт

Статусы скриптов:

| Статус | Значение |
|---|---|
| **живой** | Логику можно взять в Ansible/локальный стенд после замены хостов, секретов и путей; версия MariaDB/плагина соответствует цели или не влияет |
| **устаревший** | Работает только на старом стенде: MariaDB 11.4.14, один `ha_duckdb.so`, старые IP/пути; для 13.2.1 и пары `.so` не годится |
| **сломан** | Ссылается на отсутствующий файл или содержит синтаксическую ошибку; в текущем виде не запускается |
| **одноразовый / chaos** | Опасный эксперимент (kill -9, `rm -rf` datadir, tmpfs); допустим только на одноразовом стенде и только вручную |
| **дубль** | Повторяет другой файл почти построчно; оставить один параметризованный вариант |

Термины: **par** — пара модулей `ha_duckdb.so` + `duckdb_cdc.so`; **stand** — кластер src/rep/cli; **CKL** — серия экспериментов compaction-kill (по именам скриптов); **pr17** — повторение статьи DBTrail/ProxySQL.

## 1. Короткий вывод

1. **AWS-стенд восстановим, локального стенда в репозитории нет.** Для AWS есть 20 tfvars, `cdcas_deploy.sh` (13.2.1 + par + CDC), `cdcart_deploy.sh` (статья), `measure/` (HTAP, threads, CH-benCH). Для homelab нет ничего: ни `ansible/`, ни `local/`, ни compose, ни Dockerfile, ни одного скрипта, который поднимает стенд без ssh на AWS-хосты.
2. **Рабочая версия — только `cdcas_*` и `cdcart_deploy.sh`.** Все 24 файла `cdc2_*`/`cdc_drain_*` — стенд кластера 2 на MariaDB 11.4.14 с одним `.deb`-плагином; для 13.2.1 их надо переписывать, а не переиспользовать.
3. **Пять ссылок ведут на отсутствующие файлы**, ещё пять отсутствующих артефактов (`duckdb.cnf`, `env.sh`, `hosts_*.json`, `secrets.env`, `so_*`) нужны для запуска: см. 3.4.
4. **`libatomic1` не ставит ни один скрипт** — без него `ha_duckdb.so` не грузится; это блокер любого стенда, включая локальный.
5. **`cdcas_deploy.sh` не устанавливает MariaDB** и не вызывает `cdcas_s1_base.sh`; установка сервера 13.2.1 — отдельный ручной шаг. `cdcart_deploy.sh` не ставит ни MariaDB, ни sysbench, а ProxySQL качает только `arm64`.
6. **48 файлов в deploy — это 41 `.sh`, 5 `.py`, 2 `.lua`**, а не 48 bash-скриптов. Из них 7 пар почти точных дублей (плюс 18 точных дублей в `measure/`, см. 5.5).
7. **20 tfvars — это 12 кластеров, 4 полных дубля и несколько почти-дублей**; три формы делят workspace `htap-as2`, четыре — `htap-cdc2`. `main.tf` содержит захардкоженный backend-путь, `ssh_cidrs` одного IP, `key_name` и AMI; как модуль он не годится.
8. **Замеры в основном уже сняты** (подтверждение — docs движка: live ~80k tx/s, drain ~120k, статья DBTrail повторена, CH-benCH, часовой прогон, online compaction). В репозитории нет ни сырых данных, ни `REPORT.md`; часть плана (A/B шагов 2/4 на S1, точная saturation-лесенка, большая таблица 20M) в infra-скриптах не подтверждена.
9. **Статья DBTrail воспроизводится частично:** железо, ProxySQL 3.1.12, 8×10M, 400 tps, R1/R2/R3 и `match_pattern` совпадают; нет самого DBTrail, hop-теста, hostgroup 20 и согласованного пароля `monitor`; наш аналог — CDC-плагин вместо нативной репликации.
10. **Опасное наследие:** фиксированные seed (42299, 777), отсутствие локов во всех `cdcas_*` драйверах, `rm -rf /var/lib/mysql` с единственной копией в `/srv`, `kill -9` в chaos-скриптах, bind-mount datadir источника в `/dev/shm`. Всё это перечислено в разделе 11 с рекомендациями.

## 2. Метод и границы

| Что | Сколько | Как смотрели |
|---|---|---|
| `deploy/` | 48 файлов (41 `.sh`, 5 `.py`, 2 `.lua`) | прочитаны целиком, построена таблица, посчитаны дубли (Jaccard по токенам), проверены ссылки на соседние файлы |
| `terraform/` | `main.tf` (181 строка) + 20 tfvars | прочитаны целиком, сверены машины/AMI/workspace, отмечены дефекты с номерами строк |
| `measure/` | 64 файла в 3 каталогах | прочитаны целиком, сгруппированы, найдены точные дубли |
| `docs/` | 1 файл, 121 строка | прочитан; сопоставлен с docs движка в локальном checkout |
| Git | 1 коммит, 135 tracked files, ветки `main` и `infra/rework` на одном коммите | `git log`, `git ls-files`, `git status` |

Внешние источники для раздела 6: процедура статьи DBTrail ([docs/benchmarks/htap-mariadb-proxysql.md](https://github.com/dbtrail/dbtrail/blob/main/docs/benchmarks/htap-mariadb-proxysql.md)), анонс ([proxysql.com](https://proxysql.com/blog/htap-mariadb-proxysql)) и повторный замер ([proxysql.com](https://proxysql.com/blog/mariadb-htap-measured-again)).

Ограничения:

- в AWS не ходили, `terraform apply/plan` не запускали, скрипты не исполняли (правила задачи);
- `terraform validate` не делали: `main.tf` на момент проверки уже удалён другим агентом, а провайдеры требуют `init`;
- сырые результаты замеров лежат на прежнем AWS-хосте в `~/bench-artifacts/cdc-limits/`, в репозиторий не попали; выводы о снятых замерах — по docs движка и по плану, а не по сырым данным;
- homelab-сервер с этой машины недоступен, старый Ansible искали только на локальных дисках (раздел 9).

## 3. deploy/: карта 48 файлов

### 3.1 Семейства

| Семейство | Файлов | Версия и схема | Назначение | Вердикт |
|---|---|---|---|---|
| `cdc2_*` + `cdc_drain_node_fancy_kmb.sh` | 24 | MariaDB **11.4.14**, один `ha_duckdb.so` из `.deb`, ssh по IP из `cdc2_lib.sh` | кластер 2: deploy, drain/live-лесенки, compaction, kill-тесты | **устарело** целиком; годятся только идеи snapshot/gate/анализа |
| `cdcas_*` | 23 | ставит **13.2.1** только `cdcas_s1_base.sh`; par `.so`; стенды as2/as3; хосты из `hosts_$STAND.json` | замеры apply speed: live/drain/paced/source-only/collect | **живые**, но без локов, установки MariaDB и части файлов |
| `cdcart_deploy.sh` | 1 | 13.2.1 + par; статья DBTrail | повтор статьи: source + ProxySQL + DuckDB-реплика + R1/R2/R3 | **живой** и главный для статьи; ARM64-only, MariaDB/sysbench не ставит |

### 3.2 Старый стенд кластера 2 (`cdc2_*`)

| Файл | Что делает | Статус | Связи, дубли | Захардкожено | Внешние зависимости |
|---|---|---|---|---|---|
| `cdc2_lib.sh` | Переменные стенда, ssh/scp-хелперы, `ssql`/`rsql`, путь лока | устаревший | база для всех `cdc2_*` | 3 public IP (54.167.74.151, 54.80.35.36, 44.201.142.29), 3 private (172.31.x), `A=/home/ubuntu/bench-artifacts/cdc-limits/c2`, `PKG_DIR=/tmp/claude-1000/.../cdcpkg/114`, `cluster2.lock` | ssh, scp |
| `cdc2_01_setup.sh` | Базовый setup трёх хостов: пакеты, репозиторий MariaDB, sysctl, `/srv/cdc` | устаревший | частично `cdcas_s1_base.sh` | репозиторий `11.4.14`, `/srv/cdc`, hostname `cdc-src`, private IP | ssh, apt |
| `cdc2_02_db.sh` | TLS на 30 дней, `source.cnf`, пользователи, установка `mariadb-server` на src и `.deb` плагина на rep | устаревший | `cdcas_deploy.sh` (stages TLS/replica), `cdcart_deploy.sh` | server-id 101, BP 64G, redo 8G, io 8000/16000, max_connections 1000, `/etc/mysql/tls`, `/srv/cdc` | openssl, scp, ssh, apt |
| `cdc2_03_prepare.sh` | Генерит `workload.lua` и `client_env.sh`, запускает sysbench prepare 8×10M | устаревший | `cdcas_deploy.sh` stage prepare, `cdcart_deploy.sh` | 8 таблиц, 10M строк, threads 8, **seed 42299** (строка 25), `/srv/cdc`, БД `cdc_bench` | sysbench |
| `cdc2_04_snapshot.sh` | Ждёт 5 с стабильный binlog, пишет позицию, создаёт DuckDB-таблицы из `SHOW CREATE TABLE`, dump/load 8 таблиц | живой | snapshot в `cdcas_deploy.sh`, `cdcart_deploy.sh`, `resnap.sh` | 8 таблиц, `/srv/cdc`, `sbtestN`, ожидание 5 с | mariadb-dump, mysql, ssh, scp |
| `cdc2_05_enable.sh` | `z90-duckdb-cdc.cnf` со старым `plugin-load-add=DUCKDB_CDC=ha_duckdb.so`, spool 8G, batch 32M, restart и проверка | устаревший | enable в `cdcas_deploy.sh`, `cdcart_deploy.sh` | server-id 112405, stream `cdc-limits`, БД `cdc_bench`, spool 8G, batch 32M, `/var/lib/mysql/duckdb_cdc` | ssh, systemctl |
| `cdc2_05_ladder_v4.sh` | Live-лесенка: restart, catch-up, сбор метрик, sysbench с `--rate`, ожидание drain, sha-гейт | сломан | нет | 8 таблиц, `/srv/cdc`, `cdc_bench`, **seed = rate** (строка 85), drain 1200 с | sysbench, ssh, scp + **нет** `cdc_node_collect.sh` |
| `cdc2_age.py` | Считает возраст данных по `probe_1s.txt`, `timing.txt`, `source_rate.txt` | живой | только анализ | формат каталога `rate_*` | python3 |
| `cdc2_ckl_analyze2.py` | Разбор `samples.txt`: WAL, размер БД, CPU, возраст, longest stop, position compaction | живой | анализ CKL-сессий | поля `samples.txt`, `timing.txt`, `source_rate.txt` | python3 |
| `cdc2_ckl_drain_kmb.sh` | Drain-сессия: `apply_hold`, заливка N tx, снимок datadir, прогон node по spec, гейт | устаревший | 99 % совпадает с `cdc2_oc_drain.sh` | N=3M, **seed 777** (строка 69), `/srv/cdc`, spec-формат | sysbench, ssh, python3 + **нет** `cdc_drain_analyze.py` |
| `cdc2_ckl_node2.sh` | Сэмплер реплики раз в 1 с: `Duckdb_cdc_*`, WAL/DB, CPU, `pos_rows` | живой | `collect`-роль | `/var/lib/mysql`, `_duckdb_cdc.checkpoints` | mariadb, stat, `/proc` |
| `cdc2_ckl_session2.sh` | Live-сессия с reader-снимком, killer-фазой, spec engine+cdc+flags, гейт | одноразовый/chaos | пересекается с `cdc2_final_live3.sh` | rate 25k, 210 с, `/srv/cdc` | sysbench, scp, python3, flock |
| `cdc2_final_live3.sh` | Обвязка live: подмена плагина, probe 1 с, query loop, killer, вызов лесенки | сломан | нет | `zzz-par.cnf`, `/srv/cdc`, label | ssh, scp, flock + **нет** `cdc2_05_ladder_mp.sh`, `cdc_ckpt_queryloop.sh` |
| `cdc2_gate.sh` | sha256 всех 8 таблиц на src и rep, `diff` | живой | дублируется блоками в лесенках и `cdcas_*` | 8 таблиц, чанки по 1M, параллелизм 4/2 | mysql, sha256sum |
| `cdc2_ins.lua` | Insert-only lua для sysbench | устаревший | нет | таблицы `sbtest9..12` при `t=9+uniform(0,3)` — при 8 таблицах это баг; id до 2e9 | sysbench |
| `cdc2_killer.sh` | Случайный `kill -9 mariadbd` каждые 25–65 с, restart, включение CDC | одноразовый/chaos | идея повторена в `killer_flush` и node-скриптах | интервал 25–65 с | kill, systemctl |
| `cdc2_killer_flush.sh` | `kill -9` в фазе `FLUSHING` при batches >= N | одноразовый/chaos | пересекается с `killer.sh` | 20–40 с, ожидание 120 с, 3 kill | kill, systemctl |
| `cdc2_metrics96.py` | Анализ mpstat/iostat/pidstat/RSS/probe за окно | живой, с правкой | `cdcas_analyze.py` частично | диск `nvme0n1`, раскладка `src/rep`, имена файлов | python3 |
| `cdc2_oc_drain.sh` | Drain с online compaction: hold/fill/snapshot/node/spec/гейт | устаревший | 99 % совпадает с `cdc2_ckl_drain_kmb.sh` | N=3M, seed 777, `/srv/cdc` | sysbench, ssh, python3 + **нет** `cdc_drain_analyze.py` |
| `cdc2_oc_drain_node.sh` | Node: удаляет datadir, восстанавливает снимок, tmpfs 24G, подмена пары `.so`, perf/strace, kill-ветки | одноразовый/chaos | 91 % совпадает с `cdc_drain_node_fancy_kmb.sh` | `/var/lib/mysql`, tmpfs 24G, `zz-drain-extra.cnf`, `drain_snap` | perf, strace, pidstat, iostat, mpstat, mount, kill |
| `cdc2_oc_probe3.sh` | Фрагментирует таблицы, ждёт N компакций, строит WAL-summary | сломан | нет | FRAG «1 2», rate 5000, 420 с, 40 раундов | sysbench, ssh, python3 + **нет** `cdc2_oc_node.sh` |
| `cdc2_restore_baseline.sh` | Возвращает baseline-плагин и конфиг из `/srv/cdc`, удаляет `duckdb_cdc.so`, ждёт catch-up | одноразовый | нет | `ha_duckdb_before_rowid.so`, `zzz-par_before_rowid.cnf` | ssh, systemctl, flock |
| `cdc2_source_max.sh` | Матрица saturation источника: 4/8 процессов × 32–128 потоков по 90 с | живой | пересекается с `cdcas_srconly*` | матрица 4×32, 4×64, 4×128, 8×64, 8×128; 90 с; seed 4242+i | sysbench, ssh, flock |
| `cdc_drain_node_fancy_kmb.sh` | Node-вариант без `db_bytes` и konline-ветки | одноразовый/chaos | 91 % дубль `cdc2_oc_drain_node.sh` | `/var/lib/mysql`, tmpfs 24G, `drain_snap` | perf, strace, pidstat, iostat, mpstat, mount, kill |

### 3.3 Новый стенд apply speed (`cdcas_*`) и статья (`cdcart_*`)

| Файл | Что делает | Статус | Связи, дубли | Захардкожено | Внешние зависимости |
|---|---|---|---|---|---|
| `cdcart_deploy.sh` | Deploy статьи: source (sbtest, app/monitor/bench/duckdb_cdc), replica (par `.so`, `duckdb.cnf`), client (mariadb-client, bc, **ProxySQL 3.1.12 arm64**, hostgroups 10/30), prepare, snapshot, enable | живой | использует `$A/scripts/{run,lag,collect}.sh` (лежат в `measure/pr17_htap`) | `proxysql_3.1.12-ubuntu24_arm64.deb` (строки 113–114), `~/fancy-duckdb-engine/duckdb.cnf`, `/srv/as`, `hosts_as2.json`, 8 таблиц, server-id 112405, 16G memory limit, spool 8G, admin/admin | sysbench (не ставит), mariadb-dump, proxysql, openssl, scp |
| `cdcas_analyze.py` | Разбор одного run: meta, sysbench, status-серия, mpstat/pidstat, queries | живой | заменяет `cdc2_metrics96.py` | имена `meta.txt`, `status.txt`, `rep/cdc_status.txt`, `q.*` | python3 |
| `cdcas_collect.sh` | Сэмплеры на ноде: mpstat, iostat, vmstat, pidstat, RSS, статусы | живой, дубль | 86 % с `cdcas_collect2.sh` | `/proc`, `pidof mariadbd` | mpstat, iostat, vmstat, pidstat |
| `cdcas_collect2.sh` | То же + размеры `__duckdb.db` и `.wal` | живой, предпочтительный | дубль `cdcas_collect.sh` | те же | те же |
| `cdcas_deploy.sh` | Deploy as2/as3 по `hosts_$STAND.json`: TLS, source.cnf (binlog-space-limit 150G, buffer pool по стенду), replica (par `.so` + `duckdb.cnf`), prepare 8×10M, snapshot, enable | живой | использует `cdcas_s1_base.sh` (не вызывает), `so_arm`/`so_x86`, `~/fancy-duckdb-engine` | только as2/as3, `/srv/as`, `so_arm`/`so_x86`, server-id 112405, spool 8G, 16G, `cdc-src` в `/etc/hosts` | ssh, scp, python3, sysbench, mariadb-dump; **MariaDB и libatomic1 не ставит** |
| `cdcas_drain_node.py` | Node drain: удаляет datadir, копирует снимок, пишет `z95-drain.cnf`, drop caches, меряет | живой, destructive | вместе с `cdcas_drain_session.sh` | `/srv/as/drain_snap`, `/tmp/z95-drain.cnf`, 3600 с | python3, systemctl |
| `cdcas_drain_session.sh` | Оркестрация drain: catch-up, hold, заливка N tx, снимок, N прогонов | живой, **без лока** | нет | `/srv/as`, threads 128, seed по времени | sysbench, ssh |
| `cdcas_live.sh` | Live-драйвер: сборщики, опционально запросы напрямую на реплику, sysbench `workload.lua`, catch-up | живой, **без лока** | база для `live2..live5` | `/srv/as`, формат `hosts_*.json` | sysbench, ssh |
| `cdcas_live2.sh` | Live + `READER_AT` (долгий читатель на реплике) | дубль | 93 % с `live.sh` | те же | те же |
| `cdcas_live3.sh` | Live2 с `oltp_update_index` | дубль | 99 % с `live2.sh` | те же | те же |
| `cdcas_live4.sh` | Live2 с `rowupd.lua`/`CDC_N` | дубль | 99 % с `live2.sh` | те же | те же |
| `cdcas_live5.sh` | Live4 с `-N` в другом месте команды запроса | дубль | 99 % с `live4.sh` | те же | те же |
| `cdcas_paced.sh` | Paced replay: rep_set, hold, заливка через srconly, release с `reader_max_tps`, сэмплы, запросы | живой, **без лока** | пересекается с `cdcas_drain_session.sh` | `/srv/as`, `$SB_PW` | ssh, python3, bc, tar |
| `cdcas_paced_ui.sh` | Paced с `oltp_update_index` | дубль | 99 % с `paced.sh` | те же | те же |
| `cdcas_rep_set.sh` | Рестарт реплики с доп. cnf, включение CDC, ожидание catch-up | живой | использует `hosts_$STAND.json` | `/etc/mysql/mariadb.conf.d/z96-exp.cnf`, unquoted `$STAND` в python -c | ssh, scp, python3 |
| `cdcas_rep_set2.sh` | WIP-вариант с проверкой позиции | сломан | дубль `rep_set.sh` | двойной вызов `ssh … ssh …`, unquoted `$STAND` | ssh, python3 |
| `cdcas_rowupd.lua` | UPDATE пачкой по `CDC_N` строк за событие | живой | нет | `CDC_N` по умолчанию 10 | sysbench |
| `cdcas_s1_base.sh` | Ставит MariaDB **13.2.1** (server, test, SDK), build-deps, sysbench, gdb, perf, sysctl; выключает сервис | живой | база для всех стендов; не вызывается из deploy | репозиторий `archive.mariadb.org/mariadb-13.2.1`, `/srv/as`, IP аргументом | ssh, apt |
| `cdcas_src_tmpfs.sh` | Переносит datadir источника в `/dev/shm` (bind-mount) и обратно | одноразовый/chaos | нет | `/dev/shm/mysql`, `binlog-space-limit=60G` | rsync, mount, ssh |
| `cdcas_srconly.sh` | Source-only open-loop, mpstat/pidstat, опционально perf | живой, дубль | база для `srconly2..4` | `/srv/as`, список статусов | sysbench, perf, ssh |
| `cdcas_srconly2.sh` | + `DB`/`TBL`/`TSZ` | дубль | 96 % с `srconly.sh` | те же | те же |
| `cdcas_srconly3.sh` | + `--call-graph dwarf` и `perfcg` | дубль | 98 % с `srconly4.sh` | те же | те же |
| `cdcas_srconly4.sh` | + `LUA`/`CDC_N` (умеет rowupd) | дубль, самый общий | база для merge | те же | те же |
| `cdcas_srconly_ui.sh` | Source-only с `oltp_update_index` | дубль | 99 % с `srconly.sh` | те же | те же |

### 3.4 Чего не хватает для запуска

| Кто ссылается | Отсутствует | Последствие |
|---|---|---|
| `cdc2_05_ladder_v4.sh` (строки 12–14) | `cdc_node_collect.sh` | лесенка не стартует |
| `cdc2_final_live3.sh` (строки 32, 37) | `cdc_ckpt_queryloop.sh`, `cdc2_05_ladder_mp.sh` | обвязка не запускается |
| `cdc2_oc_drain.sh:98`, `cdc2_ckl_drain_kmb.sh:98` | `cdc_drain_analyze.py` | прогоны идут, анализ падает |
| `cdc2_oc_probe3.sh:45` | `cdc2_oc_node.sh` | probe не запускается |
| `cdcas_deploy.sh:110`, `cdcart_deploy.sh:88` | `~/fancy-duckdb-engine/duckdb.cnf` | deploy реплики падает на scp; файл в `.gitignore` (`*.cnf`) |
| все `cdcas_*` | `hosts_$STAND.json`, `env.sh`, `secrets.env`, `so_arm/`, `so_x86/` | драйверы не знают хостов и путей к `.so`; генерятся вручную |
| `measure/pr17_htap/*` | `env.sh`, `~/bench/{run,lag,collect}.sh`, `results/` | скрипты статьи не самодостаточны |
| `measure/threads_rerun2/setup5b.sh` | `gotpc-src`, Go 1.25.4, `hosts_as5.json` | CH-benCH не собрать |
| `cdcas_s1_base.sh`, `cdcart_deploy.sh` | `libatomic1` | `.so` не грузится; ни один скрипт его не ставит |
| `cdcart_deploy.sh` | MariaDB 13.2.1, sysbench | stage prepare падает на чистой машине |

### 3.5 Что захардкожено (сводно)

| Категория | Значения | Где |
|---|---|---|
| IP-адреса | `54.167.74.151`, `54.80.35.36`, `44.201.142.29`, `172.31.94.89`, `172.31.86.166`, `172.31.85.204` | `cdc2_lib.sh:2-7` |
| Пути | `/home/ubuntu/bench-artifacts/cdc-limits/...`, `/srv/cdc`, `/srv/as`, `/var/lib/mysql`, `~/fancy-duckdb-engine`, `/tmp/claude-1000/...` | почти все deploy |
| Размеры и лимиты | 8 таблиц × 10M, backlog 3M, spool 8G, batch 32M, BP 64G/20G/6G, redo 8G/4G/2G, io 8000/16000, DuckDB memory 16G, tmpfs 24G | cdc2/cdcas/cdcart |
| Имена и ID | `cdc_bench`, `sbtest`, stand as2/as3, stream `cdc-limits`/`cdc-as2`/`cdc-art`, server-id 101/112405/3, кластеры `htap-*` | deploy + tfvars |
| Версии | MariaDB 11.4.14 (cdc2) и 13.2.1 (cdcas_s1_base), ProxySQL 3.1.12, sysbench 1.0.20, Go 1.25.4, DuckDB 2.0.1 | deploy + measure |
| Пользователи и пароли | `admin/admin` (ProxySQL), `monitor/monitor` (pr17 lag), генерируемые `secrets.env`, `client_env.sh` | cdcart:118, `measure/pr17_htap/lag.sh:7`, deploy |

### 3.6 Дубли и общие дефекты

**Почти точные дубли (Jaccard >= 90 %):** `cdc2_ckl_drain_kmb` ~ `cdc2_oc_drain` (99 %), `cdc2_oc_drain_node` ~ `cdc_drain_node_fancy_kmb` (91 %), `cdcas_live2` ~ `live3`/`live4`/`live5` (по 99 %), `cdcas_srconly` ~ `srconly_ui` (99 %), `srconly3` ~ `srconly4` (98 %), `cdcas_paced` ~ `paced_ui` (99 %), `cdcas_collect` ~ `collect2` (86 %). В `measure/` — 18 точных дублей между `pr17_htap`, `threads_rerun` и `threads_rerun2` (см. 5.5).

**Общие дефекты deploy:**

- оркестрация только через `ssh`/`scp` на AWS-хосты; ни инвентаря, ни идемпотентности, ни `trap` на откат (кроме drain-скриптов);
- `StrictHostKeyChecking=no` и `UserKnownHostsFile=/dev/null` — 56 вхождений, проверка host key отключена;
- пароли передаются аргументами `-p...`/`--mysql-password` и видны в `ps` (см. §10);
- `SET GLOBAL` (max_connections, prepared_stmt_count, duckdb_max_threads/memory_limit) меняет состояние всего сервера и не всегда восстанавливается;
- фиксированные seed (42299, 777, seed = rate) и отсутствие локов (см. §11);
- нет проверки версии MariaDB/плагина: скрипты печатают `@@version`, но не сравнивают с 13.2.1 и не проверяют `libatomic1`;
- `cdc2_05_enable.sh` грузит CDC как `ha_duckdb.so` (старая одномодульная схема), а целевая — `duckdb_cdc.so`.


## 4. Terraform: `main.tf` и 20 tfvars

### 4.1 `main.tf` (181 строка, один модуль)

| Проблема | Строка | Следствие |
|---|---|---|
| `backend local { workspace_dir = /home/ubuntu/aurora-gg-orthus-tidb-perftest/perf_comparsion_scrpts/infra/cdc-limits/terraform.tfstate.d }` | 11 | `init` на другой машине пишет в несуществующий или чужой путь; state привязан к старому хосту и старой раскладке репозитория |
| `ssh_cidrs` по умолчанию `18.185.171.246/32` | 33–34 | стенд открыт только с одного личного IP; значение устаревает |
| `key_name` по умолчанию `orthus-bench-20260728T1639Z` | 38–39 | ключ должен существовать в аккаунте и регионе; имя личного ключа зашито |
| `ami_id` обязателен, значения — в tfvars (два разных AMI) | 43, 127 | AMI привязаны к `us-east-1`; нет lookup и версионирования |
| `subnet_id = sort(data.aws_subnets.az.ids)[0]` | 72 | произвольная подсеть default VPC; нет выбора подсети или AZ |
| `tags = { project = "cdc-limits" }` | 68 | все кластеры, включая `htap-as*`, помечены `cdc-limits` |
| egress `0.0.0.0/0`, `ip_protocol = -1` | 121 | неограниченный исходящий трафик |
| `ignore_changes = [ami, associate_public_ip_address, user_data]` | 148 | AMI нельзя обновить через `apply`; drift скрыт |
| default VPC + `data.aws_subnets` по AZ | 82–94 | в аккаунте без default VPC модуль не работает |
| нет backend на env, нет state locking, нет `terraform.lock.hcl` в git | весь файл | параллельные apply и дрейф версий провайдера |
| extra volume: device `/dev/sdf`, без `delete_on_termination` | 154–170 | после `destroy` остаётся unattached EBS (деньги) |
| output только `hosts` | 171–181 | нет Ansible-inventory; `hosts_*.json` собираются вручную |
| валидация `^htap-[a-z0-9-]{1,24}$` | 17–18 | конфликт с именами из плана (`TF_WORKSPACE=htap-cdc-as1` при `cluster=htap-as1`) |

### 4.2 Формы кластеров (20 tfvars)

Обозначения: `8x` = m7i.8xlarge, `24x` = m7i.24xlarge, `2g` = m7g.2xlarge, `r7i2` = r7i.2xlarge, `r7a2` = r7a.2xlarge, `GP3(a/b)` = gp3 IOPS/MB/s. Все — `us-east-1`, `us-east-1c`. AMI: x86 `ami-0b9493369813fed42`, arm64 `ami-04766a25e3caffdc1`.

| Файл | Кластер (workspace) | source | replica | client | Что мерили | Актуальность |
|---|---|---|---|---|---|---|
| `cdc-as1.tfvars` | htap-as1 | m7i.8xlarge, 200G, GP3(3000/125) | — | — | S1: сборка x86 и drain.py-эксперименты (шаги 2/4), фикстуры | **актуальна** (one-node), но нужен build-хост или SDK |
| `cdc-as2-build.tfvars` | htap-as2 | m7g.2xlarge, 200G, GP3(3000/125) | c7g.8xlarge, 200G | m7g.xlarge, 40G | S2: arm-сборка плагина на реплике перед ресайзом | актуальна, но делит workspace с as2 и as2-small |
| `cdc-as2-small.tfvars` | htap-as2 | m7g.2xlarge | m7g.2xlarge | m7g.xlarge | S2 после ресайза (железо статьи) | **дубль `cdc-as2.tfvars`** |
| `cdc-as2.tfvars` | htap-as2 | m7g.2xlarge | m7g.2xlarge | m7g.xlarge | железо статьи; на нём же `cdcart_deploy.sh` (`hosts_as2.json`) | **актуальна** |
| `cdc-as3-big-rep4x.tfvars` | htap-as3 | m7i.24xlarge, 500G, GP3(16000/1000) | r7a.4xlarge, 200G, GP3(16000/1000) | m7i.8xlarge, 100G | saturation: 96 vCPU source + 16 vCPU replica | актуальна как вариант |
| `cdc-as3-big.tfvars` | htap-as3 | m7i.24xlarge | r7a.2xlarge | m7i.8xlarge | saturation с 96 vCPU source, 8 vCPU replica | актуальна как вариант |
| `cdc-as3.tfvars` | htap-as3 | m7i.8xlarge | r7a.2xlarge | m7i.4xlarge | S3 fast x86: live и saturation baseline | **актуальна** |
| `cdc-as4.tfvars` | htap-as4 | m7g.2xlarge | m7g.2xlarge | m7g.xlarge | копия железа статьи; `hosts_as4.json` нигде не используется | **не используется**, резерв и дубль |
| `cdc-as5.tfvars` | htap-as5 | m7g.2xlarge | m7g.2xlarge + extra 100G | m7g.xlarge | `threads_rerun2`: второй диск под `duckdb_tmp` (A/B tmpdir) | **актуальна**, extra volume нужен |
| `cdc-build.tfvars` | htap-cdcbuild | c7i.8xlarge, 300G, GP3(6000/500) | — | — | сборка плагина x86 до появления S1 | историческая, заменена `cdc-as1` |
| `cdc-limits-1000.tfvars` | htap-cdc | m7i.8xlarge | r7i.2xlarge, GP3(16000/1000) | m7i.4xlarge | вариант кластера 2 с 1000 MB/s у реплики | историческая, отдельных цифр в доках нет |
| `cdc-limits-pr17-big.tfvars` | htap-cdc-pr17 | m7i.8xlarge, 500G, GP16k | m7i.2xlarge, 200G, GP3(3000/125) | m7i.4xlarge, 40G | HTAP pr17 на быстром источнике (7000/8000 tps) | архив и для повторения статьи |
| `cdc-limits-pr17.tfvars` | htap-cdc-pr17 | m7i.2xlarge, 200G, GP3(3000/125) | m7i.2xlarge | m7i.xlarge, 40G | HTAP-статья на x86 (pr17) | архив и для повторения статьи |
| `cdc-limits.tfvars` | htap-cdc | m7i.8xlarge, 500G, GP16k | r7i.2xlarge, GP3(16000/750) | m7i.4xlarge | историческая форма; цифры кластера 2 в плане привязаны к `cdc-limits2` | историческая, архив |
| `cdc-limits2-big.tfvars` | htap-cdc2 | m7i.24xlarge | r7a.2xlarge | m7i.8xlarge | saturation кластера 2 | историческая, архив или вариант |
| `cdc-limits2-r7a.tfvars` | htap-cdc2 | m7i.8xlarge | r7a.2xlarge | m7i.4xlarge | S3 по плану (fast x86) | **актуальна** (переехала в `fast-x86`) |
| `cdc-limits2-r7a4x.tfvars` | htap-cdc2 | m7i.8xlarge | r7a.4xlarge | m7i.4xlarge | вариант с 16 vCPU репликой | актуальна как вариант |
| `cdc-limits2.tfvars` | htap-cdc2 | m7i.8xlarge | r7i.2xlarge | m7i.4xlarge | кластер 2: drain 98.5k, live 41k, paced 52–63k, q1 и запросы | историческая, архив |
| `cdc-limits3.tfvars` | htap-cdc3 | m7i.8xlarge | r7i.2xlarge | m7i.4xlarge | **точный дубль `cdc-limits2.tfvars`** под другим именем; отдельных цифр в доках нет | дубль, архив |
| `cdc-limits4-arm.tfvars` | htap-cdc4 | m7g.2xlarge, 200G, GP3(3000/125) | m7g.2xlarge | m7g.xlarge, 40G | железо статьи: источник ~5–6k, drain 63–66k, паузы компакции 15–26 с, повтор статьи, часовой прогон | **актуальна** (arm-article) |

### 4.3 Наблюдения по формам

- **12 кластеров на 20 форм.** Совпадающие workspace: `htap-as2` — 3 формы, `htap-as3` — 3, `htap-cdc` — 2, `htap-cdc2` — 4, `htap-cdc-pr17` — 2. Одновременно в одном workspace может существовать только одна форма; при переключении tfvars `terraform` изменит существующие инстансы, а не создаст новые.
- **Дубли:** `cdc-as2-small` = `cdc-as2`; `cdc-limits3` = `cdc-limits2`; `cdc-as4` почти равен `cdc-limits4-arm`; `cdc-limits2-r7a` почти равен `cdc-as3`; `cdc-build` частично закрыт `cdc-as1`.
- **Рабочие формы:** `one-node` (as1), `arm-article` (as2 и limits4-arm), `fast-x86` (as3 и limits2-r7a), `build` (историческая), `temp-disk` (as5 с extra volume). Остальное — исторические кластеры и варианты saturation.
- **AMI:** x86-формы (`as1`, `as3`, `pr17`, `limits*`, `build`) используют `ami-0b949...`, arm-формы (`as2`, `as4`, `as5`, `limits4-arm`) — `ami-04766...`; при смене региона обе перестанут находиться.
- **State в репозитории отсутствует** (`.tfstate` в `.gitignore`), README предупреждает: всегда задавать `TF_WORKSPACE`, потому что `.terraform/environment` не надёжен.
- **Куда переезжает** (по факту незакоммиченного rework): `terraform/envs/{one-node,arm-article,fast-x86,build}` и `envs/archive/*`; `main.tf` уходит в `terraform/modules/bench-cluster`. В модуль стоит завернуть `nodes`, `extra_volumes`, SG, AMI lookup, теги и output `hosts` плюс готовый Ansible-inventory; `ssh_cidrs`, `key_name`, `region`, `az` — обязательные переменные без личных дефолтов; backend — на env, с locking (S3+DynamoDB) или локальный в каталоге env. При переносе **не потерять** формы `as2-build` (arm-сборка), `as3-big*` (saturation), `as5` (extra 100G под tmp) и `limits4-arm` (железо статьи).

## 5. Замеры: что уже сделано, что осталось, какие скрипты нужны

### 5.1 Что требует план `docs/CDC_APPLY_SPEED_AWS_PLAN.md`

План (121 строка, написан до текущего rework) требует три независимых стенда и один общий отчёт:

| Шаг | Стенд | Содержание |
|---|---|---|
| 0 | управляющий хост | подготовка: submodules движка, копия `cdc2_0*` в `cdcas_*`, 13.2.1 и пара `.so`, `z90-duckdb-cdc.cnf`, IP из terraform, случайный seed, вернуть сбор метрик из `pr17_htap`, написать drain-раннер |
| 1 | S1: `htap-cdc-as1`, m7i.8xlarge 3000/125 | сборка 5 вариантов коммитов, `drain.py prepare/drain/live`, шаги 2 и 4, фикстуры, решение «оставить или удалить» |
| 2 | S2: `htap-cdc4`, m7g.2xlarge x2 и m7g.xlarge | числа ветки на железе статьи, drain 3M tx, live-лесенка 2/4/5.5k, часовой прогон с компакцией, большая таблица 20M под нагрузкой, online против copy-and-swap |
| 3 | S3: `htap-cdc2`, m7i.8xlarge, при saturation 24xlarge, r7a.2xlarge | drain 4M, live-лесенка 10/20/30/40k, saturation с 2/4 потоками агрегации и `duckdb_max_threads` 0/7/6, paced replay 60/80/100k, часовой прогон, компакция |
| 4 | управляющий хост | `REPORT.md` со средними, медианами и p95, сохранить сырые данные, не гасить стенды без решения |

Плюс требование сокращений: 3 прогона вместо 5 там, где разброс известен; 5 — для шагов 2 и 4; часовой прогон один на S2 и один на S3; компакция совмещается с долгим прогоном.

### 5.2 Что уже снято (по docs движка и плану)

| Что | Стенд | Подтверждение | Статус |
|---|---|---|---|
| Live ~80k tx/s (4-row mix), applied ~79.7k | S3, x86 fast | docs `cdc-apply-speed-changes.md` | сделано |
| Drain 98.5k, live ~41k, paced 52–63k, q1 и запросы | `htap-cdc2` / cdc-limits2 | план, таблица форм | сделано |
| Источник ~5–6k, drain 63–66k, паузы компакции 15–26 с (3000/125) | `htap-cdc4` / limits4-arm | план | сделано |
| DBTrail HTAP повторён (400 tps, app p95 8.3 мс, applied 401, R1/R2/R3 0.1/0.1/0.3 с) | arm article | docs движка, таблица DBTrail | сделано |
| CH-benCHmark (go-tpc, 100 складов, TPC-C и 22 запроса) | `threads_rerun2`, as5 | docs движка и скрипты | сделано |
| Часовой прогон с отчётами (1 590 tx/s, 17 343 прогона R1/R2/R3) | arm article | docs движка | сделано |
| Online compaction против copy-and-swap (97 компакций) | arm article | docs движка | сделано |
| Threads/temp-dir A/B: 14 прогонов, cap 6G | `threads_rerun2` и as5 | docs движка, `run_ab.sh`/`run_c.sh` | сделано |
| arm64-сборка на 13.2.1 | as2-build (c7g.8xlarge) | docs движка (обе машины 13.2.1) | вероятно сделано, но скрипта сборки в infra нет |
| S1: 5 вариантов коммитов, решения по шагам 2 и 4 | `htap-cdc-as1` | только план | **не подтверждено в infra** |
| S3: точная лесенка 10/20/30/40k и `max_threads` 0/7/6 | `htap-cdc-as3-big` | docs частично (34k, CH-benCH) | **частично** |
| Большая таблица 20M и долгий reader через компакцию | отдельного стенда нет | только план | **не подтверждено** |
| `drain.py` на AWS как в плане | S1 | только план | не подтверждено; фактически заменён `cdcas_*` |

### 5.3 Что осталось

1. **Свести отчёт.** `REPORT.md` из плана (шаг 4) в репозитории отсутствует; цифры живут в docs движка и на старом хосте. Нужен документ в `docs/` с таблицами по экспериментам и ссылками на сырые данные.
2. **Восстановить недостающие скрипты** (3.4) или заменить их Ansible-тасками: без них лесенка и drain-анализ не запускаются.
3. **Закрыть S1-пункт:** решение по шагам 2 и 4 (оставить или удалить) в infra не зафиксировано; если оно уже принято в движке — перенести вывод в docs, если нет — нужен прогон 5 вариантов на as1.
4. **Добрать точную saturation-матрицу** (S3): 10/20/30/40k на 2 и 4 потока, `duckdb_max_threads` 0/7/6, порядок вперемешку; сейчас есть только отдельные точки.
5. **Эксперимент 5:** одна таблица 20M строк, живая нагрузка, удержание читателя через первую компакцию; отдельного скрипта нет.
6. **Сделать замеры воспроизводимыми:** seed, локи, единый формат run-каталога, `env.sh` и `hosts` из inventory, а не вручную.
7. **Локальный прогон** (раздел 8) — до AWS, чтобы итерировать быстро.
8. **Проверить расхождение версий:** план говорит «плагин 2.0.2, API 8», вводные задачи — релиз `v2.0.1`; зафиксировать одну версию в роли `duckdb_engine` и проверять её в `assert`.

### 5.4 Какие скрипты нужны для оставшихся замеров

| Замер | Что есть | Чего не хватает |
|---|---|---|
| Drain 3–4M tx, N прогонов | `cdcas_drain_session.sh`, `cdcas_drain_node.py` | лока, проверки свободного места, бэкапа снимка, анализа в общем формате |
| Live-лесенка по rate | `cdcas_live.sh` (один вариант), `cdcas_srconly4.sh` | параметризованной лесенки по списку rate, лока, единого seed |
| Saturation источника | `cdcas_srconly4.sh`, `cdc2_source_max.sh` | объединить, убрать ssh-дубли, добавить perf-профиль по требованию |
| Paced replay | `cdcas_paced.sh` | лока и корректного `SB_PW` из общего env |
| Часовой прогон с компакцией | `cdcas_live.sh` и `cdcas_rep_set.sh` | сценария с `vacuum_online` и сбором пауз больше 2 с |
| Большая таблица 20M | — | нового сценария (создание одной таблицы, reader, компакция) |
| Threads/temp A/B | `run_ab.sh`, `run_c.sh`, `thread_sampler2.py`, `io_sampler2.sh` | вынести из `measure/` в роль `bench`, убрать зависимость от `env.sh` |
| Статья DBTrail | `cdcart_deploy.sh`, `pr17_htap/{run,lag,collect,final_check}.sh` | `hop.sh`, hostgroup 20 и DBTrail (если нужен), согласованный `monitor`, x86-пакет ProxySQL |
| CH-benCH | `setup5b.sh`, `ch_load.sh`, `ch_step.sh`, `ab_analyze.py` | воспроизводимой сборки go-tpc и `hosts_as5` |

### 5.5 Структура `measure/` (64 файла)

| Каталог | Файлов | Что это | Состояние |
|---|---|---|---|
| `pr17_htap/` | 15 | HTAP-статья: `run.sh` (R1/R2/R3 и правила ProxySQL), `lag.sh`, `collect.sh`, `analyze.py`, `step.sh`/`step2.sh`, `chain*.sh`, `final_check.sh`, `batches.py`, `deep.py`, `stages.py`, `rss_guard.sh` | логика живая, но зависит от `env.sh`, `~/bench/*` и хостов; `after.sh` и `after2.sh` ждут конкретные PID (3654835, 3736134) — мусор |
| `threads_rerun/` | 25 | 13 прогонов: `duckdb_max_threads`, tmpfs, gdb-снимки; `go_threads1..7`, `ch_step`, `ch_load`, `resnap`, сэмплеры, анализ | вытеснено `threads_rerun2`; много дублей; `env.sh` нет |
| `threads_rerun2/` | 24 | 14 прогонов A/B (tmpdir на data-диске и на втором диске), cap 6G, CH-benCH; `run_ab.sh`, `run_c.sh`, `setup5b.sh`, `thread_sampler2.py`, `ab_analyze.py` | актуально, но всё AWS-only |

Точных дублей между каталогами — **18** (`run.sh`, `collect.sh`, `analyze.py`, `final_check.sh`, `lag.sh`, `stall_summary.py`, `thr_analyze.py`, `ch_check.sh`, `io_sampler.sh` и другие). Сырых данных и `RESULTS.md` в репозитории нет; скрипты ждут раскладку `bench-artifacts/cdc-limits/<run>/scripts/` плюс `env.sh` и `secrets.env`, а в репозитории лежат плоско, в `measure/<run>/`.


## 6. Сравнение со стендом статьи DBTrail

Статья и её процедура: [DBTrail benchmark procedure](https://github.com/dbtrail/dbtrail/blob/main/docs/benchmarks/htap-mariadb-proxysql.md), [HTAP on MariaDB: ProxySQL in front](https://proxysql.com/blog/htap-mariadb-proxysql), [повторный замер](https://proxysql.com/blog/mariadb-htap-measured-again). Процедура замерена 2026-11-16 в `us-west-2`; у нас `us-east-1`, это надо учитывать при сравнении сетевых задержек.

### 6.1 Что представляет собой стенд статьи

| Роль | Что в статье |
|---|---|
| Source | MariaDB 10.11.14, m7g.2xlarge (8 vCPU, 32 GB), 200 GB gp3; `binlog_format=ROW`, `binlog_row_image=FULL`, `performance_schema=ON`, buffer pool 6G, redo 2G |
| DBTrail | DBTrail 0.128.1 (0.133.0 для hop-теста), m7g.2xlarge, 200 GB gp3; MySQL-порт 3309, snapshot раз в час, fresh mode |
| Replica | MariaDB 11.4.13 + `mariadb-plugin-duckdb` (DuckDB 1.5.5) либо ветка 11.4 с MDEV-40957; m7g.2xlarge (сборка на c7g.8xlarge), 200 GB gp3; нативная репликация `CHANGE MASTER`, `slave_parallel_threads=8`, optimistic |
| Client | m7g.xlarge, 40 GB gp3: ProxySQL 3.1.12 и sysbench 1.0.20 |
| Нагрузка | sysbench `oltp_read_write`, 8 таблиц по 10M, 400 tps, 16 потоков, 300 с, через ProxySQL 6033 |
| Отчёты | R1: `SELECT k % 100 AS bucket, COUNT(*), AVG(LENGTH(c)) FROM sbtest1 GROUP BY bucket ORDER BY bucket`; R2: `SELECT k % 1000 AS b, COUNT(*), SUM(id) FROM sbtest2 WHERE id BETWEEN 1 AND 8000000 GROUP BY b ORDER BY b`; R3: `SELECT id, k FROM sbtest3 ORDER BY k LIMIT 20 OFFSET 5000000` |
| Маршрутизация | ProxySQL hostgroups 10 = source, 20 = DBTrail, 30 = DuckDB-реплика; правило `match_pattern` для трёх отчётов; два потока отчётов (a и b) |

### 6.2 Что совпадает

| Аспект | Статья | Наш стенд | Вердикт |
|---|---|---|---|
| Железо | m7g.2xlarge source и replica, m7g.xlarge client, gp3 200/200/40 | `cdc-limits4-arm.tfvars`, `cdc-as2.tfvars` | **совпадает** |
| ОС | Ubuntu 24.04 arm64 | Ubuntu 24.04 (arm64 на as2 и limits4-arm) | **совпадает** |
| ProxySQL | 3.1.12, порты 6032/6033 | `cdcart_deploy.sh` ставит 3.1.12, настраивает 6032/6033 | **совпадает**, но только arm64-пакет |
| Клиентская нагрузка | sysbench `oltp_read_write`, 8×10M, 400 tps, 16 потоков, 300 с | `cdcart_deploy.sh` (prepare), `pr17_htap/run.sh` (`--rate=400 --threads=16 --time=300`) | **совпадает** |
| Три отчёта | R1/R2/R3 дословно | те же строки в `pr17_htap/run.sh` и `cdcart_deploy.sh` | **совпадает** |
| Правило маршрутизации | `match_pattern` на три отчёта, hostgroup 30 | то же правило в `pr17_htap/run.sh` | **совпадает** (без hostgroup 20) |
| Схема данных | sbtest, 8 таблиц по 10M, без AUTO_INCREMENT | `cdcart_deploy.sh` создаёт такие же DuckDB-таблицы | **совпадает** |

### 6.3 Что у нас своё

- **Механизм копирования:** у нас не `CHANGE MASTER`, а CDC-плагин (`duckdb_cdc.so`) + spool; MariaDB **13.2.1** и собранные `ha_duckdb.so`/`duckdb_cdc.so` (DuckDB 2.0.1) вместо пакета 11.4.13 (DuckDB 1.5.5). Это осознанная замена: статья проверяет DuckDB-реплику, мы — свой CDC.
- **Нет DBTrail** и четвёртой машины; ProxySQL знает только hostgroups 10 (source) и 30 (replica). Режимы `dbtrail` и `dbtrail-reports` из статьи не воспроизводятся.
- **Другая метрика отставания:** статья смотрит `Seconds_Behind_Master` и `SHOW SLAVE STATUS`, мы — `Duckdb_cdc_apply_lag_seconds`, `pending_records`, `applied_position`; напрямую числа не сравнить, нужна оговорка в отчёте.
- **Дополнительные сценарии:** drain, paced replay, saturation, threads/temp-dir A/B, CH-benCH (go-tpc) и часовой прогон — их в статье нет.
- **`cdcas_*` гоняет запросы напрямую на реплику**, а не через ProxySQL; статья-подобный режим есть только у `cdcart_deploy.sh` + `measure/pr17_htap`.

### 6.4 Чего не хватает, чтобы повторить статью полностью

1. **DBTrail и его MySQL-порт 3309** — если нужен именно исходный стенд с четырьмя машинами и режимами `dbtrail`/`dbtrail-reports`. Если цель — «наш CDC вместо DBTrail», этот пункт не нужен, но это надо явно написать в отчёте.
2. **`hop.sh`** — замер лишнего хопа: `oltp_point_select` 1000 rps, прямое подключение против ProxySQL, p50/p95/p99, разбор `performance_schema` на source (EXPLAIN), `ping` между машинами. В репозитории скрипта нет.
3. **Режимы правил `dbtrail` и `dbtrail-reports`** (hostgroup 20) и проверка `statements_copy`/`statements_mysql` через `SHOW ROUTER STATUS` на порту 3309.
4. **Согласованный `monitor`:** статья использует `monitor/monitor` и в ProxySQL, и на реплике; `cdcart_deploy.sh` генерирует случайный `MON_PW` и прописывает его в ProxySQL, а `measure/pr17_htap/lag.sh:7` подключается с `-pmonitor` — сбор лага упадёт. Надо либо задавать `MON_PW=monitor` для статьи, либо переписать `lag.sh`.
5. **Сверка R1/R2/R3 между source и replica при остановленном приложении** — `final_check.sh` считает хеши и отчёты только на одной стороне; в статье есть `diff` source против копии.
6. **Подсчёт «reports finished»** как в таблице статьи (8 / 289 / 272): наш `run.sh` печатает только средние по запускам, числа завершённых отчётов надо считать отдельно.
7. **x86-пакет ProxySQL.** `cdcart_deploy.sh:113-114` качает `proxysql_3.1.12-ubuntu24_arm64.deb`; на `as3` (x86) установка не пройдёт. Нужен выбор архитектуры или `dpkg --print-architecture`.
8. **Установка MariaDB и sysbench.** `cdcart_deploy.sh` не ставит ни сервер, ни sysbench; статья ставит их через apt. Нужен отдельный шаг или роль.
9. **Точные версии статьи** (10.11.14 source, 11.4.13 replica, DuckDB 1.5.5) недостижимы на нашей 13.2.1; для сравнения чисел это надо фиксировать как отличие, а не как ошибку.

### 6.5 Что уже готово для повтора

- `cdcart_deploy.sh` повторяет последовательность статьи: source, replica, client (ProxySQL), prepare, snapshot, enable; users `app`/`monitor`/`bench`/`duckdb_cdc`; TLS на source.
- `measure/pr17_htap/run.sh` — фактически копия `run.sh` из статьи (R1/R2/R3, правила, sysbench через 6033, `per-hostgroup.txt`).
- `measure/pr17_htap/lag.sh`, `collect.sh`, `final_check.sh`, `analyze.py` — сбор и разбор для статьи.
- Машины `cdc-limits4-arm` и `cdc-as2` — ровно железо статьи; `cdc-limits-pr17` — x86-вариант для быстрых повторов.

Сводка результатов (из docs движка; статья — из процедуры и блога):

| Метрика | Статья (DuckDB-реплика) | Наш повтор |
|---|---|---|
| app p95 | 12.5 мс | 8.3 мс |
| applied tx/s | 29–30 | 401 |
| возраст данных | растёт без границы | 0.4 / 2 с (mean/max) |
| R1 / R2 / R3 | 0.2 / 0.1 / 0.3 с | 0.1 / 0.1 / 0.3 с |
| отчётов завершено | 8 / 289 / 272 в трёх режимах | 17 343 прогона за час (другой сценарий) |

Числа несопоставимы напрямую: у статьи другая версия MariaDB, другой механизм репликации и другая нагрузка на source. В отчёте это надо давать как «наш вариант статьи», а не как прямое сравнение.


## 7. Карта миграции: bash -> Ansible

### 7.1 Целевая структура

```text
ansible/
  ansible.cfg
  roles/
    common/        # пакеты, sysctl, каталоги, /etc/hosts, ssh known_hosts
    mariadb/       # 13.2.1, source/replica config, users, TLS, snapshot position
    duckdb_engine/ # ha_duckdb.so, duckdb.cnf, libatomic1, таблицы ENGINE=DuckDB, версия/пара
    cdc_plugin/    # duckdb_cdc.so, z90 cnf, enable/disable/hold, wait_catchup
    proxysql/      # 3.1.12, admin, interfaces, servers/users, monitor
    bench/         # prepare, live/drain/paced/source-only, статья, verify, chaos (tags)
    collect/       # сэмплеры и анализаторы, fetch run-каталога
  playbooks/       # site.yml, bench.yml, collect.yml, article.yml, local.yml
  inventories/     # local/hosts.yml, aws/hosts_aws_ec2.yml (или generated из terraform)
  group_vars/      # all.yml, local.yml, aws.yml, arm.yml, x86.yml
```

Правило: **один и тот же код** для homelab и AWS; различаются только inventory, `group_vars` и способ запуска (compose против ec2). Все бывшие `ssh ubuntu@IP` заменяются на задачи Ansible с инвентарём; все бывшие `scp` — на `copy`/`template`; все `systemctl restart` — на handlers.

### 7.2 Что куда переезжает

| Роль | Задачи (имена) | Откуда логика | Что переписать |
|---|---|---|---|
| **common** | `packages`, `sysctl`, `dirs`, `hosts`, `known_hosts`, `clock` | `cdc2_01_setup.sh`, `cdcas_s1_base.sh` (пакеты, sysctl), `cdcas_deploy.sh` (запись `cdc-src` в `/etc/hosts`), `cdcart_deploy.sh` | убрать ssh-циклы и IP; список пакетов в `defaults`; `perf_event_paranoid`, `kptr_restrict` — отдельной задачей с тегом `perf`; ставить `libatomic1` (сейчас нет нигде) |
| **mariadb** | `install`, `tls`, `source_config`, `replica_config`, `users`, `service`, `assert_version` | `cdcas_s1_base.sh` (13.2.1), `cdc2_02_db.sh` (TLS, source.cnf, users), `cdcas_deploy.sh` (stages `tls_source`, `replica`), `cdcart_deploy.sh` (stages `source`, `replica`), `cdcas_rep_set.sh` (restart и catch-up) | один шаблон `source.cnf.j2` с переменными (BP, redo, io, group commit, binlog limits, TLS); один `replica.cnf.j2` (BP 1–2G, max_connections, plugin-maturity); users из vault; `assert @@version == 13.2.1`; удалить `cdc2_*` значения 11.4.14 |
| **duckdb_engine** | `install`, `cnf`, `tables`, `assert_loaded`, `swap_variant` (tag danger) | `cdcas_deploy.sh` (stage `replica`: `.so` пары и `duckdb.cnf`), `cdcart_deploy.sh` (то же), `cdc2_04_snapshot.sh` (DDL), `cdcas_deploy.sh` stage `snapshot`, `resnap.sh` (DDL и пересоздание), `cdc2_oc_drain_node.sh`/`cdc_drain_node_fancy_kmb.sh`/`cdc2_ckl_session2.sh`/`cdc2_oc_probe3.sh` (подмена пары для A/B) | артефакты `.so` — из `files/` или URL, с sha256 и версией; `duckdb.cnf.j2` (memory limit, checkpoint, compression, temp dir); `libatomic1`; таблицы `ENGINE=DuckDB` из `SHOW CREATE TABLE` source; вариант A/B — отдельные таски с тегом `danger`, не в основном playbook |
| **cdc_plugin** | `cnf`, `enable`, `disable`, `hold`, `wait_catchup`, `status` | `cdc2_05_enable.sh` (устаревшие значения), `cdcas_deploy.sh` (stage `enable`, 12 параметров), `cdcart_deploy.sh` (stage `enable`), `cdcas_rep_set.sh`, `cdcas_drain_session.sh`, `cdcas_drain_node.py`, `cdc2_oc_drain.sh`/`cdc2_ckl_drain_kmb.sh` (hold и снимок) | `z90-duckdb-cdc.cnf.j2`: `plugin-load-add=DUCKDB_CDC=duckdb_cdc.so` (не `ha_duckdb.so`), source host/port/user/password/TLS CA, stream, spool, inject workers, pipeline/accumulate/native decode, batch, vacuum, checkpoint; `wait_catchup` — один модуль на всех (сейчас скопирован в 7+ скриптах); `no_log: true` для пароля |
| **proxysql** | `install`, `admin`, `interfaces`, `servers`, `users`, `monitor` | `cdcart_deploy.sh` (stage `client`: deb 3.1.12, hostgroups 10/30, users app), `measure/threads_rerun2/setup5b.sh` (интерфейсы 6033/6034, monitor) | архитектура пакета (`arm64`/`amd64`), admin-пароль из vault; `mysql_servers` 10 source и 30 replica; `mysql_users` app; `monitor` — один пароль на ProxySQL и replica; правила `match_pattern` — не в роли, а в `bench` (они меняются от прогона к прогону) |
| **bench** | `install_sysbench`, `prepare`, `workload_lua`, `live`, `ladder`, `drain`, `paced`, `source_only`, `article_reports`, `hop`, `verify`, `chaos` (tag) | `cdc2_03_prepare.sh`, `cdcas_deploy.sh` stage `prepare`, `cdcart_deploy.sh` stage `prepare`; `cdcas_live.sh` (и дубли), `cdcas_srconly4.sh`, `cdcas_paced.sh`, `cdc2_source_max.sh`; `cdcas_drain_session.sh` и `cdcas_drain_node.py`; `pr17_htap/run.sh` (R1/R2/R3); `cdc2_gate.sh`, `final_check.sh`; `cdc2_killer*.sh`, `cdc2_oc_probe3.sh` | lua-файлы в `files/` (`workload.lua`, `cdc2_ins.lua` исправить на 8 таблиц, `cdcas_rowupd.lua`); один live-драйвер с `LUA`, `CDC_N`, `RATE`, `THREADS`, `SECS`; сценарии-плейбуки; лок на stand; seed в лог; `article_reports` — ProxySQL-правила и два потока R1/R2/R3; `hop` — новый; `verify` — sha256 и COUNT(DISTINCT); chaos — только по тегу и на одноразовом стенде |
| **collect** | `samplers`, `lag`, `io`, `threads`, `status`, `fetch`, `analyze` | `cdcas_collect2.sh`, `measure/*/collect.sh`, `lag.sh`, `io_sampler*.sh`, `thread_sampler*.py`, `cdc2_ckl_node2.sh`, `cdc2_metrics96.py`; анализаторы `cdcas_analyze.py`, `cdc2_age.py`, `cdc2_ckl_analyze2.py`, `pr17_htap/analyze.py`, `ab_analyze.py`, `thr_analyze.py`, `stall_summary.py`, `batches.py`, `deep.py`, `stages.py` | параметризовать диск (`nvme0n1` сейчас зашит), интервал, каталог; писать run-каталог на контроллер (`fetch`); единый `run.json` с seed/версиями/хостами; анализаторы — в `files/` и вызываться из playbook |

### 7.3 Что оставить, что архивировать, что удалить

**Оставить как основу (переносить в роли):** `cdcas_s1_base.sh`, `cdcas_deploy.sh`, `cdcart_deploy.sh`, `cdcas_rep_set.sh`, `cdcas_drain_session.sh`, `cdcas_drain_node.py`, `cdcas_live.sh` (один), `cdcas_srconly4.sh`, `cdcas_paced.sh`, `cdcas_collect2.sh`, `cdcas_analyze.py`, `cdc2_04_snapshot.sh` (логика), `cdc2_gate.sh`, `measure/pr17_htap/{run,lag,collect,final_check}.sh`, `measure/threads_rerun2/{ch_load,ch_step,run_ab,run_c}.sh`, `thread_sampler2.py`, `io_sampler2.sh`.

**Оставить как архив (не удалять; перенести в `docs/archive/` или `ansible/legacy/`, пометить «историческое, не запускать»):** все 23 файла `cdc2_*` и `cdc_drain_node_fancy_kmb.sh` (24 вместе); `measure/pr17_htap` (базовая линия статьи); `measure/threads_rerun` (вытеснено `threads_rerun2`); `cdcas_live2..5`, `cdcas_srconly{,2,3,_ui}`, `cdcas_paced_ui`, `cdcas_collect.sh`, `cdc2_metrics96.py`, `after.sh`, `after2.sh`.

**Удалить после миграции (дубли или сломанное; сначала убедиться, что логика перенесена):** `cdcas_rep_set2.sh` (сломан), `cdcas_live2..5` (оставить один параметризованный), `cdcas_srconly2..4` и `_ui` (оставить один), `cdcas_paced_ui.sh`, `cdcas_collect.sh`, `cdc2_oc_drain_node.sh` или `cdc_drain_node_fancy_kmb.sh` (один), `cdc2_ckl_drain_kmb.sh` или `cdc2_oc_drain.sh` (один), `cdc2_oc_probe3.sh` (сломан; переписать), `cdc2_final_live3.sh` (сломан), `cdc2_restore_baseline.sh` (одноразовый), `measure/threads_rerun` после переноса, `measure/threads_rerun2` после переноса, `setup5b.sh` после появления роли `bench`.

### 7.4 Порядок работ

1. Зафиксировать baseline-коммит (текущий `28cbcee`) как «до rework» и не менять его.
2. Terraform-модуль и envs (уже в работе у другого агента); проверить, что формы as2-build, as3-big, as5 и limits4-arm не потеряны; добавить output inventory.
3. Роли `common` и `mariadb`; поднять локальный стенд на них (раздел 8) — это первый критерий готовности.
4. Роли `duckdb_engine` и `cdc_plugin`; проверка: плагины грузятся, `Duckdb_cdc_state=RUNNING`, гейт по sha256 проходит.
5. Роли `bench` и `collect`; перенести drain/live/paced/source-only и анализаторы; локальный прогон 8×1M.
6. Playbook для AWS и playbook статьи (`article.yml`): ProxySQL, R1/R2/R3, `hop.sh` (если нужен).
7. Локи, seed, CI-секреты, единый run-каталог.
8. Только после этого — архив/удаление legacy и перенос `docs/` в новую структуру.


## 8. Локальный стенд (homelab) и каталог `local/`

### 8.1 Что должно работать локально

Локальный стенд нужен не для чисел, а для **функциональной проверки и быстрой итерации**: те же версии MariaDB 13.2.1 и пары `.so`, тот же CDC, те же таблицы и запросы. На одной машине (homelab) поднимаются четыре роли: source, replica, ProxySQL, client. Минимальный набор сценариев:

1. prepare 8 таблиц (локально 1M строк, 10M — по желанию) и snapshot в DuckDB;
2. включение CDC, гейт по sha256 и COUNT(DISTINCT);
3. live-нагрузка и статья (400 tps + R1/R2/R3 через ProxySQL);
4. drain (снимок datadir и повторное применение) и paced replay;
5. сбор метрик и анализатор, как на AWS.

Ресурсы: 8–16 vCPU, 32 ГБ RAM, 60–100 ГБ свободного диска (10M-фикстура плюс копия datadir под drain), Docker/Podman с compose. Для 10M строк и drain одновременно лучше 150 ГБ.

### 8.2 Какие скрипты `deploy/` нужны для локального прогона

| Скрипт | Как используется локально | Что заменить |
|---|---|---|
| `cdcas_s1_base.sh` | Источник списка пакетов и настройки 13.2.1 для Dockerfile | ssh и apt на хосте -> шаги Dockerfile; `systemctl disable` не нужен |
| `cdc2_02_db.sh` | Шаблон `source.cnf`, пользователей и TLS | ssh/scp -> `template`/`local/conf`; пути `/etc/mysql/tls` остаются |
| `cdcas_deploy.sh` | Логика `tls_source`, `replica`, `prepare`, `snapshot`, `enable` | `hosts_$STAND.json` и ssh -> имена compose-сервисов; `~/fancy-duckdb-engine/duckdb.cnf` -> артефакт в `local/` |
| `cdc2_03_prepare.sh` | Подготовка sysbench (8 таблиц) | seed случайный, размер 1M по умолчанию |
| `cdc2_04_snapshot.sh` | Ожидание позиции binlog, DDL `ENGINE=DuckDB`, dump/load | `ssh`/`scp` -> `docker compose exec`/`docker cp` |
| `cdc2_gate.sh` | Проверка sha256 таблиц | запускать в контейнерах, пути томов вместо `/srv` |
| `cdcas_live.sh` (один) | Live-нагрузка | `AS=/home/ubuntu/...` -> `RUNS_DIR`; ssh -> env-переменные |
| `cdcas_srconly4.sh` | Source-only и rowupd | то же |
| `cdcas_paced.sh` | Paced replay | то же; `$SB_PW` из общего env |
| `cdcas_drain_session.sh` + `cdcas_drain_node.py` | Drain | `systemctl stop/start mariadb` -> `docker compose stop/start rep`; `/srv/as/drain_snap` -> том; `rm -rf /var/lib/mysql` -> только после бэкапа тома |
| `cdcas_rep_set.sh` | Рестарт с доп. cnf и catch-up | `systemctl` -> compose; `hosts_*.json` не нужен |
| `cdcas_collect2.sh` + `cdcas_analyze.py` | Сэмплеры и анализ | пути и имена контейнеров |
| `measure/pr17_htap/{run,lag,collect,final_check}.sh` | Статья: R1/R2/R3 через ProxySQL | `mysql -h127.0.0.1` остаётся (порт проброшен); `env.sh` -> `local/.env`; `monitor` согласовать |
| `cdcas_rowupd.lua`, `workload.lua` (из `cdc2_03`) | Нагрузки | положить в `local/workloads/` |

### 8.3 Что остаётся только для AWS

| Скрипты | Почему только AWS |
|---|---|
| `cdc2_lib.sh`, `cdc2_01_setup.sh` | жёстко зашитые публичные IP и ssh-цикл по трём хостам |
| `cdcas_deploy.sh`, `cdcart_deploy.sh` | `hosts_$STAND.json`, ssh/scp, `/srv/as`, `~/fancy-duckdb-engine`, EBS-специфика; локальная версия — это `local/up.sh` + `bootstrap.sh` |
| `cdcas_s1_base.sh` | устанавливает пакеты по ssh на удалённый хост; локально это Dockerfile |
| `cdcas_live*.sh`, `cdcas_srconly*.sh`, `cdcas_paced*.sh` | все общаются по ssh с AWS-хостами |
| `cdcas_src_tmpfs.sh` | bind-mount datadir в `/dev/shm` на AWS-инстансе; локально опасен и не нужен |
| `cdc2_05_ladder_v4.sh`, `cdc2_final_live3.sh`, `cdc2_source_max.sh` | ssh, `/srv/cdc`, отсутствующие файлы |
| `cdc2_oc_drain.sh`, `cdc2_ckl_drain_kmb.sh`, `cdc2_oc_drain_node.sh`, `cdc_drain_node_fancy_kmb.sh`, `cdc2_ckl_session2.sh`, `cdc2_ckl_node2.sh` | ssh, `/srv/cdc`, `systemctl`, `perf` на удалённой реплике; логика drain уже есть в `cdcas_*` |
| `cdc2_oc_probe3.sh`, `cdc2_restore_baseline.sh`, `cdc2_killer*.sh` | chaos/одноразовые, привязаны к AWS-хостам |
| `cdc2_metrics96.py` | жёстко `nvme0n1` |
| `measure/threads_rerun*`, `pr17_htap/step*.sh`, `chain*.sh` | ssh-обвязка `ssrc/srep/scli`, `env.sh`, `scripts/`-раскладка; сами анализаторы переносимы |
| `measure/threads_rerun2/setup5b.sh` | EBS 100G, go-tpc, arm64 Go, scratchpad-пути |
| `measure/threads_rerun2/{ch_load,ch_step}.sh` | go-tpc и ProxySQL на AWS-клиенте; локально можно, но нужен отдельный образ с go-tpc |

### 8.4 Что переезжает в `local/`

```text
local/
  compose.yaml                 # src, rep, proxysql, cli; healthchecks; тома; порты
  .env.example                 # имена переменных без значений
  .gitignore                   # .env, secrets.env, rendered/, tls/
  up.sh                        # сгенерировать секреты и TLS, отрендерить conf, compose up, ждать healthy
  bootstrap.sh                 # БД и пользователи, sysbench prepare, DuckDB-таблицы, snapshot, enable, гейт
  run.sh                       # сценарий: live | drain | paced | source | reports | hop
  collect.sh                   # сэмплеры в контейнерах/на хосте
  analyze.sh                   # анализатор run-каталога
  down.sh                      # остановить, тома сохранить
  reset.sh                     # destructive: down -v, только с --yes и после дампа
  images/
    mariadb-13.2.1/Dockerfile  # Ubuntu 24.04 + archive.mariadb.org 13.2.1 + sysbench + mariadb-test (для TLS)
    bench/Dockerfile           # sysbench, mariadb-client, bc, go-tpc (опционально), python3
  conf/
    source.cnf.tmpl            # ROW/FULL, TLS, binlog limits, group commit
    replica.cnf.tmpl           # BP, max_connections, plugin-maturity
    z90-duckdb-cdc.cnf.tmpl    # пара .so и все duckdb_cdc_* параметры
    proxysql-init.sql.tmpl     # admin, interfaces 6033/6034, servers 10/30, users app, monitor
  workloads/                   # workload.lua, rowupd.lua, ins.lua
  rendered/                    # сгенерированные конфиги (gitignore)
  tls/                         # CA и серверные ключи (gitignore)
```

**`compose.yaml`:**

- `src` — образ `mariadb-13.2.1`, порт `3307:3306`, том `src-data`, конфиг `source.cnf`, TLS; healthcheck `mariadb-admin ping`;
- `rep` — тот же образ плюс `ha_duckdb.so`, `duckdb_cdc.so`, `libatomic1`, `z90-duckdb-cdc.cnf`; порт `3308:3306`, том `rep-data`;
- `proxysql` — официальный образ `proxysql/proxysql:3.1.12` (или пакет в bench-образе), порты `6033:6033`, `6034:6034`, `6032:6032`; init-SQL;
- `cli` — bench-образ, `depends_on` src/rep/proxysql, общая сеть; имена сервисов `src`, `rep`, `proxysql`, `cli` **совпадают с ролями inventory**, поэтому одни и те же драйверы работают локально и на AWS;
- `ulimits` (nofile), `shm_size`, лимиты памяти, `restart: unless-stopped`; для drain — отдельный том `drain-snap`.

**`up.sh`:** генерирует `local/secrets.env` (`openssl rand -hex 12` для `SB_PW`, `CDC_PW`, `APP_PW`, `MON_PW`, `umask 077`), генерирует CA и серверный сертификат с SAN `src`, рендерит шаблоны в `local/rendered/`, поднимает compose и ждёт healthcheck. Секреты не попадают в git (`.gitignore`).

**`bootstrap.sh`:** создаёт БД и пользователей, готовит sysbench (8 таблиц, локально 1M), создаёт DuckDB-таблицы из `SHOW CREATE TABLE`, снимает позицию binlog, заливает данные через `mariadb-dump` внутри сети, включает CDC, ждёт `state=RUNNING` и `pending_records=0`, запускает гейт sha256. Это локальный аналог `cdcas_deploy.sh` stages `source`..`enable` без ssh.

**`run.sh`:** тонкая обёртка, которая выставляет `SRC_HOST=src`, `REP_HOST=rep`, `CLI_HOST=cli`, `PROXY_HOST=proxysql`, `RUNS_DIR=local/runs` и вызывает общий bench-код; сценарии `live`, `drain`, `paced`, `source`, `reports`, `hop`.

**`reset.sh`:** обязательное подтверждение, дамп томов перед удалением, отказ при активном прогоне.

### 8.5 Как не получить два набора скриптов

- Все драйверы и анализаторы вынести в `ansible/roles/bench/files` и `collect/files` и обращаться к ним по env-переменным (`SRC_HOST`, `REP_HOST`, `CLI_HOST`, `RUNS_DIR`, `TABLES`, `ROWS`, `RATE`, `SECS`, `SEED`, `LUA`); `local/run.sh` и Ansible-плейбук — только два способа заполнить эти переменные.
- Имена `src`, `rep`, `cli`, `proxysql` сделать общими: в compose это сервисы, в AWS — DNS-имена/инвентарь; тогда `ssh`-хелперы не нужны нигде.
- Локальный стенд не обязан использовать Ansible; допустим вариант «compose + те же bash-драйверы». Но конфиги (source/replica/z90/proxysql) должны шаблонироваться из одних и тех же Jinja-шаблонов или из `local/conf`, которые генерирует роль.
- Для локального запуска ролей можно использовать `ansible-playbook -i local/hosts.yml -c docker`, но это требует коллекции `community.docker`; проще прямые скрипты, пока стенд однохостовый.

### 8.6 Ограничения локальных чисел

- Диск homelab (NVMe) быстрее gp3 3000 IOPS / 125 MB/s; числа drain и компакции будут другими. Для сопоставимости — `io.max`/cgroup или fio-калибровка, но это отдельная задача.
- Ядра и память: на 8 vCPU нужно ставить `duckdb_max_threads` и `duckdb_memory_limit` как на AWS-реплике, иначе saturation-картина другая.
- Сеть loopback: время R1/R2/R3 и «хоп» ProxySQL не сравнимы с AWS; годится только для проверки логики и корректности.
- Архитектура: homelab, скорее всего, x86; статья — arm64; собирать оба варианта `.so`.
- Вывод: **локально — корректность и регрессии, AWS — цифры для отчёта.**


## 9. Следы старого Ansible (`perf_comparsion_scrpts/ansible/htap_duck/`)

### 9.1 Что искали и где

| Где | Как искали | Результат |
|---|---|---|
| Git-репозиторий | `git log --all`, `git ls-files`, поиск по именам | В репозитории **один коммит** `28cbcee` (initial import), 135 файлов. Каталогов `ansible/`, `htap_duck/`, `perf_comparsion_scrpts/` нет; история мелкая (grafted), старых веток нет |
| Домашний каталог macOS | `find` по `Projects`, `Downloads`, `Documents`, `Desktop` (глубина 6) для каталогов `htap_duck`, `perf_comparsion_scrpts`, `ansible` | Каталогов нет; единственный след — текстовые упоминания |
| Spotlight (имена и содержимое) | `mdfind -name htap_duck`, `mdfind perf_comparsion_scrpts`, `mdfind htap_duck` | Только `docs/CDC_APPLY_SPEED_AWS_PLAN.md`, `terraform/main.tf`, `measure/threads_rerun2/setup5b.sh` и заметки на Desktop. Каталога нет |
| Архивы | Поиск `*.tar.gz`, `*.tgz`, `*.tar`, `*.zip`, `*.7z` в тех же каталогах | Ни одного архива с наработками не найдено |
| Time Machine | Снимки `/Volumes/Backups of Mac/2026-12-13-*` (текущий Mac), ограниченный `find` по именам | Следов нет. Это снимки этой машины за 2026-12-13, а не старого AWS-хоста, где жил Ansible |
| Homelab-сервер | С этой машины недоступен; локального checkout `~/Projects/our_venture/{duckdb-engine,dt-plugin}` здесь тоже нет (движок лежит в `~/Downloads/cdc-engine`) | Не проверяли; если Ansible сохранился, то только там, на диске homelab |

### 9.2 Косвенные следы

- `terraform/main.tf:11` — backend указывает на `/home/ubuntu/aurora-gg-orthus-tidb-perftest/perf_comparsion_scrpts/infra/cdc-limits/terraform.tfstate.d`. Это старый путь того самого дерева, где жил Ansible.
- `measure/threads_rerun2/setup5b.sh:3` — `D=/home/ubuntu/aurora-gg-orthus-tidb-perftest/perf_comparsion_scrpts/deploy`, рядом `S=/tmp/claude-1000/.../scratchpad`. Тот же старый репозиторий и тот же стиль путей.
- `docs/CDC_APPLY_SPEED_AWS_PLAN.md:8-10` — описание: `perf_comparsion_scrpts/ansible/htap_duck/` содержал `site.yml`, `site_ready.yml`, инвентарь по тегу `cluster: htap-duck`, ставил MariaDB 11.4 из исходников и ProxySQL, использовал нативную репликацию `CHANGE MASTER`; для CDC-плагина не подходил без переделки.

### 9.3 Вывод

**Старый Ansible не найден.** Он жил на прежней машине (AWS control host) и утрачен вместе с ней; в git его никогда не было, на локальных дисках и в архивах следов нет. Роли `common`, `mariadb`, `duckdb_engine`, `cdc_plugin`, `proxysql`, `bench`, `collect` пишутся заново. Из старого стенда имеет смысл восстановить только идеи: базовые пакеты и `perf`-настройки, установка ProxySQL, группировка инвентаря; нативная репликация и сборка MariaDB 11.4 из исходников больше не нужны.

Если есть доступ к homelab-серверу, стоит проверить один раз: `find /home -type d -name htap_duck 2>/dev/null` и старые каталоги `~/aurora-gg-orthus-tidb-perftest`, `~/perf_comparsion_scrpts`. С этой машины такой доступ не проверялся.


## 10. Секреты

### 10.1 Откуда сейчас берутся пароли

| Что | Механизм | Где | Права |
|---|---|---|---|
| `SB_PW`, `CDC_PW` (кластер 2) | `umask 077`, `openssl rand -hex 12`, запись в `secrets.env` | `cdc2_01_setup.sh:6-10` | `secrets.env` 600, каталог `bench-artifacts` вне git |
| `SB_PW`, `CDC_PW` (apply speed) | то же | `cdcas_deploy.sh:30-32` | `secrets.env` 600 |
| `APP_PW`, `CDC_PW`, `MON_PW`, `BENCH_PW` (статья) | то же, четыре пароля | `cdcart_deploy.sh:21-23` | `secrets.env` 600 |
| TLS CA и серверный ключ | `openssl genrsa`/`req`/`x509`, `chmod 600` | `cdc2_02_db.sh:7-17`, `cdcas_deploy.sh` stage `tls_source`, `cdcart_deploy.sh` stage `source` | `*.pem` 600 на control host; `server-key.pem` на сервере 0640 root:mysql |
| Пользователи MySQL | SQL-файлы с паролями из `secrets.env` | `cdc2_02_db.sh` (`source_users.sql`, `replica_users.sql`), `cdcas_deploy.sh`, `cdcart_deploy.sh` | 600; `cdcart` удаляет файл на сервере, `cdc2`/`cdcas` оставляют |
| Пароль клиента | `client_env.sh` / `client.env` | `cdc2_03_prepare.sh:22-25`, `cdcas_deploy.sh:141-144`, `cdcart_deploy.sh` stage `client` | 600; копируется на клиент |
| Пароль CDC | вписан в `z90-duckdb-cdc.cnf` (`duckdb-cdc-source-password`) | `cdc2_05_enable.sh`, `cdcas_deploy.sh` stage `enable`, `cdcart_deploy.sh` stage `enable` | 600 при создании, на сервере 0640 root:mysql |
| ProxySQL admin | `admin/admin` — дефолт, нигде не меняется | `cdcart_deploy.sh:118`, `measure/threads_rerun2/setup5b.sh:15` | фактически публичный пароль |
| ProxySQL monitor | `MON_PW` в ProxySQL, но `monitor/monitor` в сборщике лага | `cdcart_deploy.sh:119-120`, `measure/pr17_htap/lag.sh:7` | рассогласовано |

### 10.2 Что нельзя коммитить

- `secrets.env` (все варианты: `secrets*.env`, `.env`), `client_env.sh`, `client.env`, `env.sh`;
- `*.cnf`, потому что `z90-duckdb-cdc.cnf` содержит пароль CDC; `*.pem`, `*.key`, `*.crt`, `*.p12`, каталоги `tls/` и `rendered/`;
- `*.tfstate`, `*.tfstate.*`, `*.tfstate.backup`, `.terraform/`, `terraform.tfstate.d/`, планы `*.plan`;
- `hosts*.json` и любые inventory с публичными IP; `*.log`;
- приватные SSH-ключи, `known_hosts` с чужими ключами, любые `AWS_*` и `AKIA*`.

Текущий `.gitignore` закрывает `*.tfstate`, `.terraform/`, `terraform.tfstate.d/`, `*.plan`, `*.log`, `secrets.env`, `*.cnf`, `env.sh`, `hosts*.json`. **Не закрыты:** `*.pem`, `*.key`, `*.crt`, `client_env.sh`, `client.env`, `.env`, `tls/`, `rendered/`, `*.p12`, `secrets*.env` (кроме точного `secrets.env`). Это надо добавить до первого пуша с локальным стендом.

Проверка текущего состояния: в 135 tracked-файлах нет `secrets.env`, `*.cnf`, `*.pem`, приватных ключей и строк вида `AKIA...`; пароли в скриптах только генерируемые (`openssl rand`), кроме дефолтного `admin/admin` и `monitor/monitor`. Это не отменяет проверку в CI: один случайный `git add -A` после локального прогона добавит `secrets.env` или `tls/`.

### 10.3 Слабые места

1. **Пароли в аргументах команд.** `mysql -p...`, `mariadb-dump -p...`, `sysbench --mysql-password=...` видны в `ps` и в логах. Нужны `--defaults-extra-file` с 600 либо переменные окружения, но не argv.
2. **`admin/admin` у ProxySQL** и рассогласованный `monitor`: сменить admin-пароль, задать один `MON_PW` и использовать его и в ProxySQL, и в `lag.sh`.
3. **Секреты не ротируются и не удаляются** после сноса стенда; `secrets.env` живёт на control host бессрочно. Нужен `rotate` и `cleanup` в плейбуке.
4. **`source_users.sql` остаётся на сервере** в `cdc2`/`cdcas` (600, но лишний файл); `cdcart` его удаляет — сделать так везде.
5. **`mysql_native_password`** для `duckdb_cdc` — устаревшая схема; TLS обязателен (`REQUIRE SSL`), но лучше перейти на современный плагин аутентификации, если поддерживается.
6. **`StrictHostKeyChecking=no`** — не секрет, но отключает проверку хоста; в Ansible использовать `known_hosts` из инвентаря.
7. **Нет `no_log`**, потому что нет Ansible; в ролях все задачи с паролями и секретами обязаны иметь `no_log: true`.

### 10.4 Что добавить в CI

Минимум — два независимых гейта на каждый PR и push в `main` и `infra/rework`:

1. **Сканер секретов** (`gitleaks` или `trufflehog`) по полной истории. Важно: текущий клон grafted (один коммит), в CI нужен `fetch-depth: 0`, иначе история не проверяется.
2. **Запрет опасных файлов в индексе:** `git ls-files` не должен содержать `secrets*.env`, `client_env.sh`, `client.env`, `*.cnf`, `*.pem`, `*.key`, `*.p12`, `*.tfstate*`, `env.sh`, `hosts*.json`, `tls/`, `rendered/`.
3. **Regex-гейт** как дешёвый fallback (одна команда, без переносов):

```bash
git grep -nE "AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|aws_secret_access_key|mysql_native_password USING PASSWORD" -- . && exit 1 || true
```

4. **Pre-commit hook** с тем же набором, чтобы не ловить это только в CI.
5. **GitHub secret scanning и push protection** включить в настройках репозитория. Для private-репозитория это может требовать GitHub Advanced Security; если недоступно — остаются gitleaks и regex.

Пример job:

```yaml
name: secrets
on: [push, pull_request]
jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: gitleaks/gitleaks-action@v2
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
      - name: forbidden files
        run: |
          if git ls-files | grep -E "(^|/)(secrets[^/]*[.]env|client_env[.]sh|client[.]env|env[.]sh|.*[.](pem|key|crt|p12|cnf|tfstate))$"; then
            echo "forbidden file in git index"; exit 1;
          fi
```

6. **После инцидента:** если секрет уже попал в коммит, недостаточно удалить файл — нужны `git filter-repo`, ротация пароля или ключа и запись в CHANGELOG.

### 10.5 Что сделать сразу

- дописать `.gitignore`: `*.pem`, `*.key`, `*.crt`, `*.p12`, `client_env.sh`, `client.env`, `.env`, `tls/`, `rendered/`, `secrets*.env`;
- сменить `admin/admin` ProxySQL на пароль из `secrets.env`;
- свести `monitor` к одному паролю;
- перевести `mysql`, `mariadb-dump` и `sysbench` на `--defaults-extra-file`;
- в Ansible-ролях — `no_log: true` на всех задачах с паролями и `assert`, что пароль не пустой;
- в `local/up.sh` — генерация `local/secrets.env` с `umask 077` и `.gitignore` на него;
- включить gitleaks и проверку `git ls-files` в CI до первого пуша локального стенда.


## 11. Опасное наследие: что нельзя переиспользовать как есть

### 11.1 Фиксированный rand-seed

**Где:**

- `cdc2_03_prepare.sh:25` и `cdcas_deploy.sh:146` — `--rand-seed=42299` при prepare;
- `cdc2_oc_drain.sh:69` и `cdc2_ckl_drain_kmb.sh:69` — `--rand-seed=${SEED:-777}` при заливке бэклога;
- `cdc2_05_ladder_v4.sh:85` — `--rand-seed=$R`, то есть seed равен ставке rate;
- `cdc2_source_max.sh:15` — `--rand-seed=$((4242 + i))`;
- `cdc2_ckl_session2.sh` и `cdc2_oc_probe3.sh` — seed из наносекунд (уже лучше), `cdcas_*` — из `date` (тоже лучше).

**Риск.** Все прогоны с одним seed воспроизводят одну и ту же последовательность транзакций и одни и те же строки. Для парного A/B это может быть плюсом, но тогда это нужно объявлять явно и чередовать порядок. Сейчас же:

- разные варианты плагина на одной ставке получают идентичный поток (seed = rate), поэтому сравнение смещено в пользу «одинаковой» работы и не ловит зависимость от данных;
- повторные drain-прогоны проигрывают один и тот же бэклог, поэтому разброс между прогонами занижен;
- seed не пишется в run-метаданные, и через месяц невозможно понять, какие прогоны парные, а какие независимые.

**Как правильно:** `BENCH_SEED` из env; по умолчанию случайный (`date +%s%N`); для парных A/B — один seed на пару, с записью в `run.json` и чередованием порядка; для независимых повторов — разные seed; все seed логировать. Отдельно запретить `--rand-seed=rate` как неявную корреляцию.

### 11.2 Отсутствие локов между прогонами

**Есть `flock`:** `cdc2_oc_drain.sh`, `cdc2_ckl_drain_kmb.sh`, `cdc2_ckl_session2.sh`, `cdc2_final_live3.sh`, `cdc2_oc_probe3.sh`, `cdc2_restore_baseline.sh`, `cdc2_source_max.sh` (все — на `cluster2.lock`, то есть только для кластера 2).

**Нет локов:** `cdcas_live.sh` и все его варианты, `cdcas_srconly*.sh`, `cdcas_paced*.sh`, `cdcas_drain_session.sh`, `cdc2_05_ladder_v4.sh`, `measure/threads_rerun*/ch_step.sh`, `measure/pr17_htap/run.sh`. План прямо требует «на каждом стенде свой лок, ничего не гоняем вдвоём», но в `cdcas_*` этого нет.

**Что ломается при параллельном запуске:**

- два прогона на одном стенде одновременно меняют `duckdb_max_threads`, `duckdb_memory_limit`, `max_connections`, `max_prepared_stmt_count` через `SET GLOBAL`;
- `pkill -x mpstat` и `pkill -x iostat` в `cdcas_live*.sh` и `cdcas_srconly*.sh` убивают сборщики другого прогона;
- `pr17_htap/run.sh` делает `DELETE FROM mysql_query_rules` и `LOAD ... TO RUNTIME`, снося правила другого сценария;
- `cdcas_rep_set.sh` перезапускает реплику, пока другой прогон пишет;
- drain-скрипты останавливают MariaDB и копируют datadir, пока другой прогон читает.

**Как правильно:** лок на stand (`flock -n /run/cdc-bench/<stand>.lock`), в lock-файле — label и pid; `run.sh` и Ansible-роль `bench` проверяют лок до старта; параллельные сценарии — только на разных стендах; ProxySQL-правила — либо отдельный инстанс на сценарий, либо атомарная замена с проверкой, что других прогонов нет.

### 11.3 Удаление данных без бэкапа

**Где:**

- `cdc2_oc_drain_node.sh:16`, `cdc_drain_node_fancy_kmb.sh:16`, `cdcas_drain_node.py:21` — `rm -rf /var/lib/mysql`, затем копирование из единственного снимка `drain_snap`;
- `measure/threads_rerun/resnap.sh:22` и `threads_rerun2/resnap.sh` — `find /var/lib/mysql/duckdb_cdc -mindepth 1 -delete`, пересоздание таблиц, перезаливка;
- `cdcas_src_tmpfs.sh` — `PURGE BINARY LOGS`, `mount --bind /dev/shm/mysql`, обратный `rsync` и `umount`;
- `cdcart_deploy.sh` — `DROP TABLE IF EXISTS` на реплике; `cdcas_deploy.sh` — пересоздание таблиц;
- `cdc2_restore_baseline.sh` — удаляет `/usr/lib/mysql/plugin/duckdb_cdc.so` и конфиги, ставит старый плагин; без `trap`.

**Риск.** Снимок `drain_snap` — единственная копия данных реплики. Он снимается `cp -a` при остановленном сервере, но без проверки целостности, без checksum и без отдельного диска. Если копия оборвалась или диск переполнился, после `rm -rf /var/lib/mysql` восстановить нечего. Конфиг сохраняется (`drain_orig/conf.d`), данные — нет. `resnap` удаляет spool и таблицы, не спрашивая.

**Как правильно:** снимать копию на отдельный том или EBS snapshot; считать sha256/размер до и после; не удалять оригинал, пока снимок не проверен; держать `trap` на восстановление; destructive-операции — только с `ALLOW_DESTRUCTIVE=1` и тегом `danger`; в `reset.sh` локального стенда — обязательный дамп томов.

### 11.4 `kill -9` и chaos-сценарии

`cdc2_killer.sh`, `cdc2_killer_flush.sh`, ветки `kill9`, `kflush`, `konline@` в `cdc2_oc_drain_node.sh` и `cdc_drain_node_fancy_kmb.sh`, `cdc2_ckl_session2.sh` — убивают `mariadbd` в случайный момент или в фазе `FLUSHING`. Это допустимо только на одноразовом стенде: после серии kill-тестов база и spool могут быть в состоянии, которое нельзя сравнивать с чистым прогоном. Нужен отдельный `chaos.yml`, тег `danger`, явное подтверждение и пересоздание стенда после серии.

### 11.5 tmpfs и bind-mount datadir источника

`cdcas_src_tmpfs.sh` переносит datadir источника в `/dev/shm` через `mount --bind`, предварительно чистит binlog. При перезагрузке, заполнении `/dev/shm` или прерывании скрипта источник остаётся с раздвоенным datadir; данные, записанные в tmpfs, теряются. Скрипт не идемпотентен, без `trap`, выполняется от root. Допустим только на одноразовом source и только вручную; на общем стенде — запрещён. Для реплики временные файлы DuckDB лучше ограничивать `duckdb_max_temp_directory_size`, а не переносить весь datadir.

### 11.6 Глобальное состояние и чужие процессы

- `SET GLOBAL max_connections`, `max_prepared_stmt_count`, `duckdb_max_threads`, `duckdb_memory_limit`, `duckdb_max_temp_directory_size` меняются без гарантированного восстановления. Часть скриптов восстанавливает значение в конце (`go_threads4.sh`, `run_c.sh`), часть — нет; при прерывании значения остаются.
- `pkill -x mpstat` / `iostat` / `vmstat` в `cdcas_live*.sh` и `cdcas_srconly*.sh` не различает свои и чужие процессы.
- `DELETE FROM mysql_query_rules` в `pr17_htap/run.sh` — глобальная операция ProxySQL.
- `DROP VIEW`, `DROP TABLE` в `ch_load.sh`, `resnap.sh` — общие таблицы `sbtest`.

**Как правильно:** настройки — через отдельный инстанс/сессию или с сохранением и восстановлением в `block/rescue`; сборщики — по pid-файлу, а не `pkill`; ProxySQL-правила — на отдельном инстансе или с проверкой отсутствия других прогонов; таблицы — в отдельной БД на прогон.

### 11.7 Нет `trap`, идемпотентности и проверки версий

- `cdcas_deploy.sh` и `cdcart_deploy.sh` останавливают MariaDB и пишут конфиги без `trap`; ошибка на середине оставляет сервер остановленным или полуконфигурированным. `trap` есть только в drain-скриптах (и не спасает от `SIGKILL`).
- Повторный запуск: TLS генерируется только если файла нет; пользователи `IF NOT EXISTS`; позиция binlog в `snapshot_position.txt` может остаться от прошлого запуска; enable делает restart.
- Нет `assert` на версию MariaDB 13.2.1, версию пары `.so`, наличие `libatomic1`; `cdc2_*` вообще ставят 11.4.14.
- `cdcart_deploy.sh` качает arm64-пакет ProxySQL безусловно; на x86-стенде это падает. `setup5b.sh` качает arm64 Go.

**Как правильно:** Ansible `block/rescue/always`, handlers, `assert` версий и sha256 артефактов, `no_log`; один источник версии (group_vars); проверка архитектуры перед скачиванием пакета.

### 11.8 Прочее

- `StrictHostKeyChecking=no` и `UserKnownHostsFile=/dev/null` — 56 вхождений; MITM и подмена хоста не детектируются.
- TLS-сертификаты живут 30 дней; CA-ключ остаётся на control host; ротации нет.
- `mysql_native_password` для CDC-пользователя — устаревшая схема аутентификации.
- `rm -rf $CONF` в drain-скриптах и restore: при отсутствии `drain_orig` конфиг будет удалён, сервер не стартует.
- Многие скрипты требуют root/sudo без ограничений; в Ansible это `become: true` на конкретные задачи, а не на весь play.
- `duckdb.cnf` отсутствует в репозитории и игнорируется (`*.cnf`), но без него deploy реплики неполон; нужен шаблон в роли.


## 12. Что проверено, что нет, что осталось

### 12.1 Проверено

- прочитаны все 48 файлов `deploy/` (41 `.sh`, 5 `.py`, 2 `.lua`), для каждого определены назначение, статус, дубли, захардкоженные значения и внешние зависимости;
- проверены ссылки на соседние файлы: найдены 5 отсутствующих (`cdc_node_collect.sh`, `cdc2_05_ladder_mp.sh`, `cdc_ckpt_queryloop.sh`, `cdc_drain_analyze.py`, `cdc2_oc_node.sh`);
- прочитаны `main.tf` и все 20 tfvars, сопоставлены кластеры, машины, AMI, workspace и дубли; отмечены 13 дефектов `main.tf` с номерами строк;
- прочитан план `docs/CDC_APPLY_SPEED_AWS_PLAN.md`, все 64 файла `measure/`, найдены 18 точных дублей и зависимость от `env.sh`/`~/bench`;
- сверено с docs движка в локальном checkout (`cdc-apply-speed-changes.md`, `cdc-experiments.md`): что уже снято и какие цифры подтверждены;
- прочитана процедура статьи DBTrail и два поста ProxySQL, сопоставлены железо, версии, нагрузка, три отчёта, правила ProxySQL и метрики;
- проверено состояние git: один коммит `28cbcee`, 135 tracked-файлов, ветки на одном коммите, секретов в индексе нет;
- проверены `.gitignore` и все места генерации паролей/ключей;
- выполнен поиск старого Ansible по локальным дискам, Spotlight, архивам и снимкам Time Machine — не найден.

### 12.2 Не проверено

- в AWS не ходили, `terraform apply/plan/validate` не запускали; состояние workspace и наличие инстансов не проверяли (по плану все workspace были пусты, но это данные на дату плана);
- ни один bash-скрипт не исполнялся (правила задачи); выводы о работоспособности — по чтению кода, а не по запуску;
- сырые результаты замеров (`bench-artifacts/cdc-limits/...`) недоступны, поэтому цифры взяты из docs движка и плана, а не пересчитаны;
- homelab-сервер с этой машины недоступен; старый Ansible на нём не искали;
- сборка плагина и загрузка `ha_duckdb.so`/`duckdb_cdc.so` не проверялись, `libatomic1` — вывод по документации и известному поведению, а не по запуску;
- Time Machine проверен ограниченным `find` по именам, а не полным перебором (снимки относятся к текущему Mac, а не к старому AWS-хосту).

### 12.3 Что осталось сделать (по приоритету)

| # | Задача | Зачем | Критерий готовности |
|---|---|---|---|
| 1 | Terraform-модуль + envs (уже в работе) | убрать backend-путь, личные CIDR/ключ, дубли форм | `terraform plan` в чистом env; inventory на выходе; формы as2-build/as3-big/as5/limits4-arm сохранены |
| 2 | Роли `common` и `mariadb` | база для обоих стендов | локальный стенд поднимается, 13.2.1 и TLS на месте |
| 3 | Роли `duckdb_engine` и `cdc_plugin` | целевая пара `.so` и CDC | `Duckdb_cdc_state=RUNNING`, гейт sha256 проходит |
| 4 | `local/` (compose + up/bootstrap/run/reset) | быстрый цикл без AWS | статья 400 tps и drain проходят локально на 8×1M |
| 5 | Роли `bench` и `collect` | перенос замеров и анализа | те же сценарии, что в `deploy/`, с локом и seed в run.json |
| 6 | Восстановить/переписать 5 отсутствующих скриптов | без них лесенка и drain-анализ не работают | файлы есть или заменены тасками |
| 7 | Локи, seed, единый run-каталог | воспроизводимость | два параллельных запуска на одном стенде невозможны; seed в метаданных |
| 8 | Секреты: `.gitignore`, CI, ProxySQL admin, monitor | не слить пароли | gitleaks и `git ls-files`-гейт зелёные; admin не `admin` |
| 9 | Отчёт по замерам в `docs/` | цифры не должны жить только на старом хосте | `docs/`-отчёт с таблицами и ссылками на сырые данные |
| 10 | Решение по статье: DBTrail или только наш CDC; `hop.sh` | понять, что именно повторяем | явно записано в docs, скрипт hop есть или осознанно не нужен |
| 11 | Архив/удаление legacy после миграции | не тащить 11.4.14 и chaos в новые роли | legacy в `docs/archive/`, из ролей не вызывается |

### 12.4 Что изменено этим отчётом

Только создан `docs/infra-review.md`. Ни один файл `deploy/`, `terraform/`, `measure/` не изменялся, не удалялся и не переписывался; ничего не запускалось, в AWS не ходили.

## Приложение A. Быстрый справочник

| Параметр | Значение |
|---|---|
| Целевая MariaDB | **13.2.1** из `archive.mariadb.org/mariadb-13.2.1/repo/ubuntu noble`; 12.3.4 — только запасной вариант для демо |
| Плагин | релиз **v2.0.1** (вводные задачи); план говорит 2.0.2 — проверить и зафиксировать одну версию; два модуля `ha_duckdb.so` + `duckdb_cdc.so`; нужен `libatomic1` |
| DuckDB | 2.0.1 (сабмодуль `third_parties/duckdb` `8d78114e`) |
| ProxySQL | 3.1.12 (`proxysql_3.1.12-ubuntu24_arm64.deb`; для x86 нужен amd64-пакет) |
| sysbench | 1.0.20, `oltp_read_write.lua` в `/usr/share/sysbench` |
| CH-benCH | go-tpc, Go 1.25.4 (arm64 в `setup5b.sh`), 100 складов |
| AWS | `us-east-1`, `us-east-1c`; ключ `orthus-bench-20260728T1639Z`; AMI x86 `ami-0b9493369813fed42`, arm64 `ami-04766a25e3caffdc1` |
| Железо статьи | src m7g.2xlarge, rep m7g.2xlarge (сборка на c7g.8xlarge), cli m7g.xlarge; gp3 200/200/40 GB, 3000 IOPS / 125 MB/s |
| Порты | 3306 MariaDB; 6032 ProxySQL admin; 6033 app; 6034 AP (CH-benCH); 3309 DBTrail (статья) |
| Пути | `/srv/cdc` (кластер 2), `/srv/as` (apply speed), `/home/ubuntu/bench-artifacts/cdc-limits/<stand>`, `/var/lib/mysql/{__duckdb.db,__duckdb.db.wal,duckdb_cdc,duckdb_tmp}`, `/etc/mysql/mariadb.conf.d/{97-replica-base.cnf,98-duckdb.cnf,99-cdc-source.cnf,z90-duckdb-cdc.cnf,zzz-par.cnf,zz-par.cnf}` |
| Пользователи | `bench` (нагрузка), `loader` (заливка), `app` (чтение), `monitor` (лаги), `duckdb_cdc` (CDC, `REQUIRE SSL`), ProxySQL `admin` |
| Константы стенда | 8 таблиц, 10M строк, бэклог 3–4M tx, stream `cdc-limits`/`cdc-as2`/`cdc-art`, server-id 101/112405/3 |

## Приложение B. Внешние зависимости

| Зависимость | Где нужна | Кто ставит |
|---|---|---|
| sysbench 1.0.20 | prepare, live, drain, saturation, статья | `cdcas_s1_base.sh` (distro-пакет); `cdcart_deploy.sh` не ставит |
| `mariadb-client`, `mariadb-dump` | deploy, snapshot, заливка | apt в `cdc2_01_setup.sh`, частично в `cdcart_deploy.sh` (только client) |
| ProxySQL 3.1.12 deb | статья | `cdcart_deploy.sh` скачивает с GitHub, только arm64 |
| Go 1.25.4 и исходники go-tpc | CH-benCH | `setup5b.sh`, из scratchpad-пути |
| `perf`, `gdb`, `strace`, `sysstat`, `iotop` | профилирование и сбор | `cdcas_s1_base.sh`, `cdc2_01_setup.sh` |
| `mariadb-test` (`std_data`) | TLS для `drain.py` | `cdcas_s1_base.sh` |
| `openssl` | TLS | `cdcas_s1_base.sh`, `cdc2_01_setup.sh` |
| UDF `run_in_duckdb` | DDL, `CHECKPOINT`, `pos.sql` | сам плагин движка |
| python3 | анализаторы и `cdcas_drain_node.py` | базовый образ Ubuntu |
| **`libatomic1`** | загрузка `ha_duckdb.so` | **не ставит ни один скрипт** — добавить в `common`/`duckdb_engine` |

## Приложение C. Где что искать в репозитории

| Что | Файл |
|---|---|
| План замеров | `docs/CDC_APPLY_SPEED_AWS_PLAN.md` |
| Статья и ProxySQL | `deploy/cdcart_deploy.sh`, `measure/pr17_htap/run.sh` |
| Apply speed deploy | `deploy/cdcas_deploy.sh`, `deploy/cdcas_s1_base.sh` |
| Drain | `deploy/cdcas_drain_session.sh`, `deploy/cdcas_drain_node.py` |
| Live/paced/source-only | `deploy/cdcas_live.sh`, `deploy/cdcas_paced.sh`, `deploy/cdcas_srconly4.sh` |
| Метрики | `deploy/cdcas_collect2.sh`, `deploy/cdcas_analyze.py` |
| Старый стенд | `deploy/cdc2_*`, `deploy/cdc_drain_node_fancy_kmb.sh` |
| Terraform | `terraform/main.tf`, `terraform/*.tfvars` |
| Замеры | `measure/pr17_htap/`, `measure/threads_rerun/`, `measure/threads_rerun2/` |

---

Отчёт подготовлен для переноса инфраструктуры в `terraform/{modules,envs}`, `ansible/{roles,playbooks,inventories}` и `local/`. Все замечания — предложения; ничего в репозитории не менялось, кроме этого файла.
