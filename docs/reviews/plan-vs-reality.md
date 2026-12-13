# План работ против фактического состояния

**Снимок:** 2026-12-14 00:52 CET.
**План:** `/Users/aleksei/Desktop/transcription_output_2026-12-12/aleksei_tasks_2026-12-12.md` (далее «план»; ссылки `план:NN` — строки этого файла). В шапке плана стоит «Обновлён 14.12.2026, 01:00», фактический mtime файла — 00:37:48, то есть план написан до сегодняшних правок и ревью.
**Репозиторий:** `cdc-bench-infra`, `main`, HEAD `28503be` (2026-12-14 00:38).
**Рабочее дерево грязное:** на момент снимка другой агент правил `bench/*` (mtime 00:46–00:52) и добавил `bench/branching/run_raw_branch.sh`, `bench/tools/sql_digest.py` и пять новых `docs/reviews/*.md` (ansible, security, terraform, perf-optimizations, docs-consistency); к 00:53 к ним добавились `branching-harness-review.md` и `local-stand-review.md`. Всё, что ниже помечено «HEAD», относится к коммиту `28503be`; формулировка «в рабочем дереве» — к снимку 00:52. Эти правки не закоммичены и в замеры/план не входят.

## Короткий вывод

1. **Шаги 3–5 отмечены «готово» преждевременно.** Локальная пара `.so` отсутствует, реплика поднята в режиме analytics без CDC, `local/artifacts` пуст; числа из `measurements-local` не восстановимы, а условия «8×1M» противоречат текущему стенду (8×100k).
2. **Замер C недействителен для запроса 03:** старый `03_order_by_k.sql` не матчился правилом и уходил в OLTP; проверка маршрута на HEAD (`LIKE` по digest с литералами) не могла пройти. Правки появились только в незакоммиченном рабочем дереве (00:46–00:52), после замеров.
3. **Ansible для AWS не готов:** A2 (ключ TLS 0600 root:root при `mariadbd` под `mysql`) и три блокера `ansible-review` (R1 handler, R2 позиция binlog, R3 генератор инвентаря). «ansible-lint 0 failures» — верно, но он не ловит эти runtime-ошибки.
4. **Бранчинг и GPU — каркас, а не измерения:** XFS/reflink в коде нет (только Btrfs-плечо), у GPU нет `backends/sirius.sh`, B/C выходят с кодом 3.
5. **Шаг 8 («демо-стенд, не начато») — единственный, где статус плана совпадает с фактом.** Шаг 9 заблокирован не только оплатой, но и A2/R1–R3/TF-13/TF-16.

## 0. Метод и границы

| Проверка | Результат |
|---|---|
| `tests/smoke.sh` (репозиторный смоук) | **29 PASS, 0 FAIL, 1 SKIP** (пропущен только `envs/archive` без `.tf`); terraform fmt + validate для модуля и четырёх env, ansible syntax 7/7, yaml/compose/secrets — чисто |
| `scripts/check-repo.sh` | **OK, 0 пропущенных**: fmt, ansible syntax (6 плейбуков), yaml (81 файл), compose, markdown (28 файлов) |
| `bench/tests/smoke.sh` | OK: статические проверки харнесса проходят |
| `bench/branching/tests/smoke.sh` | **45 проверок OK** (сам скрипт предупреждает: зелёный смоук означает «код согласован», а не «сценарий работает на хосте») |
| Локальный docker-стенд | 4 контейнера up (source, replica, client, proxysql); ProxySQL 3.0.13-613-ge49994f |
| `bash local/check-routing.sh` | **проходит**: report -> hostgroup 30, OLTP -> 10; план §4 про версию и правило подтверждается |
| Живые пробы ProxySQL (read-only, только `stats_mysql_query_digest`) | одиночная строка `SELECT id,k ...` -> hostgroup 30; та же строка с переносами (старый файл `03`) -> hostgroup 10; `LIKE 'SELECT k % 100 AS bucket...'` по `digest_text` -> 0 строк |
| Проверка стенда по SQL | `SELECT COUNT(*) FROM cdc_bench.sbtest1` = **100000**; на реплике только `sbtest3` (3 строки), CDC-плагина нет |
| GPU-репозиторий | склонирован read-only в `/tmp`; план и каркас есть, GPU-бэкенда нет |
| `homelab_gpustack.gpu_status` | брокер idle, модель не загружена; при этом `external_bytes` ≈ 49 ГБ, `available_llm_bytes` = 0 |
| PR #24 | `gh`: **OPEN**, head `cdc-apply-speed`, API на голове PR = **10** |

**Не проверялось:** homelab (по правилу задачи ничего не запускалось), AWS, `terraform apply`, живые прогоны. Ничего не коммитилось, код не правился. Числа плана не перемерялись.

## 1. Таблица «пункт плана -> факт -> вердикт»

