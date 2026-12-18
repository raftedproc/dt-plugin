# Ветвление баз на CoW-снапшотах: харнесс `bench/branching`

Каталог измеряет **offline-ветвление** MariaDB инструментом
[`mdb-branching`](https://github.com/drrtuy/mdb-branching) (`branchctl`):
сколько стоит снять снапшот, поднять из него независимую ветку, сколько места
ветка добавляет и как проседает запись на ветке. Замеры идут поверх
loop-образа с Btrfs или XFS, который готовит `prepare_fs.sh`.

Это отдельный набор, он не использует docker-стенд `local/` и не мешает
`bench/` (CDC apply и ProxySQL). Методика общих замеров — в
[docs/bench.md](../../docs/bench.md).

## 1. Что и почему только offline

`branchctl` умеет два режима:

| Режим | Что делает | Требование |
|---|---|---|
| offline (по умолчанию) | останавливает источник, снимает read-only снапшот Btrfs, клонирует его в writable subvolume, поднимает ветку | любая MariaDB 13.x |
| `--online` | не останавливает источник, берёт `BACKUP STAGE START` / `BLOCK_COMMIT` / `END` и снимает снапшот под блокировкой | **ровно MariaDB 13.2.2** |

Публичного релиза 13.2.2 нет, но это версия ветки `13.2` репозитория `MariaDB/server`:
`build_mariadb_13_2.sh` собирает её в `ubuntu:24.04`. Основной сценарий
`run_branch_bench.sh` по умолчанию работает в offline-режиме; online сравнивается с
offline и с контролем без команды через `--stall-modes control,offline,online`
(окна под нагрузкой, сервер 13.2.2, раздел 11.19 `docs/branching.md`).

Если `branchctl` собрать нельзя (нет cargo), остаётся сырой сценарий
`run_raw_branch.sh` — он меряет только стоимость CoW-снапшота и старта второй
базы (раздел 5.4) и **не заменяет** этот харнесс.

Вместо online-метрики снимается **справочная** стоимость протокола BACKUP
STAGE на том же объёме данных: ту же последовательность, что `branchctl`
использует в online-режиме (`SET SESSION lock_wait_timeout=3`,
`max_statement_time=5`, `wait_timeout=15`, затем `BACKUP STAGE START` →
`BLOCK_COMMIT` → `END`). Это отвечает на вопрос «сколько источник стоял бы
под онлайн-снапшотом», но **не** является частью offline-пути: offline
останавливает сервер целиком.

## 2. Что меряем

Один прогон `run_branch_bench.sh` = одна ячейка матрицы «размер × ФС» и
`--runs` репетиций внутри неё.

| Фаза | Метрики | Откуда | Смысл |
|---|---|---|---|
| `before-fill` | `space_df_*`, `space_image_*`, `space_inner_*` | `statvfs`, `stat`, `btrfs filesystem usage -b` | сколько занял пустой образ |
| `lab` | `lab_init_ms` | wall clock вокруг `branchctl init` | создание внутренней Btrfs-ФС и `main` |
| `fill` | `fill_ms`, `fill_tables`, `fill_bytes_estimate` | wall clock + `information_schema` | заливка данных (sysbench prepare или `mariadb-dump`) |
| `after-fill` | `space_main_total/exclusive/shared_bytes` | `btrfs filesystem du -s --raw` | реальный объём фикстуры на ФС |
| `baseline` | `write_baseline_tps`, `*_lat_*_ms`, `*_errors` | лог sysbench | эталон записи на `main` до первого снапшота |
| `backup-stage` | `backup_stage_hold_ms`, `*_start_ms`, `*_block_commit_ms`, `*_end_ms`, `*_supported` | `NOW(6)` внутри одной SQL-сессии | справочная стоимость онлайн-паузы |
| `snapshot` | `snapshot_cmd_ms`, `snapshot_downtime_ms`, `snapshot_down_events` | wall clock + опрос сокета раз в 100 мс | offline-снапшот и простой источника |
| `after-snapshot` | `space_main_*`, `space_snapshot_*` | `btrfs filesystem du` | сколько добавил read-only снапшот |
| `branch` | `branch_cmd_ms`, `branch_downtime_ms`, `branch_down_events` | wall clock + опрос сокета | снапшот + клон + запуск ветки |
| `after-branch` | `space_main_*`, `space_snapshot_*`, `space_branch_*` | `btrfs filesystem du` | прирост места на ветку |
| `startup` | `branch_stop_ms`, `branch_start_ms` | wall clock | холодный рестарт ветки |
| `write` | `write_branch_tps`, `*_lat_*_ms`, `*_errors` | лог sysbench | деградация записи на ветке |
| `ts` | `ts_load1`, `ts_cpu_*`, `ts_disk_*`, `ts_df_*` | `/proc`, `statvfs` раз в секунду | чем объясняется деградация: диск, CPU, iowait |
| `after-write` | `space_branch_exclusive_*` | `btrfs filesystem du` | сколько ветка дорастила под записью |

Фаза `derived` не снимается, а считается `summarize.py` по строкам выше:

| Метрика | Формула |
|---|---|
| `write_slowdown_pct` | `100 * (write_baseline_tps - write_branch_tps) / write_baseline_tps` |
| `branch_overhead_ms` | `branch_cmd_ms - snapshot_cmd_ms` (клон + запуск ветки сверх снапшота) |
| `branch_ms_per_data_gib` | `branch_cmd_ms / data GiB` |
| `snapshot_ms_per_data_gib` | `snapshot_cmd_ms / data GiB` |
| `space_branch_exclusive_pct` | `100 * space_branch_exclusive_bytes / space_main_total_bytes` |
| `snapshot_downtime_pct` | `100 * snapshot_downtime_ms / snapshot_cmd_ms` |

`data GiB` — `space_main_total_bytes` фазы `after-fill` (если её нет,
`fill_bytes_estimate`).

## 3. Чем ограничены эти числа

Читать раньше, чем сравнивать ячейки между собой.

- **Offline-снапшот останавливает источник.** `snapshot_cmd_ms` включает
  `stop` + `btrfs subvolume snapshot` + `start` + `wait_ready`; `main`
  стартует заново, buffer pool холодный. `snapshot_downtime_ms` — не часть
  команды, а независимая оценка простоя по сокету (опрос 100 мс, то есть
  ±100 мс).
- **`branch create` стоит дороже снапшота**: он сам снимает снапшот,
  клонирует subvolume, генерирует конфиг, поднимает ветку и ждёт готовности.
  Сравнивать `branch_cmd_ms` с `snapshot_cmd_ms` можно только через
  `branch_overhead_ms`.
- **Настройки сервера задаёт `branchctl`, а не харнесс**:
  `innodb-buffer-pool-size=64M`, `innodb-log-file-size=32M`,
  `skip-networking`, `skip-log-bin`. Для БД на десятки гигабайт это значит,
  что чтение идёт с диска, а не из пула. Все прогоны в серии — с одинаковыми
  настройками, поэтому сравнение внутри серии корректно, а с другими
  стендами — нет.
- **Двойное CoW.** Внутри loop-образа своя Btrfs; сам образ лежит на внешней
  Btrfs или XFS. На внешней Btrfs изменение блока образа тоже аллоцирует
  экстент, поэтому `space_image_allocated_bytes` и `space_df_used_bytes`
  внешней Btrfs могут расходиться с размером данных. Это и есть предмет
  сравнения `--fs btrfs` и `--fs xfs`, а не «накладные расходы харнесса».
- **Образ предвыделен** (`fallocate`, не sparse): `df` сразу показывает его
  размер. Прирост места надо смотреть в `btrfs filesystem du` (exclusive) и
  в `space_image_allocated_bytes`, а не в `df`.
- **Ветки не удаляются**: у `branchctl` нет команды удаления. Каждая
  репетиция добавляет ветку и снапшот к тому же `main`, поэтому место по
  прогонам аддитивно, а `--runs 5` требует заметно больше места, чем
  `--runs 1`. Это видно в `--runs`: `after-branch` каждой репетиции.
- **Базовая линия записи мутирует `main`.** `write_baseline_tps` снимается
  один раз до первого снапшота, и эти записи входят в объём `main` для всех
  последующих ячеек. Прогон без baseline (`--baseline off`) сравнивать с
  прогоном с baseline по месту нельзя.
- **Один хост, без изоляции.** sysbench, сэмплер и сервер делят ядра и диск;
  `ts_load1` и `ts_cpu_*` пишутся именно чтобы это было видно. `drop_caches`
  не делается: страницы образа уже в кэше, «холодного» прогона нет.
- **Запись через unix socket под пользователем `mysql`.** `branchctl`
  отключает TCP (`skip-networking`), аутентификация — `unix_socket`, поэтому
  sysbench запускается через `runuser -u mysql`; паролей в харнессе нет.
- **BACKUP STAGE — справка, а не путь.** В offline-режиме `branchctl` его не
  вызывает. Числа `backup_stage_*` показывают, сколько заняла бы пауза на
  том же объёме; на маленьком датасете они почти целиком состоят из
  round-trip к серверу и шума, и «0,2 мс» не означает «снапшот бесплатный».
- **13.2.1 ≠ 13.2.2.** Online-цифры сняты на 13.2.2 из ветки `13.2` (сборка разработки);
  offline-серии — на 13.2.1 RC. Не смешивать без пометки.

## 4. Предусловия

Харнесс рассчитан на Linux (homelab), запускается от root: `branchctl`
требует loop-устройства, монтирование и root для менеджера.

| Что | Требование | Проверка |
|---|---|---|
| ОС | Linux с `loop`, `btrfs` (и `xfs` для `--fs xfs`) | `check_env.sh` |
| Права | root (`sudo`) для `prepare_fs.sh` и `run_branch_bench.sh` | `check_env.sh` |
| Пакеты | `util-linux` (`losetup`, `findmnt`, `blkid`, `flock`, `runuser`, `fallocate`), `btrfs-progs`, `xfsprogs`, `python3` ≥ 3.9, `sysbench` | `check_env.sh` |
| MariaDB | server + client **13.2.1**, бинарники root-owned, не group/world-writable, версии сервера и клиента равны | `measure.py versions` |
| Пользователь | непривилегированный сервисный аккаунт, по умолчанию `mysql` (`unix_socket`) | `check_env.sh` |
| branchctl | собранный `target/release/branchctl` | `check_env.sh`, `--branchctl` |
| Место | `--size + --extra-gib + --min-free-gib` гибибайт на диске под образ | `check_env.sh` |

Место считается до создания: `prepare_fs.sh` отказывается, если после
предвыделения образа не останется `--min-free-gib` (по умолчанию 1 GiB).
На homelab с ~50 ГБ свободно реалистичны ячейки `--size 20` (внешний образ
24 GiB) и `--size 40` только при `--extra-gib 2` и запасе; `--size 100`
требует отдельного диска.

Длина пути до лаборатории ограничена: `branchctl` принимает `--root` не
длиннее 48 байт (иначе не влезают пути unix-сокетов). При корне по умолчанию
`/var/tmp/mdb-branch-bench/mnt/btrfs-20g/lab` это ~43 байта; `prepare_fs.sh`
проверяет длину и падает с понятным сообщением, а не посреди заливки.

## 5. Как готовить образы

### 5.1 MariaDB 13.2.1 (рекомендуемый путь)

`branchctl` ищет бинарники по путям и требует, чтобы они были root-owned и не
были доступны на запись группе/остальным. Ставим пакеты из архива MariaDB
ровно той сборки, что в стенде (`ubu2404`), на Ubuntu 24.04:

```bash
curl -fsSL https://mariadb.org/mariadb_release_signing_key.pgp \
  | sudo gpg --dearmor -o /usr/share/keyrings/mariadb-keyring.pgp
echo "deb [signed-by=/usr/share/keyrings/mariadb-keyring.pgp] \
  https://archive.mariadb.org/mariadb-13.2.1/repo/ubuntu noble main" \
  | sudo tee /etc/apt/sources.list.d/mariadb-13.2.1.list
sudo apt-get update
sudo apt-get install -y mariadb-server=1:13.2.1+maria~ubu2404 \
  mariadb-client=1:13.2.1+maria~ubu2404 sysbench
sudo systemctl disable --now mariadb || true   # laboratory servers are separate
```

Проверка (это же делает `check_env.sh`):

```bash
sudo python3 bench/branching/measure.py versions
```

Ожидаемый вывод — обе строки `13.2.1`, `ok` в последней колонке. Если версии
сервера и клиента разошлись, `branchctl` откажется работать: ему нужны
одинаковые версии.

Вариант без установки пакетов — вытащить бинарники из уже собранного образа
стенда. `branchctl` вычисляет `basedir` как `dirname(dirname(mariadbd))`,
поэтому дерево должно повторять установку, а не лежать тремя файлами:

```bash
sudo mkdir -p /opt/mdb-13.2.1/{sbin,bin,share}
id=$(docker create cdc-bench/mariadb:13.2.1)
sudo docker cp "$id:/usr/sbin/mariadbd"          /opt/mdb-13.2.1/sbin/
sudo docker cp "$id:/usr/bin/mariadb"            /opt/mdb-13.2.1/bin/
sudo docker cp "$id:/usr/bin/mariadb-install-db" /opt/mdb-13.2.1/bin/
sudo docker cp "$id:/usr/share/mariadb/."        /opt/mdb-13.2.1/share/mariadb/
docker rm "$id"
sudo chown -R root:root /opt/mdb-13.2.1
sudo chmod -R go-w /opt/mdb-13.2.1
sudo chmod 0755 /opt/mdb-13.2.1/sbin/mariadbd /opt/mdb-13.2.1/bin/mariadb \
  /opt/mdb-13.2.1/bin/mariadb-install-db
sudo bash bench/branching/check_env.sh --fs btrfs \
  --server /opt/mdb-13.2.1/sbin/mariadbd \
  --install-db /opt/mdb-13.2.1/bin/mariadb-install-db \
  --client /opt/mdb-13.2.1/bin/mariadb
```

Важно: образ стенда собран под ту же архитектуру (на homelab это amd64), а
`/usr/share/mariadb` обязателен — `mariadb-install-db` берёт оттуда SQL и
charsets. Если переносите бинарники между разными дистрибутивами, сначала
проверьте `ldd`, а лучше выберите установку пакетов.

### 5.2 Сервисный пользователь

Экземпляры `branchctl` ходят под непривилегированным аккаунтом и
аутентифицируются через `unix_socket`, поэтому аккаунт должен существовать и
не быть root:

```bash
id -u mysql || sudo useradd --system --home /nonexistent \
  --shell /usr/sbin/nologin mysql
```

`branchctl init --user mysql` создаёт `root@localhost` с
`auth-root-socket-user=mysql`, поэтому SQL-клиенты и sysbench запускаются
через `runuser -u mysql` (это делает харнесс).

### 5.3 branchctl

```bash
git clone git@github.com:drrtuy/mdb-branching.git ~/mdb-branching
cd ~/mdb-branching && cargo build --release --locked
~/mdb-branching/target/release/branchctl --version
```

`run_branch_bench.sh` ищет бинарник в таком порядке: `--branchctl`, `PATH`,
`../mdb-branching/target/release/branchctl` от корня репозитория,
`~/mdb-branching/target/release/branchctl`.

### 5.4 Режим без branchctl: прямой замер Btrfs

Если `branchctl` собрать нельзя (нет cargo) или нужен только ответ «сколько
стоит CoW-снапшот и старт второй базы», есть `run_raw_branch.sh`. Это **не
замена** `run_branch_bench.sh`: branchctl делает read-only снапшот,
reflink-клон и `branch create`, а сырой режим — один writable-снапшот и второй
`mariadbd` прямо на нём. Поэтому `snapshot_cmd_ms` здесь — нижняя граница, а
сравнивать её с `branch_cmd_ms` нельзя.

Что делает сценарий:

1. `fallocate` + `mkfs.btrfs` + `losetup` + `mount` под `--root`
   (по умолчанию `/var/tmp/branch-raw`), затем subvolume `main`.
2. Останавливает `cdc-bench-replica`, копирует datadir через `docker cp` в
   `main`, поднимает контейнер обратно. Копия консистентна, потому что сервер
   остановлен; `mariadb-backup` не используется: ему нужен отдельный образ с
   backup-утилитами и шаг restore, а копия всё равно offline. Простой реплики
   измеряется (`prepare.stand_downtime_ms`) и попадает в CSV.
3. Один раз поднимает копию хостовым `mariadbd`, создаёт InnoDB-фикстуру
   sysbench (`--tables` × `--table-size`) и пустую таблицу `fixed_rows`, затем
   штатно останавливает её.
4. На каждый прогон: `btrfs subvolume snapshot` (writable) → `btrfs filesystem
   sync` → второй `mariadbd` на снапшоте → опрос сокета до приветствия и
   `SELECT 1` → вставка `--space-rows` строк → sysbench → `btrfs filesystem du`
   до и после каждого шага.
5. Во время sysbench раз в ~50 мс дергает `docker exec ... SELECT 1` на живом
   контейнере и сравнивает p50/p95 с фоном до нагрузки. Это грубая проверка
   «не просел ли основной инстанс», а не TPS.

Требования: Linux, root, `btrfs-progs`, `docker` с запущенным
`cdc-bench-replica`, `sysbench` и **хостовые** `mariadbd`/`mariadb` той же
версии, что в контейнере (13.2.1), — те же бинарники, что нужны branchctl
(раздел 5.1). Ни cargo, ни 13.2.2 не нужны (они нужны только `run_branch_bench.sh` и online). Ветка запускается с
`--no-defaults` и не грузит DuckDB-плагин: она нужна только для InnoDB-
фикстуры, а DuckDB-таблицы копии не читаются. Если плагин записан в
`mysql.plugin` и его нет на хосте, в `mysqld.err` будут предупреждения; если
сервер из-за этого не стартует, поставьте `mariadb-plugin-duckdb` той же
версии.

```bash
# план без изменений
bash bench/branching/run_raw_branch.sh --size-gib 1 --runs 3 --dry-run
# проверки (read-only, контейнер не останавливает)
sudo bash bench/branching/run_raw_branch.sh --size-gib 1 --check
# прогон
sudo bash bench/branching/run_raw_branch.sh --size-gib 1 --runs 3 --label raw-btrfs-1g
```

Артефакты — `bench/branching/artifacts/<label>/` (не `local/artifacts/`):
`metrics.csv` в том же long-format, `summary.md` с медианой/min/max по фазам,
`meta.env`/`meta.json`, `run.log`, `run-N/` с логами sysbench, probe и сервера.

Флаги: `--size-gib` (размер образа, по умолчанию 1), `--runs` (3), `--label`,
`--root` (`/var/tmp/branch-raw`), `--keep`, `--dry-run`; плюс `--container`,
`--server`, `--client`, `--mariadb-user`, `--tables`, `--table-size`,
`--space-rows`, `--write-workload`, `--write-seconds`, `--write-threads`,
`--probe-seconds`, `--ready-timeout`, `--check`, `--force-label`.

Что ограничивает числа:

- копия datadir снимается при остановленной реплике; на время `docker cp`
  стенд недоступен, это не «ветвление под нагрузкой»;
- второй сервер запускается с минимальным конфигом (`skip-networking`,
  `skip-log-bin`, буферный пул 128M), а не с конфигом контейнера; сравнивать
  его TPS с контейнером нельзя;
- `snapshot_cmd_ms` — только CoW-снапшот, без `branch create`; `--runs 3` без
  `--keep` удаляет снапшот после каждого прогона, `--keep` копит их и может
  упереться в размер образа;
- по умолчанию 1 ГиБ образа хватает на текущий datadir реплики (~156 МиБ), для
  реальных данных поднимайте `--size-gib`: datadir не должен занимать больше
  75 % образа, плюс нужен запас после фикстуры;
- сценарий проверен статически (`bash -n`, `shellcheck`, `tests/smoke.sh`) и
  целиком не запускался на homelab (только `--check` и `--dry-run`); живой
  чек-лист — те же пункты раздела 9, что и для branchctl, плюс `--check` и
  `--dry-run`.

### 5.5 Плечо XFS: стоимость reflink-копии

Вопрос «сколько стоит вторая база на XFS» снапшотом не решается: у XFS нет
снапшотов. С `reflink=1` файловая система умеет делить экстенты, и
`cp --reflink=always` делает CoW-копию **по файлам** (по одному `FICLONE` на
файл). Это не снапшот ФС, а копия дерева файлов:

- копия пофайловая и **неатомарная**: `cp` обходит дерево и клонирует файлы
  по одному, поэтому копия с живого сервера получается рваной (часть файлов
  старше остальных). Ветка на XFS возможна только offline, с остановленным
  источником — как и в 5.4;
- стоимость — метаданные и обход на каждый файл, O(число файлов), а не O(1),
  как у Btrfs-subvolume; зато результат сразу независимое записываемое
  дерево, отдельного шага «клонировать снапшот» нет;
- `du` для такой копии бесполезен: он считает `st_blocks` на inode, поэтому у
  reflink-пары обе стороны показывают полный размер, хотя блоки общие. Место
  надо мерить по `statvfs`: `(f_blocks - f_bfree) * f_frsize`.

Поэтому `run_xfs_branch.sh` — **отдельное плечо «стоимость reflink-копии»**,
и его числа **не сравниваются лоб в лоб** с Btrfs-снапшотом из 5.4: разная
атомарность (атомарный снапшот subvolume против обхода дерева), разная
единица работы (корень ФС против файла), разные режимы отказа. Совпадает
только вопрос «сколько стоит появление второй базы и её запись на этом
хосте», а не природа операции: атомарного снапшота на XFS этим скриптом не
появляется, и `snapshot_cmd_ms` из 5.4 с ним не сопоставляется. У branchctl
путь всегда Btrfs (внутри образа), поэтому XFS-плечо — единственный способ
посмотреть именно XFS-ветку, но ценой другой операции.

Что делает сценарий:

1. `fallocate` + `mkfs.xfs -m reflink=1` + `losetup` + `mount` под `--root`
   (по умолчанию `/var/tmp/branch-xfs`) и **отказ**, если `xfs_info` на точке
   монтирования не показывает `reflink=1`: без reflink мерить нечего.
2. Останавливает `cdc-bench-replica`, копирует датадир через `docker cp` в
   `main`, поднимает контейнер обратно; простой реплики пишется в
   `prepare.stand_downtime_ms`.
3. Один раз поднимает копию хостовым `mariadbd`, создаёт InnoDB-фикстуру
   sysbench и пустую `fixed_rows`, штатно останавливает. Дальше `main/` —
   неизменяемый источник копий.
4. На каждый прогон: `cp -a --reflink=always main branches/<label>-run-N` с
   замером времени; `filefrag -v` на самом большом файле источника и копии
   (первый экстент должен оказаться на том же физическом блоке — это и есть
   доказательство, что копия CoW, а не полная); дельта `statvfs` до и после
   копии (порядка метаданных, а не датадира — иначе скрипт падает, чтобы не
   опубликовать число от полной копии); второй `mariadbd` на копии и опрос
   сокета; вставка `--space-rows` строк; sysbench по unix-сокету; дельты
   `statvfs` вокруг каждой записи.
5. Во время sysbench — `docker exec ... SELECT 1` на живом контейнере, p50/p95
   до нагрузки и под нагрузкой (`degradation.main_probe_*`). Это грубая оценка
   просадки по round-trip, а не TPS основного инстанса.
6. Удаляет копию и меряет обе половины пофайловой модели: сам `rm -rf`
   (`cleanup.branch_delete_ms`) и сколько места вернулось
   (`cleanup.space_reclaimed_bytes`). С `--keep` копии остаются.

Требования: Linux, root, `xfsprogs` >= 5.1 (`mkfs.xfs -m reflink=1`,
`xfs_info`), GNU coreutils `cp` с `--reflink`, `docker` с запущенным
`cdc-bench-replica`, `sysbench` и хостовые `mariadbd`/`mariadb` 13.2.1 — те же
бинарники, что в 5.1. `filefrag` (e2fsprogs) нужен только для доказательства
общих экстентов: без него прогон идёт, но `copy.copy_reflink_proof=0`, а
причина записана в `note` строки CSV.

```bash
# план без изменений
bash bench/branching/run_xfs_branch.sh --size-gib 1 --runs 3 --dry-run
# проверки (read-only)
sudo bash bench/branching/run_xfs_branch.sh --size-gib 1 --check
# прогон
sudo bash bench/branching/run_xfs_branch.sh --size-gib 20 --runs 3 --label xfs-branch-20g
```

Флаги: `--size-gib`, `--runs`, `--label`, `--root`, `--keep`, `--dry-run`,
`--check`, `--force-label`, `--verbose` и те же стендовые, что у
`run_raw_branch.sh`: `--container`, `--server`, `--client`, `--mariadb-user`,
`--tables`, `--table-size`, `--space-rows`, `--write-workload`,
`--write-seconds`, `--write-threads`, `--probe-seconds`, `--ready-timeout`.

Артефакты — `bench/branching/artifacts/<label>/`: `metrics.csv` в том же
long-format с `fs=xfs`, `summary.md` с медианой/min/max и явной оговоркой о
несравнимости, `meta.env`/`meta.json` (в них записаны `copy_method` и
`atomicity`, чтобы число нельзя было оторвать от метода), `run.log` и `run-N/`
с логами sysbench, probe и второго сервера.

Что ограничивает числа:

- копия снимается при остановленной реплике; это стоимость пофайловой
  CoW-копии, а не ветвление под нагрузкой;
- копия неатомарна по построению: даже offline у неё нет общего «момента»;
  это следствие модели XFS, а не дефект замера, и именно поэтому числа не
  ставятся рядом с `snapshot_cmd_ms`;
- `du` не используется для места: `space_*` — дельты `statvfs` внутри образа,
  а не размер дерева. `copy_space_bytes` около нуля и есть честный ответ
  «копия почти бесплатна по месту»;
- второй сервер запускается с минимальным конфигом (`skip-networking`,
  `skip-log-bin`, буферный пул 128M), а не с конфигом контейнера: TPS ветки с
  контейнером не сравнивать;
- `space_branch_bytes` аддитивен по записи одной ветки, но не по числу
  одновременных веток; `--keep` копит копии и упирается в размер образа, а
  `--runs 3` без `--keep` удаляет копию после каждого прогона;
- сценарий проверен статически (`bash -n`, `shellcheck -S style`,
  `tests/smoke.sh`, `--help`, `--dry-run` и юнит-проверки хелперов на
  синтетике: `space_delta`, `statvfs`, `filefrag`-доказательство) и **не
  запускался на Linux с XFS**; живой чек-лист — ниже.

Что проверить на живой машине перед публикацией чисел:

1. `--check` зелёный: `mkfs.xfs` >= 5.1, `cp` с `--reflink`, `filefrag`.
2. Первый прогон доходит до монтирования, `xfs_info` показывает `reflink=1`;
   если нет — скрипт падает с понятным сообщением, а не копирует молча.
3. `copy.copy_reflink_proof=1`, а `copy.copy_space_bytes` в разы меньше
   `prepare.datadir_bytes` (на datadir реплики ~156 МиБ ожидаемы единицы МиБ).
4. `copy.copy_files` совпадает с `prepare.datadir_files`, а `copy_cmd_ms`
   растёт примерно по числу файлов, а не по байтам — это и есть отличие от
   снапшота.
5. `space.space_rows_bytes > 0` и `space.space_sysbench_bytes > 0`: запись в
   копию действительно аллоцирует новые экстенты.
6. `cleanup.space_reclaimed_bytes` ~ `space.space_branch_bytes`,
   `cleanup.space_residual_bytes` близко к нулю.
7. `--keep` оставляет копии и монтирование; повторный запуск с той же меткой
   без `--force-label` отказывается перезаписывать артефакты.

## 6. Быстрый старт

```bash
# 1. посмотреть план, ничего не выполняя
bash bench/branching/dry_run.sh --fs btrfs --size 20 --runs 3

# 2. проверить хост и зависимости
sudo bash bench/branching/check_env.sh --fs btrfs --size 20

# 3. подготовить loop-образ (повторный запуск — no-op)
sudo bash bench/branching/prepare_fs.sh --fs btrfs --size 20

# 4. прогнать сценарий: 3 репетиции снапшот+ветка+запись
sudo bash bench/branching/run_branch_bench.sh --fs btrfs --size 20 --runs 3

# 5. сводка (её же в конце пишет run_branch_bench.sh)
python3 bench/branching/summarize.py local/artifacts/branching
```

Матрица «ФС × размер» — это отдельные запуски:

```bash
for fs in btrfs xfs; do
  for size in 20 40; do
    sudo bash bench/branching/run_branch_bench.sh \
      --fs "$fs" --size "$size" --runs 3 --label "br-$fs-${size}g"
  done
done
python3 bench/branching/summarize.py local/artifacts/branching
```

### Флаги

Полный список — `bash bench/branching/<скрипт> --help`. Главное:

| Флаг | Скрипт | Значение |
|---|---|---|
| `--fs btrfs\|xfs` | все | внешняя ФС образа |
| `--size GiB` | все | размер **внутреннего** ветвящегося образа |
| `--extra-gib N` | prepare, run | запас внешнего образа (по умолчанию 4) |
| `--runs N` | run | репетиций внутри одной ячейки |
| `--label NAME` | run | каталог артефактов; по умолчанию `<fs>-<size>g-<utc>` |
| `--keep` | run | оставить лабораторию и монтирование для разбора |
| `--fill sysbench\|dump` | run | способ заливки; для dump нужен `--dump-file` |
| `--tables N`, `--table-size N` | run | параметры sysbench prepare |
| `--write-seconds N`, `--write-threads N` | run | фаза записи |
| `--baseline on\|off` | run | эталон записи на `main` |
| `--backup-stage on\|off` | run | справочный BACKUP STAGE |
| `--restart-probe on\|off` | run | холодный рестарт ветки |
| `--force-label` | run | перезаписать артефакты той же метки |
| `--check` | run | только предусловия |
| `--dry-run` | run, prepare | печать команд |
| `--force-remove`, `--drop-lab`, `--clean` | prepare | удалить образ / разрешить удалить лабораторию / удалить всё |
| `--init-datadir` | prepare | инициализировать `datadir` на внешней ФС (`mariadb-install-db`) для контрольного замера без branchctl |

Как заливать данные: `sysbench prepare` удобен для воспроизводимости
(`--tables 8 --table-size 1000000` даёт порядка 2–3 ГиБ на диске, это
разумный старт для 20-гигабайтного образа). `--fill dump --dump-file` берёт
обычный SQL-дамп (например, снятый с `cdc-bench-source`) и восстанавливает его
в `main`; размер дампа и время восстановления попадают в `fill_ms`.

## 7. Артефакты

```text
local/artifacts/branching/<label>/
  metrics.csv            все метрики, long format
  meta.env / meta.json   паспорт прогона
  run.log                команды и предупреждения
  lab-init.json/.err     вывод branchctl init
  fill.txt               лог sysbench prepare (или пусто для dump)
  sysbench-baseline.txt  лог базовой записи
  run-N/
    snapshot.json / .timing.json   JSON branchctl + тайминги снапшота
    branch.json / .timing.json     JSON branchctl + тайминги ветки
    sysbench-branch.txt            лог записи на ветке
  diagnostics/           state.json и логи серверов на случай падения
```

CSV — один файл на метку, колонки:

```text
timestamp,label,run,phase,metric,value,unit,fs,size_gib,note
```

`run=0` — лабораторные и одноразовые измерения (`lab`, `fill`, `baseline`,
`backup-stage`), `run=N` — репетиция. `note` — причина пропуска или
предупреждение (запятые заменены на `;`).

`meta.json` заполняется из `meta.env` плюс сведения о хосте: ядро, CPU,
память, `git rev-parse HEAD`, версии branchctl/MariaDB/sysbench. Без этих
полей число не результат, а наблюдение (см. раздел 6 методики в
`docs/bench.md`).

## 8. Как читать сводку

`summarize.py` собирает все `metrics.csv` под переданными каталогами и строит
таблицу «фаза × метрика × (размер, ФС)». В ячейке — медиана по репетициям, в
квадратных скобках p25–p75:

```text
| фаза     | метрика        | ед.  | btrfs 20G        | xfs 20G          |
| snapshot | snapshot_cmd_ms | ms   | 3962 [3890-4015] | 5554 [5485-5671] |
| branch   | branch_cmd_ms   | ms   | 5749 [5745-5952] | 8240 [8026-8373] |
| derived  | write_slowdown_pct | pct | 8.28 [6.90-8.35] | 7.45 [6.97-7.75] |
```

(числа выше — синтетический пример для проверки формата, не измерение.)

Правила чтения:

- меньше трёх репетиций — это не медиана, а наблюдение; `--min-runs`
  предупреждает о таких группах;
- IQR шире разницы между ячейками — разница не вывод;
- `derived.write_slowdown_pct` считается от `baseline` **этой же** метки:
  разные `--write-seconds`/`--write-threads` между метками делают его
  несравнимым;
- `space_*` — байты на ФС (exclusive/shared из `btrfs filesystem du`),
  `space_df_*` — занятость внешней ФС; при предвыделенном образе это разные
  вещи;
- `snapshot_downtime_pct` около 100 % — норма для offline-режима: простой и
  есть вся команда; интересно, сколько это в секундах и как растёт с
  размером.

## 9. Что проверить на живой машине

Код проверен статически (`bash -n`, `shellcheck 0.12`, `py_compile`,
`tests/smoke.sh`) и на синтетическом CSV, но не запускался на Linux с
`branchctl`. Перед публикацией чисел проверить:

1. `check_env.sh` зелёный на homelab (все FAIL закрыты).
2. `prepare_fs.sh --fs btrfs --size 20` создаёт образ, монтирует, пишет
   `state/fs.env`; повторный запуск — no-op; `--check` — PASS по всем строкам.
3. `branchctl init` внутри подготовленного образа проходит; `main` отвечает
   на `SELECT 1` через `runuser -u mysql`.
4. `--fill sysbench --tables 2 --table-size 100000` (быстрый прогон) доходит
   до конца: снапшот, ветка, рестарт, запись.
5. `snapshot_downtime_ms` близко к `snapshot_cmd_ms` (ожидаемо), а
   `snapshot.json` содержит `"online": false`.
6. `branch.json` содержит новую ветку в `instances`, а `datadir` ветки
   внутри `fs/instances/`.
7. `space_branch_exclusive_bytes` > 0 и растёт после записи.
8. `--fs xfs` проходит тот же путь (внутри образа всё равно Btrfs).
9. Очистка: без `--keep` лаборатория удалена, образ остался; `--keep`
   оставляет лабораторию и печатает путь.
10. `summarize.py` на реальном прогоне: таблица не пустая, `derived`
    посчитан, предупреждений о пропусках нет.
11. `BACKUP STAGE` на 13.2.1 поддерживается: `backup_stage_supported=1`.
    Если нет — это фиксируется как `0` с причиной в `note`, прогон не падает.

## 10. Состав

```text
bench/branching/
  README.md              этот документ
  lib/common.sh          общие функции: пути, маркер корня, dry-run, CSV
  prepare_fs.sh          loop-образ, mkfs, монтирование, состояние
  run_branch_bench.sh    сценарий: fill, snapshot, branch, restart, write
  run_raw_branch.sh      без branchctl: CoW-снапшот, старт второй базы, место, sysbench
  run_xfs_branch.sh      XFS-плечо: reflink-копия датадира, старт второй базы, место, sysbench
  run_lvm_thin_branch.sh LVM thin snapshot: ext4 на thin-LV, lvcreate -s + активация, старт, место
  build_scaled_fixture.sh собирает большой InnoDB-датадир (удвоение) для --datadir-src
  measure.py             метрики: probe, sample, watch, backup-stage, sysbench, lab, versions, meta
  summarize.py           сводка «размер × ФС × метрика», медиана/IQR
  check_env.sh           предусловия с подсказками
  dry_run.sh             матрица команд без выполнения
  tests/smoke.sh         статические проверки без root и без нагрузки
```

## 11. Что добавилось 15.12 (SSD-серия)

Серия на выделенном SSD (docs/branching.md §11.8–11.16) добавила к харнессу:

| Что | Где |
|---|---|
| `--datadir-src DIR` у `run_raw_branch.sh` / `run_xfs_branch.sh` — копия датадира с диска вместо `docker cp` (контейнер не трогаем) | §11.11, §11.13, §11.15 |
| `run_lvm_thin_branch.sh` — третье плечо: LVM thin snapshot (ext4 на thin-LV) | §11.10 |
| `--baseline-warmup N` у `run_branch_bench.sh` — N секунд прогрева перед baseline; гэп `write_slowdown_pct` не закрывает, для статьи не годится | §11.14 |
| `build_scaled_fixture.sh` — сборка большого датадира (mariadb-install-db → sysbench 8×100k → удвоение) под `--datadir-src` | §11.11–11.15 |
| 5000 мелких таблиц (`branch_big.t1..t5000`) — отдельный ad-hoc шаг, см. §11.12 | §11.12 |

Подробности, числа и оговорки — `docs/branching.md` §11.8–11.16; окружение (какой SSD, ядро,
какие версии) — Приложение F там же. Артефакты: `bench/branching/artifacts/`,
`local/artifacts/branching/`.