| # | Пункт плана | Факт | Вердикт |
|---|---|---|---|
| 1 | Ревизия `cdc-bench-infra` — готово (`план:10`, `план:24`) | `docs/infra-review.md` — это ревизия **коммита `28cbcee`**, то есть legacy-состояния до переписывания (`docs/infra-review.md:3-4`). После неё появились `docs/reviews/2026-12-13-pre-bench-review.md` (5 блокеров), `bench-harness-review.md` (2 блокера), а сегодня — `ansible-review.md` (3 блокера), `security-review.md`, `terraform-review.md`; план их не упоминает. | **устарело/неполно** |
| 2 | Terraform: модуль и формы — готово (`план:11`) | Модуль `bench-cluster` и env `arm-article`, `fast-x86`, `one-node`, `build` есть; `terraform fmt` и `validate` проходят (смоук: 6 PASS, 1 SKIP). Но `make inventory` ссылается на несуществующий путь (`Makefile:68`), в четырёх env побайтно одинаковы `main.tf`/`variables.tf`/`outputs.tf`, CI не запускает `terraform validate` (`ci.yml:75-79`). | **верно по validate, неполно** |
| 3 | Ansible: роли для локального и AWS-стендов — готово (`план:12`) | 7 ролей и 7 плейбуков есть, syntax-check 7/7; по `docs/reviews/ansible-review.md` ansible-lint production даёт 0 failures. Но там же **3 блокера**: handler без роли (`site.yml:48-56`), `site.yml` не снимает позицию binlog (`:52-55`), генератор инвентаря не читает собственный output (`from_terraform.py:211-217`); плюс старый блокер A2 (права TLS-ключа). | **неполно; для AWS не готово** |
| 4 | Сборка тройки (MariaDB 13.2.1 + движок + CDC, API 10) — готово (`план:13`) | Стенд поднят, но **в режиме analytics**: `local/status.sh` пишет «release DuckDB engine, no CDC module», `CDC absent`; каталог `local/images/mariadb/duckdb-pair/` отсутствует, `up.sh --pair` падает на `require_pair_files` (`up.sh:97-125,231-236`); `local/artifacts` пуст. API 10 относится к PR #24, но артефактов пары нет. | **неполно/устарело** |
| 5 | Локальный замер перфа и ProxySQL A–E — готово, числа в работе (`план:14`) | Числа в `docs/measurements-local.md` совпадают с планом, но **сырых артефактов нет** (`local/artifacts` пуст, а документ ссылается на `local/artifacts/bench/...`); условия «8×1M» противоречат `docs/bench-methodology.md:347` (локально 8×100k) и фактическому стенду (100 000 строк); в замерах C запрос 03 уходил в hostgroup 10, а проверка маршрута на HEAD не могла пройти. | **неполно/устарело; числа требуют перепрогона** |
| 6 | Бранчинг: харнесс — код готов, прогонов не было (`план:15`) | Харнесс есть, 45 статических проверок проходят, прогонов действительно нет. Но XFS-плеча через reflink в коде нет: `--fs xfs` — это внешняя ФС образа (`prepare_fs.sh:48`), внутри всё равно Btrfs (`bench/branching/README.md:370`); `docs/branching-bench-plan.md:1233-1266` перечисляет недостающие M1/M2/M3/M4. | **неполно (готов только Btrfs-путь)** |
| 7 | GPU-аналитика: план и код готовы, в отдельном репо (`план:16`) | Репозиторий есть, план и харнесс (A/A′/B/C, check_env, prepare_data, run, summarize) есть. Но GPU-бэкенд — заглушка: `backends/gpu_stub.sh` выходит с кодом 3, `README.md:55-58` прямо говорит, что `backends/sirius.sh` нет; B/C не могут дать числа. `sirius_status()` описан в плане, но автоматической проверки в коде нет. | **неполно: каркас готов, измерения B/C невозможны** |
| 8 | Ansible демо-стенда + контракт Александру — не начато (`план:17`, `план:87`) | Ролей `grafana`/`snapshot` нет, инвентаря `magento` нет, переменных `oltp_host`/`analytics_host`/`proxysql_host`/`mode` в репозитории нет. | **верно** |
| 9 | AWS: отложено в конец (`план:18`, `план:91`) | Отложено — верно. Но блокирует не только оплата: A2 (TLS), R1–R3 (Ansible), TF-13/TF-16 (Makefile/квоты), устаревший `docs/CDC_APPLY_SPEED_AWS_PLAN.md` (API 8, старые скрипты и tfvars). | **неполно (причина блокировки шире, чем в плане)** |

### 1a. Проверка чисел из `план:36-43`

| Строка плана | Что в плане | Что в репозитории | Вердикт |
|---|---|---|---|
| `план:38` | live 1391 tx/s, источник 1378, лаг p95 2 с, догон 4,8 с, 8×1M | Совпадает с `docs/measurements-local.md:31`; но артефактов нет, а размер фикстуры в документах противоречив (8×1M против 8×100k) | **числа совпадают с документом, но не подтверждены** |
| `план:39` | drain 49–74k на бэклоге ~250k | В `docs/measurements-local.md:32` только 74 139 на 276 389; 49k нигде нет, калибровка даёт 6,3–34,9k (`:88-90`), разброс 5,5× | **неполно: нижняя граница 49k не подтверждена** |
| `план:40` | ProxySQL на OLTP 1141 -> 909 TPS, p95 4,3 -> 5,9, 3 прогона | Совпадает с `docs/measurements-local.md:45-51`; артефактов нет | **совпадает, но не восстановимо** |
| `план:41` | ProxySQL + отчёты 796 TPS, p95 10,8 | Совпадает с документом; но в C запрос 03 уходил в OLTP, поэтому «отчёты на реплике» верно не для всего набора | **неполно/частично недействительно** |
| `план:42` | DuckDB быстрее InnoDB в 18–64 раза | Совпадает с таблицей `docs/measurements-local.md:57-68`; 03-я строка «через прокси» измеряла InnoDB под нагрузкой, а не DuckDB | **в основном верно, 03 требует оговорки** |
| `план:43` | `ORDER BY k LIMIT 20` медленнее в 14 раз | Совпадает с документом; конкретная пара «D через прокси» для 03 была не DuckDB, поэтому вывод держится на прямом D (2,96 мс) и E (0,23 мс), а не на 3,33 мс | **вывод правдоподобен, число-основание нужно уточнить** |

## 2. Замечания

### P1 — blocker — пара для CDC не воспроизводится, а шаг 4 помечен «готово»
- **Файлы/строки:** `local/images/mariadb/Dockerfile:68-76`; `local/up.sh:97-125,231-236`; `local/README.md:99-113`; `local/artifacts`; `docs/measurements-local.md:111`.
- **Что не так:** план (`план:13`) и §2 (`план:26`) говорят, что `up.sh --pair` поднимает пару из локально собранных `.so`, и что тройка уже собрана. В репозитории нет каталога `local/images/mariadb/duckdb-pair/` (и четырёх файлов, которые требует `require_pair_files`), в `local/artifacts` нет ни одного `.so`; текущая реплика — релизный движок без CDC.
- **Доказательство:** `ls local/images/mariadb/duckdb-pair` -> No such file; `bash local/status.sh` -> `analytics: release DuckDB engine, no CDC module in the container`, `engine ACTIVE 2.0`, `CDC absent`; `docker exec replica ... information_schema.PLUGINS` -> только `DUCKDB*`, без `DUCKDB_CDC`; на реплике одна таблица `sbtest3` (3 строки); `local/artifacts` пуст, хотя `docs/measurements-local.md:111` перечисляет `local/artifacts/bench/{live2k,...}`.
- **Как исправить:** либо пересобрать пару из PR #24 (`duckdb_engine`, API 10) и `raftedproc/dt-plugin@cdc-apply-speed` (VERSIONS 2.0.1-3), положить четыре файла в `duckdb-pair`, записать sha256 и поднять `up.sh --pair`; либо честно понизить статус шага 4 до «сборка описана, артефакты утрачены, воспроизведение не подтверждено».

### P2 — high — `local.yml` не включает CDC в pair-режиме без ручного флага
- **Файлы/строки:** `ansible/playbooks/local.yml:24-41,72-103`; `ansible/group_vars/local.yml:55`; `local/README.md:268-273`; `docs/local-stand.md:588-590`.
- **Что не так:** гейт ищет `local/artifacts/duckdb_cdc.so`; в pair-режиме README требует держать `local/artifacts` пустым (иначе entrypoint перекрывает модули образа). То есть документированная последовательность «`up.sh --pair`, затем `local.yml`» не включает CDC; нужен `-e local_cdc_available=true`, о котором план не знает.
- **Доказательство:** `ansible/playbooks/local.yml:24-41` (`stat` по `cdc_plugin_so_src` -> `local_cdc_available`), `:74,:103` (CDC-роль под этим флагом); `ansible/group_vars/local.yml:55`; `local/README.md:270-273`; `docs/local-stand.md` прямо перечисляет это в ограничениях.
- **Как исправить:** определять pair по `REPLICA_TARGET=analytics-pair`/метке образа или требовать явный флаг в документированной команде; в `README` и `local-stand` прописать один рабочий сценарий.

### P3 — blocker — условия замеров (8×1M) не совпадают ни с документами, ни со стендом
- **Файлы/строки:** `план:38`; `docs/measurements-local.md:14`; `docs/bench-methodology.md:347`; `ansible/playbooks/local.yml:86`; `bench/run_cdc_apply.sh:34`.
- **Что не так:** план и measurements говорят «8 таблиц × 1 000 000 строк», methodology — «8×100k локально», дефолт харнесса и `local.yml` — 100 000, фактический стенд — 100 000 на таблицу. Без артефактов нельзя доказать, что замер шёл на 1M; числа из `план:36-43` условны.
- **Доказательство:** `SELECT COUNT(*) FROM cdc_bench.sbtest1` -> 100000 (все восемь таблиц по 100k); `docs/bench-methodology.md:347`; `ansible/playbooks/local.yml:86` (`bench_table_size: 100000`); `bench/run_cdc_apply.sh:34` (`TABLE_SIZE=100000`); `local/artifacts` пуст.
- **Как исправить:** в плане и measurements указать фактический размер; добавить row counts в `meta.json`/`summary.md`; либо перемерить на заявленном 8×1M, либо исправить документы на 8×100k.

### P4 — high — в замерах C запрос 03 уходил в OLTP; число C недействительно для 03
- **Файлы/строки:** `git show 28503be:bench/queries/03_order_by_k.sql` (многострочный); `local/config/proxysql.cnf.tmpl:32`; `local/config/proxysql-apply.sql.tmpl:23`; `docs/measurements-local.md:77`; HEAD `bench/run_proxysql.sh:432`.
- **Что не так:** правило 1 — `match_pattern` с буквальными пробелами; старый текст 03 имел перенос перед `FROM`, поэтому не матчился. В `docs/measurements-local.md:77` написано «исправлено в `bench/queries/03_order_by_k.sql`», но на HEAD файл всё ещё был многострочным; правка появилась только в рабочем дереве в 00:46 и не закоммичена.
- **Доказательство:** живая проба: одиночная строка `SELECT id,k FROM sbtest2 ORDER BY k LIMIT 20` -> hostgroup 30 (ошибка 1146, таблицы нет на реплике); та же строка с переносами (форма старого файла) -> hostgroup 10 и успешное выполнение; в `stats_mysql_query_digest` для одного digest видны hostgroup 30 и 10.
- **Как исправить:** закоммитить однострочный 03; перезапустить C; в плане пометить числа C как «до исправления 03»; добавить в C обязательную проверку маршрута каждого запроса.

### P5 — high — проверка маршрутизации C на HEAD не могла пройти (литералы в `LIKE` по digest)
- **Файлы/строки:** HEAD `bench/run_proxysql.sh:320-355`; `docs/measurements-local.md:77`; рабочее дерево `bench/tools/sql_digest.py` и `bench/lib/common.sh:1023-1030`.
- **Что не так:** `proxy_verify_report_digests` искал `digest_text LIKE 'SELECT k % 100 AS bucket...'`, но ProxySQL нормализует литералы в `?`; совпадений не было, проверка только предупреждала и выставляла `route_ok=0`, прогон продолжался. На HEAD C не имел работающей проверки, что отчёты ушли на 30.
- **Доказательство:** живой `digest_text` — `SELECT k %? AS bucket,COUNT(*) ...`; `SELECT COUNT(*) ... LIKE 'SELECT k % 100 AS bucket%COUNT(*)%'` -> 0; код HEAD в ветке `proxy_verify_report_digests`; в рабочем дереве уже добавлен `sql_digest.py` (не закоммичен).
- **Как исправить:** закоммитить нормализованное сравнение; при несовпадении hostgroup завершать C кодом 3/1, а не `bench_warn`; перезапустить C и приложить digest-снимки.

### P6 — blocker — Ansible/AWS: три блокера + A2, шаг 3 «готово» неверен
- **Файлы/строки:** `ansible/roles/common/tasks/tls.yml:49-58,162-171`; `ansible/playbooks/site.yml:48-56,52-55`; `ansible/inventory/from_terraform.py:211-217`; `ansible/playbooks/_secrets.yml:14-30`; `ansible/playbooks/site.yml:14-18`.
- **Что не так:** ключ TLS ставится `0600 root:root`, а `mariadbd` работает под `mysql` (A2/S13) — SSL не поднимется; по `ansible-review` R1 (handler `mariadb restart` без роли), R2 (нет позиции binlog/`capture_position`), R3 (инвентарь из `terraform output` не генерируется); `_secrets.yml` спрашивает пароли и в `--check`; build-хост не входит ни в один плейбук.
- **Доказательство:** `docs/reviews/ansible-review.md:23-31` (3 блокера), `:164` (A2 подтверждён), `docs/reviews/security-review.md:372-390` (S13/A2), `docs/reviews/2026-12-13-pre-bench-review.md:21` (5 блокеров); `common/tasks/tls.yml:56-58` и `:162-171`.
- **Как исправить:** `owner: root, group: mysql, mode: 0640`; включить роль `mariadb` в CDC-плей или вынести handler; передать позицию binlog и `cdc_plugin_capture_position`; починить генератор инвентаря; убрать `vars_prompt` из check-режима; добавить build-хост.

### P7 — high — бранчинг: XFS-плечо и часть пяти метрик не реализованы
- **Файлы/строки:** `план:62-68`; `bench/branching/prepare_fs.sh:48`; `bench/branching/README.md:370`; `docs/branching-bench-plan.md:1233-1266`; untracked `bench/branching/run_raw_branch.sh`.
- **Что не так:** план обещает «то же на XFS (методика — reflink)» и пять метрик, но в харнессе `--fs xfs` означает внешнюю ФС образа, внутри всё равно Btrfs; `reflink` в коде не встречается. Appendix B плана перечисляет недостающие M1 split, M2 handshake, M3 фиксированные 1 ГиБ, M4 stall. Новый `run_raw_branch.sh` — Btrfs-путь без branchctl, не XFS/reflink; он не закоммичен и нигде не referenced.
- **Доказательство:** `grep -rn reflink bench/branching` -> пусто; `prepare_fs.sh:48` (`other filesystem of the lab image`); `README.md:370` («внутри образа всё равно Btrfs»); Appendix B; `git status` показывает `?? bench/branching/run_raw_branch.sh`, в файле 1451 строка и `main "$@"`, но ссылок на него нет.
- **Как исправить:** в плане оставить только Btrfs offline-плечо как готовое; XFS/reflink вынести в отдельную задачу с кодом `--branch-method reflink` и тестом; не запускать XFS-ячейку до этого.

### P8 — high — GPU: B/C нельзя измерить, бэкенд отсутствует
- **Файлы/строки:** `liqlos/duckdb-gpu-bench` `README.md:55-58`, `backends/gpu_stub.sh:44,72`, `docs/gpu-analytica-bench.md:1035`; `план:81-82`.
- **Что не так:** план говорит «код готов» и предлагает `run_gpu_bench --config b` -> `--config c`; в репозитории есть только контракт-заглушка, которая выходит с кодом 3 и прямо пишет, что B/C не могут дать числа. Реальный `backends/sirius.sh` — пункт чек-листа, не код; проверка `sirius_status()` не автоматизирована.
- **Доказательство:** `README.md:55-58`; `backends/gpu_stub.sh:44,72`; `docs/gpu-analytica-bench.md:1026,1035`; в `/tmp`-клоне нет `backends/sirius.sh`.
- **Как исправить:** в плане разделить «план + каркас готовы» и «GPU-бэкенд отсутствует»; шаги 4-5 считать заблокированными до появления `backends/sirius.sh`; `sirius_status()` проверять отдельным гейтом в раннере.

### P9 — medium — «пять метрик» названы неверно, BACKUP STAGE не входит в пять
- **Файлы/строки:** `план:67`; `docs/branching-bench-plan.md:44-52,68-70`; Appendix B.
- **Что не так:** план перечисляет «снапшот, старт ветки, прирост места, деградация, offline BACKUP STAGE». В плане бранчинга пять метрик — M1 снапшот, M2 старт, M3 место, M4 деградация, **M5 offline-простой**; BACKUP STAGE — отдельный необязательный опыт §5.10. Кроме того, M1/M2/M3/M4 в харнессе пока неполные (Appendix B).
- **Доказательство:** `docs/branching-bench-plan.md:44-52`; `:68-70`; `:1233-1266`.
- **Как исправить:** переписать пункт 3 плана под M1–M5; BACKUP STAGE вынести в «дополнительно»; указать, какие из M1–M4 уже снимаются, а какие нет.

### P10 — medium — размеры 20/40/100 ГБ посчитаны неверно
- **Файлы/строки:** `план:71`; `docs/branching-bench-plan.md:111-148`; `bench/branching/README.md:136-138`.
- **Что не так:** по арифметике плана бранчинга S=20 даёт пик ~44,5 ГиБ в парном режиме и помечается «впритык», S=40 в таблице нет (парный пик ~84,5 ГиБ), а правило gate требует free >= пик + 5 ГБ. План же говорит «20 реально, 40 впритык».
- **Доказательство:** `docs/branching-bench-plan.md:126-130`; `bench/branching/README.md:136-138` («20 — внешний образ 24 ГиБ; 40 — только при extra-gib 2 и запасе»).
- **Как исправить:** «20 — впритык в парном режиме; 40 — только последовательно и с запасом; 100 — нет»; указать режим (парный/последовательный) в пункте.

### P11 — medium — нижняя граница drain 49k не подтверждена
- **Файлы/строки:** `план:39`; `docs/measurements-local.md:32,88-90`.
- **Что не так:** в документе только 74 139 tx/s; 49k нет ни в документе, ни в калибровке (6 328 / 34 871 / 27 422). Похоже, число перенесено из другого прогона без ссылки.
- **Доказательство:** `grep -rn 49 docs` не даёт 49k; `docs/measurements-local.md:32,88-90`.
- **Как исправить:** оставить «74,1k (один прогон; разброс 5,5×)» и убрать 49k либо дать источник/артефакт.

### P12 — medium — план не знает о двух ревью с блокерами и о сегодняшних ревью
- **Файлы/строки:** `план:10,14,15`; `docs/infra-review.md:3-4`; `docs/reviews/2026-12-13-pre-bench-review.md:21`; `docs/reviews/bench-harness-review.md` (сводка); `docs/reviews/ansible-review.md:23-31`; `docs/reviews/security-review.md`; `docs/reviews/terraform-review.md`.
- **Что не так:** в плане нет колонки «открытые находки»; шаг 1 ссылается на ревизию legacy, а не на актуальное состояние; шаги 2-4 помечены «готово» при открытых блокерах A2/L1/R1-R3 и major-находках T/TF.
- **Доказательство:** перечисленные файлы; `docs/reviews/2026-12-13-pre-bench-review.md:21` (5 блокеров), `ansible-review.md:23-31` (3 блокера).
- **Как исправить:** к каждому шагу добавить ссылку на актуальное ревью и список открытых ID; «готово» заменить на «готово с открытыми блокерами» там, где они есть.

### P13 — medium — версия/API пары названы по-разному, провенанс не записан
- **Файлы/строки:** `план:13`; `docs/measurements-local.md:10-11`; `docs/CDC_APPLY_SPEED_AWS_PLAN.md:34`; `docs/local-stand.md:630-640`; `docs/reviews/docs-consistency-review.md:40`.
- **Что не так:** в документах одновременно 2.0.1, 2.0.1-3, 2.0.2 и API 8/10/15. Проверено: PR #24 на `liqlos/duckdb-engine` открыт, его голова `f32fc833` имеет API 10; `raftedproc/dt-plugin@cdc-apply-speed` имеет VERSIONS 2.0.1-3 и нужные status-переменные. Но в репозитории нет ни одного артефакта этой пары, а единственное локальное дерево движка (`~/Downloads/cdc-engine`) — API 15/2.0.2.
- **Доказательство:** `gh pr view 24` (OPEN, head `cdc-apply-speed`), raw `duckdb_plugin_api.h` на голове PR -> `#define DUCKDB_PLUGIN_API_VERSION 10U`; dt-plugin VERSIONS -> 2.0.1-3; `docs/local-stand.md:630-640` говорит, что число API не фиксируется; `docs/measurements-local.md:10-11` фиксирует 10; `docs/CDC_APPLY_SPEED_AWS_PLAN.md:34` — API 8.
- **Как исправить:** в плане и `meta.json` записать SHA PR/веток и sha256 обоих `.so`; одну формулировку версии (PLUGIN_VERSION) и API (фактическое N); «API 8» в AWS-плане пометить историческим.

### P14 — medium — артефактов замеров нет, а план подаёт числа как факты
- **Файлы/строки:** `docs/measurements-local.md:94,111`; `план:34-43`; `local/artifacts`.
- **Что не так:** `docs/measurements-local.md:111` перечисляет каталоги артефактов, которых нет; `:94` говорит «одиночные наблюдения» и «нельзя верить эффектам меньше 3–5 раз», а план переносит числа в статус без этой оговорки и без ссылки на сырые данные.
- **Доказательство:** `ls local/artifacts` пуст; `find` не находит `samples.csv`/`summary.json`; `docs/measurements-local.md:94`.
- **Как исправить:** либо восстановить/приложить артефакты и контрольные суммы, либо в плане явно писать «предварительные одиночные наблюдения, сырые данные утрачены, перепрогон обязателен».

### P15 — medium — целый workstream (экспериментальные переключатели) не попал в план
- **Файлы/строки:** `docs/features-local-bench.md:1-7,350-455`; `docs/measurements-local.md:108`; `план:58-92`.
- **Что не так:** есть отдельный план на 165 прогонов / ~12 ч машинного времени с калибровкой шума и парным дизайном, и `measurements-local` прямо ставит его следующим; в плане работ для него нет ни шага, ни оценки, ни зависимости перед AWS.
- **Доказательство:** `docs/features-local-bench.md:1-7` (статус «план»), `:438-455` (бюджет 165 прогонов, ~12 ч); `docs/measurements-local.md:108`.
- **Как исправить:** добавить шаг 5.0/5.5 «feature toggles» с бюджетом и гейтами; поставить его после перепрогона CDC и до AWS (как и написано в features-плане).

### P16 — medium — AWS-план устарел и противоречит новому репозиторию
- **Файлы/строки:** `docs/CDC_APPLY_SPEED_AWS_PLAN.md:9-14,34,81,91`; `docs/reviews/terraform-review.md` (TF-17); `план:91`.
- **Что не так:** AWS-план описывает `perf_comparsion_scrpts/`, старые `cdcas_*` и tfvars, API 8, workspace `htap-cdc4`; в репозитории уже модуль `bench-cluster`, env `arm-article` и Ansible-роли, а часть tfvars удалена. План §5.4 отправляет читателя именно в этот документ.
- **Доказательство:** `docs/CDC_APPLY_SPEED_AWS_PLAN.md:9-14` (старые скрипты), `:34` (API 8), `:81,91` (старые tfvars); TF-17 в `docs/reviews/terraform-review.md`.
- **Как исправить:** переписать AWS-план под `terraform/envs/arm-article` + `ansible/playbooks/site.yml` или явно пометить его «историческая разведка, не инструкция»; убрать API 8.

### P17 — low — утверждение «bash остался только в deploy/ и measure/» неверно
- **Файлы/строки:** `план:109`; `git ls-files '*.sh'`.
- **Что не так:** вне `deploy/` и `measure/` отслеживается 32 bash-скрипта: `local/up.sh`, `local/down.sh`, `local/status.sh`, `local/check-routing.sh`, `bench/run_cdc_apply.sh`, `bench/run_proxysql.sh`, `bench/run_queries.sh`, `bench/lib/common.sh`, `bench/branching/*.sh`, `tests/*.sh` и др. «Рабочий путь — Ansible» тоже неверно для локального стенда: его поднимает `local/up.sh`, а Ansible только донастраивает.
- **Доказательство:** `git ls-files '*.sh' | grep -v '^deploy/' | grep -v '^measure/' | wc -l` -> 32; `local/README.md:38-52` (запуск через `up.sh`).
- **Как исправить:** переформулировать: «legacy-скрипты без идемпотентности — только deploy/measure; рабочие обёртки — local/ и bench/, провижининг — Ansible».

### P18 — low — гигиена и CI: часть заявленных гейтов не покрывает то, что обещает
- **Файлы/строки:** `git ls-files` (3 `__pycache__/*.pyc`); `ansible/.gitignore:7`; `ansible/roles/bench/defaults/main.yml:12`; `local/.gitignore`; `Makefile:38`; `.github/workflows/ci.yml:75-79`; `README.md:17`.
- **Что не так:** в git лежат три `.pyc`; `results/` не в корневом `.gitignore` (там только `artifacts/`, `runs/`), хотя `bench_controller_results` пишет в `<repo>/results`; `local/images/mariadb/duckdb-pair/` не игнорируется; `make lint-md` вызывает отсутствующий `scripts/check-md.py` и молча печатает SKIP; CI не запускает `terraform validate` и ansible-lint; `README.md:17` ссылается на отсутствующий `docs/gpu-analytica-bench.md`.
- **Доказательство:** `git ls-files | grep __pycache__` (3 файла); `git check-ignore results/x` и `...duckdb-pair/x.so` -> не игнорируются; `Makefile:38`; `ci.yml:75-79`; `README.md:17`.
- **Как исправить:** удалить `.pyc` из индекса и добавить `__pycache__/`; добавить `results/`, `local/images/mariadb/duckdb-pair/`; либо вернуть `scripts/check-md.py`, либо убрать цель; добавить в CI `terraform validate` и ansible-lint (если он заявлен); поправить ссылку на GPU-документ.

### P19 — low — формулировка «обе карты держит LLM-брокер» неточна
- **Файлы/строки:** `план:78`.
- **Что не так:** на момент проверки `gpu_status` показывает брокер idle, модель не загружена; при этом `external_bytes` ≈ 49 ГБ и `available_llm_bytes` = 0. Карты заняты внешними процессами, а не загруженной моделью брокера; «согласовать паузу с брокером» может не освободить память.
- **Доказательство:** ответ `gpu_status` в 00:50: `service_state: idle`, `model.loaded: false`, `gpu.external_bytes: 49023025152`, `available_llm_bytes: 0`.
- **Как исправить:** написать «на картах ~49 ГБ внешней памяти; сначала выяснить, какой процесс держит, и согласовать его остановку»; после этого — `check_env.sh --config b`.

### P20 — low — план датирован будущим временем и не фиксирует снимок
- **Файлы/строки:** `план:3`; mtime плана.
- **Что не так:** в шапке «01:00», mtime 00:37; за 15 минут после плана появились незакоммиченные правки bench и пять ревью. План не указывает commit/снимок, поэтому его статусы невозможно воспроизвести.
- **Доказательство:** `ls -lT` плана -> 00:37:48; `git log -1` -> `28503be` 00:38; `git status` -> 18 изменённых/новых файлов.
- **Как исправить:** в шапке плана писать дату, коммит и явно «снимок рабочего дерева/HEAD»; после мержа правок обновить статусы.

## 3. Открытые вопросы: что уже отвечено

| Вопрос (`план:97-101`) | Что известно по репозиторию/замерам | Статус |
|---|---|---|
| Где брать MariaDB 13.2.2 для online-бранчинга | `docs/branching-bench-plan.md:19-24`: публично 13.2.2 нет (есть 13.2.0 Preview и 13.2.1 RC), online-путь требует ровно 13.2.2 (`src/main.rs:216`); план §5.1 уже решил снимать offline | **фактически отвечен: 13.2.2 нет, online не будет; вопрос нужно переформулировать в «когда появится/нужен ли online»** |
| Кто платит за AWS | В репозитории данных нет; terraform-ревью добавляет квоты/ключ/стоимость (TF-16) | **не отвечен** |
| Мержим ли PR #24 (API 10) | `gh`: PR OPEN, head `cdc-apply-speed`, API 10; пара для замеров живёт в ветках; без мержа воспроизводимость зависит от веток | **отвечен частично: merge не обязателен для локального перепрогона, но SHA/ветки нужно зафиксировать; вопрос остаётся к Роману** |
| Что публиковать при аффилиации с PLC | В репозитории нет | **не отвечен** |
| Нужен ли ARM-пакет и под какой дистрибутив | `terraform/envs/arm-article` (m7g) есть; `docs/local-stand.md:597-599`: релизный `.deb` движка только amd64, pair собирается под архитектуру хоста; автоматизации ARM-сборки нет | **отвечен частично: для ARM нужна сборка из исходников на arm64; пакета нет** |

## 4. Порядок работ: что можно сейчас, что заблокировано

| Работа | Можно ли сейчас | Чем заблокировано |
|---|---|---|
| Закоммитить и проверить правки bench (lock, digest, 03, pending fallback) | Да, без homelab | Ничем; но сейчас это чужие незакоммиченные правки |
| Перепрогон C/D после правки 03 | Только после появления snapshot на реплике | Сейчас на реплике нет `sbtest1..8`, CDC не включён; нужен pair/snapshot |
| Пересобрать пару и повторить live/drain/paced с артефактами | Нет | Нет `duckdb-pair`; сборка требует x86_64 Linux/homelab и исходников PR #24 + dt-plugin |
| Бранчинг, Btrfs-плечо | Нет (по правилу задачи homelab не трогаем) | Нужны root, loop, btrfs-progs/xfsprogs, MariaDB 13.2.1 на хосте, branchctl; место ~50 ГБ |
| Бранчинг, XFS/reflink | Нет | В коде нет reflink-плеча (P7) |
| GPU A/A′ | Частично | Нужен parquet-снимок `cdc_bench` и свободные карты; A′ можно на CPU |
| GPU B/C | Нет | Нет `backends/sirius.sh` (P8); карты заняты внешними ~49 ГБ |
| Feature toggles (~12 ч, 165 прогонов) | Нет | Нужен живой CDC-стенд и пара; в плане шага нет (P15) |
| Демо-стенд (grafana/snapshot/magento) | Да, независимо | Только решения по контракту; кода ещё нет |
| AWS | Нет | Оплата + A2 + R1-R3 + TF-13/TF-16 + устаревший AWS-план |

**Вывод по порядку:** ставить бранчинг «следующим шагом» можно только как Btrfs-плечо после `check_env`; XFS-ячейка и GPU-B/C не готовы кодом. Перед бранчингом/GPU правильнее восстановить доказательную базу замеров (пара + артефакты + перепрогон C) и закрыть feature-toggles, иначе числа для статьи останутся неподтверждёнными.

## 5. Чего в плане нет
- **Feature toggles** — целый план на 165 прогонов/~12 ч (`docs/features-local-bench.md`), который `measurements-local` ставит следующим, а план работ не упоминает.
- **Paced сломан** — `docs/measurements-local.md:33,76`: пейсинг ограничивает чтение binlog, а бэклог уже вычитан; 69k — это drain, а не paced. В плане `bench` по-прежнему описан как готовый.
- **C/03 и проверка маршрута** — см. P4/P5; план этого не знает.
- **Воспроизводимость стенда** — missing `.cnf` (L1), pair-артефакты, гейт `local.yml` (P1/P2), `local/artifacts` (P14).
- **Документальные противоречия** — digest против raw (P4/P5 и `docs-consistency-review`), версии/API (P13), fixture 8×1M/8×100k (P3), A–E в methodology против кода (см. `docs-consistency-review`).
- **Гигиена/CI** — tracked `.pyc`, `results/`, `duckdb-pair/`, `check-md.py`, отсутствие `terraform validate`/ansible-lint в CI (P18).
- **AWS-зависимости** — устаревший AWS-план, PR #24, API 8/10, квоты/ключ (P13/P16).
- **GPU-бэкенд** — каркас без `sirius.sh`; `sirius_status()` не автоматизирован (P8).
- **Новые (незакоммиченные) правки** — `run_raw_branch.sh`, `sql_digest.py`, изменения bench; план их не отражает.

## 6. Правки плана

1. **§1, строки 10-18:** заменить статусы на:
   - 1 — «готово как ревизия legacy (`28cbcee`); актуальное состояние — `docs/reviews/*`, открытые блокеры»;
   - 2 — «готово по validate; открытые TF-13/TF-16/TF-12»;
   - 3 — «не готово для AWS: A2, R1-R3, A10, A11; ansible-lint — 0 failures по `ansible-review`»;
   - 4 — «стенд поднимается; пара не воспроизводится: артефактов нет, API 10 только в PR #24»;
   - 5 — «числа — одиночные, артефактов нет; fixture 8×100k; C/03 до исправления; перепрогон обязателен»;
   - 6 — «готов Btrfs offline-путь; XFS/reflink и часть M1–M4 не реализованы; прогонов нет»;
   - 7 — «план и каркас готовы; GPU-бэкенда нет, B/C заблокированы»;
   - 9 — «отложено; блокирует не только оплата, но и A2/R1-R3/TF-13/TF-16».
2. **§2 (строки 24-30):** убрать «API 10» как факт без провенанса; добавить SHA PR #24 и `dt-plugin@cdc-apply-speed`; отметить, что `ansible-lint`/`changed=0` подтверждены только отчётом `ansible-review`, а не логом в репозитории.
3. **§3 (строки 36-43):** добавить сноску «одиночные наблюдения, сырые артефакты утрачены; fixture 8×100k по methodology/стенду, 8×1M — только в этом документе»; убрать 49k или дать источник; пометить C/03 как pre-fix.
4. **§4 (строки 49-56):** оставить вывод про raw `match_pattern` (подтверждён живой пробой), но добавить задачу «поправить `local/README.md:281`, `docs/local-stand.md:537`, `bench/README` и docs-consistency»; отметить, что правило по схеме пока не реализовано (в стенде правило по тексту).
5. **§5.1 (строки 62-71):**
   - п.3: «5 метрик» заменить на M1–M5 по `docs/branching-bench-plan.md:44-52`, BACKUP STAGE — отдельно;
   - п.4: XFS/reflink пометить «не реализовано, отдельная задача»;
   - размеры: «20 — впритык в парном режиме; 40 — только последовательно; 100 — нет»;
   - п.5: `BLOG_POST.md` — внешний файл `mdb-branching`, в этом репо его нет; указать путь/владельца.
6. **§5.2 (строки 75-83):** разделить «каркас/план готовы» и «GPU-бэкенд отсутствует»; шаги 2-5 перенести в блок «после появления `backends/sirius.sh`»; формулировку про карты заменить на «внешние ~49 ГБ, выяснить держателя».
7. **§5.4/§9 (строки 91 и 18):** перед AWS добавить A2, R1-R3, TF-13, TF-16 и «переписать `docs/CDC_APPLY_SPEED_AWS_PLAN.md` под новую структуру»; убрать «API 8».
8. **§6 (строки 97-101):** закрыть вопрос про 13.2.2 (ответ: публично нет, offline уже выбран); по PR #24 записать OID/ветки и решение; по ARM записать «нужна сборка на arm64, пакета нет»; оставить открытыми оплату AWS и публикацию при PLC.
9. **§7 (строки 105-109):** исправить пункт про legacy: «без идемпотентности только deploy/measure; local/ и bench/ — рабочие bash-обёртки, Ansible — провижининг»; добавить ссылку на живую проверку raw matching.
10. **Добавить §8 «Открытые технические долги»** со ссылками на P1-P20 (или на `docs/reviews/*`); обновить дату/commit/снимок в шапке.

## 7. Что проверено и подтвердилось
- **CI-гейты репозитория:** `tests/smoke.sh` — 29 PASS / 0 FAIL / 1 SKIP; `scripts/check-repo.sh` — OK, 0 skipped; terraform fmt+validate для модуля и четырёх env; ansible syntax 7/7; YAML/compose/secrets — чисто.
- **7 ролей и 7 плейбуков** — существуют, syntax-check проходит; ansible-lint production 0 failures (по `docs/reviews/ansible-review.md`, `uvx`, 98 файлов).
- **Локальный стенд** — 4 контейнера up; MariaDB 13.2.1 (source и replica), ProxySQL 3.0.13-613-ge49994f; `check-routing.sh` проходит (report -> 30, OLTP -> 10).
- **План §4/§7 про ProxySQL** — подтверждается живой пробой: `match_pattern` матчит **сырой** текст (перенос строки меняет hostgroup), digest в `stats_mysql_query_digest` нормализуется; правило по тексту хрупкое, вывод «надёжнее по схеме» обоснован.
- **PR #24** — существует, OPEN, head `cdc-apply-speed`, API 10; `dt-plugin@cdc-apply-speed` — VERSIONS 2.0.1-3 и status-переменные `backlog_records`/`pending_records`/`src_transactions`/`apply_thread_cpu_us`, то есть M1/M2/M3 старого harness-ревью к этой ветке не относятся (ревью читало другое дерево/снимок).
- **GPU-план** — статья Sirius/8,3× cost efficiency/отсутствие 2-GPU данных переданы в `docs/gpu-analytica-bench.md` точно; A/A′/B/C и `transfer_ms`/`latency_ms` в каркасе есть; отсутствует именно GPU-бэкенд.
- **Демо-стенд** — ролей grafana/snapshot, инвентаря magento и контракта переменных в репозитории нет; «не начато» верно.
- **Секреты** — `scripts/check-secrets.sh` чист; `ansible/playbooks/_secrets.yml` — не секрет, а `vars_prompt`-плей (не считается утечкой).

## 8. Ограничения этого отчёта
- Homelab не трогался: `check_env.sh`, `prepare_fs.sh`, `run_branch_bench.sh`, `check_env.sh --config b` и живые GPU-прогоны не запускались; выводы о них — по коду/докам/`gpu_status`, а не по живой машине.
- AWS не запускался; выводы по terraform/ansible — по коду и ревью коллег, не по `apply`.
- Числа плана не перемерялись; отчёт проверяет их согласованность с документами и наличие артефактов, а не воспроизводит.
- Рабочее дерево менялось во время проверки (00:46–00:52); правки bench не закоммичены. После коммита пункты P4/P5/P14 могут измениться — их нужно перепроверить на новом HEAD.
