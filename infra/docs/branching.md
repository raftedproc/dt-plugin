# Бранчинг MariaDB на CoW-снапшотах (Btrfs / XFS): план и результаты

> Статус: **план + живые прогоны**. 15.12 на выделенном SSD (Samsung 840 EVO
> 250 ГБ, ext4): raw-плечи Btrfs и XFS — 10 / 20 / 100 ГиБ, по 3 прогона (§11.8);
> `branchctl` собран из `drrtuy/mdb-branching`, починены 2 бага харнесса, прогнана
> серия `run_branch_bench.sh --fs btrfs` на 10 / 20 / 100 ГиБ, по 3 прогона (§11.9).
> Online-режим `branchctl` измерен 15.12 на MariaDB 13.2.2, собранной из ветки `13.2` (§11.19).
> Дополнено 15.12: LVM thin (§11.10), объём данных 3,63 → 12,0 → 23,7 → 47,0 ГиБ
> (§11.11, §11.13, §11.15), 5000 мелких таблиц (§11.12), прогрев baseline (§11.14);
> сводка для статьи — §11.16; точка 1 ГиБ — §11.18; повторный разбор и причины выбросов — §11.20. Ранее: образ 3 ГиБ (3 прогона), 10 ГиБ (2 прогона),
> XFS-копия 4 ГиБ.
>
> Дата: 2026-12-14, дополнено 2026-12-15. Репозиторий: `cdc-bench-infra`, `main`
> (HEAD двигается; при сверке — `git log -1 --format=%h`).
> Инструмент: `drrtuy/mdb-branching`, `master` @ `c0eb83a8` (2026-12-12), версия `0.1.0`.

## 0. Коротко

Нужно ответить на один вопрос: **за сколько поднимается копия базы и чем за это платим**.
Плата измеряется в трёх величинах: время до готовности, место на диске, влияние на источник.

Схема серии:

* 5 метрик (§1), две файловые системы (§3), четыре размера данных 1/10/20/100 ГБ (§2);
* Btrfs меряем через `branchctl` (offline-режим) плюс отдельно чистый `btrfs subvolume snapshot`;
* XFS меряем руками через `cp -a --reflink=always`, потому что `branchctl` XFS не умеет;
* online-режим `branchctl` (BACKUP STAGE без остановки записи) требует MariaDB ровно `13.2.2`
  (`src/main.rs:216`). Релиза 13.2.2 нет (есть `13.2.0` Preview и `13.2.1` RC), но `13.2.2` —
  это номер в `VERSION` ветки `13.2` репозитория `MariaDB/server` после тега 13.2.1
  (коммит «bump the VERSION» от 2026-11-21). Мы собрали сервер из этой ветки (`c8286a53`,
  2026-12-10) и измерили online (§11.19). Это сборка разработки, а не релиз: в таблицах «online»
  значит «13.2.2 из ветки 13.2», остальные серии — 13.2.1 RC;
* 100 ГБ на общем томе не влезает: на 2026-12-14 там ~104 ГиБ, а пиковый парный прогон на 100 ГБ требует ~204,5 ГиБ (§2.2). 15.12 владелец добавил выделенный SSD 250 ГБ — на нём 100 ГиБ прогнаны последовательно (§11.8).

Что должно получиться на выходе (ориентиры, не обещания):

| Метрика | Единица | Ожидание | Что будет означать выход за ожидание |
|---|---|---|---|
| M1 CoW-снапшот | мс | Btrfs 5–50 мс, XFS reflink 50–500 мс при фиксированном числе файлов | секунды = в снапшот попал `sync` или метаданные дорогие |
| M2 старт ветки до готовности | мс | 1–5 с | десятки секунд = recovery/инициализация InnoDB, а не CoW |
| M3 прирост места | МиБ на 1 ГиБ записей | 1,0–1,3 ГиБ | > 2 ГиБ = амплификация (метаданные/недописанные страницы) |
| M4 деградация под записью | p95, TPS | +0–10 % | ×2 и больше = `btrfs filesystem sync` держит I/O |
| M5 простой источника (offline) | с | 3–15 с на 20 ГБ | минуты = чистое выключение + recovery |

Порядок чтения: §1 — что меряем, §2 — размеры, §3 — почему две ФС нельзя сравнивать «в лоб»,
§4 — что даёт `branchctl`, §5 — процедура, §6 — шум, §7 — артефакты и отчёт,
§8 — чек-лист, §9 — риски, §10 — фазы и бюджет, §11 — первые результаты,
приложения — команды и скрипты.

## 1. Что меряем и зачем

### 1.1 Пять метрик

| ID | Метрика | Что именно фиксируем | Чем снимаем | Единица |
|---|---|---|---|---|
| **M1** | Время CoW-снапшота | (а) только снапшот, (б) снапшот + `sync`; отдельно для «источник работает» и «источник остановлен» | `btrfs subvolume snapshot` / `cp -a --reflink=always`, таймер вокруг команды | мс |
| **M2** | Старт ветки до готовности | от готового клона (Btrfs: каталог появился; XFS: копия закончилась) до первого успешного `SELECT 1`; плюс отдельно «тёплый рестарт» | свой поллер (§5.5), `server.err`, `branchctl branch create` целиком | мс |
| **M3** | Прирост занятого места после N записей | Δ занятого места образа и Δ exclusive-места ветки после 1 ГиБ логических записей, с контрольным прогоном N=0 | `btrfs filesystem usage` / `df`, `btrfs filesystem du -s`, `Innodb_pages_written` | МиБ, амплификация |
| **M4** | Деградация под записью | TPS и p95/p99 sysbench в окне снапшота против baseline того же прогона; максимальная пауза; ошибки | sysbench `--report-interval=1`, окна по времени | TPS, мс, % |
| **M5** | Простой источника (offline) | время, когда источник не принимает коннекты: `snapshot` (только снапшот) и `branch create` (снапшот + клон + старт); разложение на shutdown / снапшот / старт | клиентский поллер + stderr `branchctl` + логи | мс, с |

Зачем каждая:

* **M1** — это и есть «магия CoW»: если она не миллисекунды, вся идея не работает.
  Два числа нужны потому, что `branchctl` включает в снапшот `btrfs filesystem sync`
  (`src/storage.rs:224-242`), и без разделения невозможно понять, что именно мы намерили.
* **M2** — то, что чувствует пользователь: «ветка готова, можно коннектиться».
  Это уже не CoW, а инициализация `mariadbd`; смешивать M1 и M2 в одно число нельзя.
* **M3** — обратная сторона дешевизны: снапшот бесплатный, а расхождение веток — нет.
  Нужна амплификация (сколько диска на гигабайт записей), чтобы оценивать бюджет.
* **M4** — цена для работающего источника. На 13.2.1 её можно снять только для
  **чистого снапшота без BACKUP STAGE** (см. §1.3 и §5.10); это нижняя граница того,
  что стоила бы online-ветка, потому что BACKUP STAGE добавляет блокировку коммитов.
* **M5** — честная цифра «простоя» для того режима, который у нас реально есть.
  В BLOG_POST уже написано «150 мс lock-holding window», и это про online;
  в offline простой — секунды, и это главный сюрприз, который надо показать.

В брифе метрика называлась «простой на BACKUP STAGE». На 13.2.1 `BACKUP STAGE` через `branchctl`
недоступен (проверка версии), поэтому основной M5 — **offline-простой** (остановка + снапшот +
старт), а окно `BACKUP STAGE` — отдельный необязательный опыт (§5.10), который в пять метрик
не входит и в статью идёт только как оговорка.

### 1.2 Чего не меряем (и почему это не забывчивость)

| Что | Почему нет |
|---|---|
| `lock_wait_ms` / `lock_held_ms` из `branchctl` в offline | это поля online-снапшота (`src/main.rs:100-104`, `:231`, `:244`), в offline всегда `None`; в online они измерены (§11.19) |
| 100 ГиБ на общем томе | не влезало (§2.2); 15.12 прогнано на отдельном SSD (§11.8, §11.9) |
| холодный кэш страниц (`drop_caches`) | `drop_caches` — общесистемный, на homelab рядом живут другие сервисы; по умолчанию не делаем (§6.5) |
| несколько одновременных веток под нагрузкой | это следующий эксперимент, не первый |
| durability при отключении питания | вне рамок; `branchctl` сам этого не обещает (AGENTS.md) |
| импорт существующего продакшн-датадира | `branchctl` этого не умеет (README, «Current limitations») |

### 1.3 Ограничения инструмента, которые придётся писать в отчёт

| Ограничение | Где видно | Следствие для чисел |
|---|---|---|
| `innodb-buffer-pool-size=64M`, `innodb-log-file-size=32M` | генерируемый `server.cnf`, `src/server.rs:143-145` | все ветки стартуют с крошечным пулом; M2 — это «холодная» готовность, не продакшн |
| `skip-networking` | там же | sysbench и поллер ходят **только по unix-сокету**; TCP-метрик нет |
| `skip-log-bin` | там же | нет binlog, значит нет его влияния на снапшот (в плюс) |
| нет команды удаления ветки | README, «Other operations» | повторы идут с разными именами, место чистится только сносом всего образа |
| снапшот включает `btrfs filesystem sync` | `src/storage.rs:240` | M1(б) — честное «снапшот + сброс на диск», M1(а) — только метаданные |
| `wait_ready` опрашивает раз в 100 мс | `src/server.rs:530-547` | «total» из `branchctl` квантуется 100 мс; внешний поллер точнее |
| нет метрик по стадиям | `src/main.rs` печатает только агрегат | M5 раскладываем снаружи, по таймерам вокруг команд |
| нет релизов и тегов, только `master` | GitHub API: `releases` = 0, `tags` = 0 | собирать из исходников (`cargo build --release --locked`) |
| lab root ≤ 48 байт, образ nonsparse | `src/main.rs:361`, `src/storage.rs:97-114` | короткие пути, место выделяется сразу целиком |
| XFS не поддерживается вообще | `src/storage.rs:129-139` (только `mkfs.btrfs`) | XFS — отдельный ручной путь со своей методикой (§3.2) |

## 2. Размеры данных

### 2.1 Почему именно 1, 10, 20 и 100 ГБ

| Размер | Зачем нужен | Что на нём проверяем |
|---|---|---|
| **1 ГБ** | быстрый цикл, дешёвые повторы | методику, парный дизайн, все пять метрик «на кошке» |
| **10 ГБ** | первый размер, где метаданные и число экстентов заметны | что M1 не растёт линейно, а M5 начинает зависеть от `sync` |
| **20 ГБ** | бывший максимум общего тома; 15.12 SSD дал 100 ГиБ образа и 47 ГиБ данных | главные числа для статьи |
| **100 ГБ** | то, что просил Роман и что обещает BLOG_POST | масштабирование M1/M2/M5; на общем томе не влезало, 15.12 прогнано на отдельном SSD (§11.8, §11.9) |

### 2.2 Арифметика места: почему 100 ГБ не влезло на общем томе (оценка 14.12; итог — §11.8)

`branchctl init --size-mib` создаёт **несжимаемый** (nonsparse) образ через `posix_fallocate`
(`src/storage.rs:97-114`) и требует свободного места не меньше «размер образа + 256 МиБ».
То есть образ на 20 ГБ занимает 20 ГиБ сразу, ещё до загрузки данных.
Плюс внутри образа должно поместиться: системные таблицы (`mysql`, ~0,2 ГиБ), redo/undo,
снапшоты (метаданные) и расхождение ветки. Поэтому:

```text
образ Btrfs = S (целевой датадир) + 1 ГиБ   # системные таблицы, redo/undo, метаданные снапшотов
образ XFS   = S + 2 ГиБ                     # плюс метаданные XFS, лог и запас под refcount btree
пик_парный  = образ Btrfs + образ XFS + 1,5 ГиБ (артефакты, расхождение, логи)
пик_послед. = max(образ) + 1,5 ГиБ
```

| S, ГБ | образ Btrfs, ГиБ | образ XFS, ГиБ | пик парный, ГиБ | пик последовательный, ГиБ | влезает в ~50 ГБ |
|---:|---:|---:|---:|---:|---|
| 1 | 2 | 3 | ~6,5 | ~4,5 | да |
| 10 | 11 | 12 | ~24,5 | ~13,5 | да |
| 20 | 21 | 22 | ~44,5 | ~23,5 | **впритык**: только если 50 ГБ реально свободны и рядом ничего не пишет |
| 100 | 101 | 102 | ~204,5 | ~103,5 | **нет**, нужно ≥ 210 ГБ свободного места |

Свободное место на 2026-12-14 — ~104 ГиБ (`df -hB1`, §11), а не ~50 ГБ из первой разведки; таблица выше считалась по консервативным 50 ГБ, поэтому 20 ГБ проходят с запасом, а 100 ГБ не проходят ни при одном из двух чисел (нужно ≥ 210 ГБ).

Что ещё занимает диск на homelab и должно быть учтено в gate:

* docker-тома стенда `source-data`/`replica-data` (там своя фикстура; см. `docker system df`);
* образы контейнеров (`docker images`, несколько ГиБ);
* артефакты прогонов (логи `iostat`/`vmstat` — десятки МиБ, не проблема).

Правило gate (жёсткое): перед созданием образа `df` должен показывать
`free ≥ пик + 5 ГБ`. Не выполняется — размер пропускается или переходит в
последовательный режим (сначала Btrfs, потом XFS), и это пишется в паспорт.

**Что предлагалось делать с 100 ГБ** (развилка 14.12; решено — отдельный SSD, §11.8):

1. Найти диск на ≥ 250 ГБ свободного места: `vgs`, `lvs -o +data_percent`, `lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT`.
   Если свободные экстенты в VG есть — можно `lvextend`, но это изменение хоста, нужно согласие.
2. Или поднять стенд на AWS по `docs/bench.md` и прогнать 100 ГБ там.
3. Или честно написать в статье: «100 ГБ — план, не измерено» (не понадобилось: 15.12 100 ГиБ прогнаны на SSD, §11.8–11.9).

> **Сделано (15.12):** владелец добавил отдельный SSD 250 ГБ (Samsung 840 EVO, ext4, `/mnt/branch-ssd`); на нём 10, 20 и 100 ГиБ прогнаны обоими плечами — §11.8.

### 2.3 Как набрать размер: фикстура

Фикстура одна на размер и **переносится** между ФС копией датадира (§5.4), чтобы байты были те же.

1. `sysbench oltp_read_write --table-size=100000 --tables=8 prepare` в базу `bench` — десятки-сотни МиБ и быстро (точный объём зависит от набора символов; измерить `du`).
2. Удвоение: `INSERT INTO bench.sbtestN SELECT id + (SELECT COUNT(*) …), k, c, pad FROM bench.sbtestN`,
   пока до цели не останется ~3 %. Число строк удваивается: 100k → 200k → … → 6,4M за 6 шагов.
3. Добор: `INSERT … SELECT … LIMIT <остаток>` до попадания в цель ±3 %.
4. Таблица для M3: `bench.fill4k (id INT PRIMARY KEY, payload VARBINARY(4096))`,
   ровно 262 144 строки = 1 ГиБ «жирных» страниц, чтобы обновление всех строк давало предсказуемые 1 ГиБ записей.
5. `ANALYZE TABLE` по всем таблицам, затем снять `du -sb` датадира и `COUNT(*)`/`SUM(k)` по таблицам.

Почему удвоение, а не `prepare --table-size=10M`: `prepare` вставляет построчно и на этом диске
10 ГБ будут собираться десятки минут. Удвоение пишет ~2× финального объёма, но крупными
транзакциями. Оценку «байт на строку» берём **измеренную** после первого шага (`du -sb / COUNT(*)`),
а не из головы: `CHAR(120)`/`CHAR(60)` в utf8mb4 дают другую цифру, чем в latin1.

Контроль одинаковости между ФС обязателен: `COUNT(*)`, `MIN(id)`, `MAX(id)`, `SUM(k)` по каждой
таблице должны совпасть до и после переноса (это дёшево, в отличие от `CHECKSUM TABLE` на 20 ГБ).

## 3. Файловые системы: две разные методики

### 3.1 Btrfs: `subvolume snapshot`

* Снапшот — это новый сабвольюм с начальным содержимым: extents общие, копируются только
  метаданные (корень дерева extents). Стоимость не зависит от объёма данных, зависит от
  числа файлов/экстентов и от `sync`.
* `branchctl` делает `btrfs subvolume snapshot [-r] <src> <dst>` + `btrfs filesystem sync <parent>`
  (`src/storage.rs:224-242`): read-only база, затем writable клон из неё (`src/main.rs:264`).
* ФС создаётся `mkfs.btrfs` без опций (`src/storage.rs:135`) — по умолчанию metadata DUP, data single
  (**проверить** `btrfs filesystem df`); монтируется `-t btrfs -o nosuid,nodev` (`src/storage.rs:201`).
  Никакого `compress`, `autodefrag` — хорошо для честности.
* Учёт места: `btrfs filesystem usage` даёт `Used` (реально занято) и `Device allocated`
  (включая зарезервированные чанки) — **отчитываемся по `Used` и `df`, не по `Device allocated`**.
  `btrfs filesystem du -s <subvol>` даёт total/exclusive/set-shared, но это полный обход (на 20 ГБ — десятки секунд).
  qgroup-ы **не включаем**: они меняют поведение и сами стоят производительности.
* Удаление: `btrfs subvolume delete` — быстро; но `branchctl` такой команды не имеет,
  поэтому чистим образ целиком (§5.11).

### 3.2 XFS: reflink через `cp --reflink=always`

* XFS умеет разделять экстенты между файлами через refcount btree; `mkfs.xfs` включает это
  **по умолчанию** (`-m reflink=1` при `crc=1`, см. `mkfs.xfs(8)`, раздел `reflink=value`).
  Проверка на месте: `xfs_info /mnt | tr ',' '\n' | grep reflink` → `reflink=1`.
* Копия делается пофайлово: `cp -a --reflink=always <src>/ <dst>/`.
  `--reflink=always` падает, если CoW недоступен (`cp(1)`), — это хорошо: не получим молчаливый полный копир.
* **Ключевая асимметрия**: снапшота каталога в XFS нет. `cp` идёт файл за файлом,
  поэтому копия **не атомарна**: если источник пишет, получим несогласованный набор файлов.
  Значит XFS-ветка возможна только offline (источник остановлен) — и это принципиально другой
  продукт, чем online-снапшот Btrfs.
* Стоимость копии ∝ числу файлов и экстентов, не объёму. Датадир MariaDB — это десятки-сотни
  файлов (`ibdata1`, redo-логи — `ib_logfile*` или `#innodb_redo/*`, зависит от версии, — и `*.ibd`),
  поэтому 20 ГБ из сотни крупных файлов копируются быстрее, чем те же 20 ГБ из 5 000 мелких
  таблиц (§5.13, вариант «много мелких таблиц»).
* Учёт места: `df` по образу; `du` **врёт** (shared-блоки считаются полными), поэтому нужен
  `filefrag -v` / `xfs_io -c "fiemap -v"` для проверки флага shared, а амплификацию считать по `df`.
* Удаление: `rm -rf` копии — пофайлово и медленно; замерить один раз как скрытую стоимость.

### 3.3 Почему цифры Btrfs и XFS нельзя сравнивать «в лоб»

| Свойство | Btrfs (`branchctl`) | XFS (`cp --reflink`) |
|---|---|---|
| Атомарность | да (атомарный снапшот сабвольюма) | нет (пофайлово) |
| Можно ли с работающего источника | да (crash-consistent) | нет (нужен останов) |
| Стоимость от объёма | не зависит | не зависит |
| Стоимость от числа файлов | слабо | сильно |
| Инструмент | `branchctl` | руками (свой cnf/старт) |
| Консистентность offline-копии | чистая (сервер остановлен) | чистая (сервер остановлен) |
| Простой источника | полный (offline) | полный (offline) |

Отсюда правила сравнения:

1. **Основное сравнение — offline против offline**: обе ФС останавливают источник, обе дают чистую копию.
   Только тогда «время до готовности» и «простой» сопоставимы.
2. **Одна фикстура, один `server.cnf`, один поллер, один sysbench** — иначе разница ФС утонет в разнице настроек.
3. **Парный дизайн** на 1 ГБ (Btrfs и XFS по очереди, 5 пар) — там, где место позволяет держать оба образа;
   на 10/20 ГБ — последовательные блоки с калибровкой шума (§6). В серии 15.12 — n=3, последовательно, без калибровки и парного дизайна (§11.8).
4. **В каждой строке таблицы подписан режим**: `offline`, `snapshot-only`, `under-load`.
   Строки с разным режимом не сравниваются между собой.
5. Online-числа для XFS **не существуют**; если в статье появится «XFS vs Btrfs online», это ошибка.
6. В существующем харнессе `--fs xfs` — это **внешняя** ФС образа (внутри всё равно Btrfs), а не
   reflink-ветка. Это другая метрика; путать её с плечом XFS из §3.2 нельзя (Приложение B).

### 3.4 Что у нас общего для обеих ФС (иначе не сравнить)

| Параметр | Значение |
|---|---|
| Фикстура | одна и та же копия датадира, перенесённая с Btrfs на XFS (§5.4) |
| `server.cnf` | как у `branchctl`: 64M pool, 32M log, `skip-networking`, `skip-log-bin`, `event-scheduler=OFF` |
| Пользователь | `mysql` (uid ≠ 0), все SQL — от OS-пользователя `mysql` по unix-сокету |
| Готовность | AF_UNIX handshake + `SELECT 1` (§5.5) |
| Нагрузка | sysbench 1.0.20, `oltp_read_write`, фиксированный rate и потоки |
| Шум | одни и те же коллекторы (`iostat`, `vmstat`, `mpstat`, PSI, loadavg) |
| Единицы | мс, ГиБ, TPS; медиана по n, размах min..max |

## 4. `branchctl`: что даёт и что делаем руками

Ниже — не пересказ README, а то, что реально проверено по репозиторию `drrtuy/mdb-branching`
(`master` @ `c0eb83a8`): `README.md`, `AGENTS.md`, `BLOG_POST.md`, `src/main.rs`, `src/storage.rs`,
`src/server.rs`, `Cargo.toml`. Ссылки вида `src/main.rs:216` — на этот коммит.

### 4.1 Команды и что они печатают (по `src/main.rs`)

| Команда | Что делает | Что печатает | Код |
|---|---|---|---|
| `init --size-mib N [--user mysql] [--server …] [--install-db …] [--client …]` | создаёт образ, `mkfs.btrfs`, loop, mount, `mariadb-install-db`, стартует `main` | JSON статуса в stdout | `main.rs:402-451` |
| `start NAME` / `stop NAME` | старт/чистый стоп отдельного `mariadbd` | JSON статуса | `main.rs:143-181` |
| `snapshot NAME --from main [--online]` | read-only снапшот; offline = стоп/снапшот/старт | строку `offline shutdown/snapshot/restart: N ms` в stderr; JSON | `main.rs:182-213` |
| `branch create NAME --from main [--online]` | снапшот + writable клон + конфиг + старт + готовность | ту же строку про offline; JSON | `main.rs:255-270` |
| `list` / `status` | состояние | JSON: `phase`, `loop_device`, `filesystem_uuid`, `instances{phase,running,pid,datadir,socket}`, `snapshots{online,lock_wait_ms,lock_held_ms}` | `main.rs:271-287`, `466-470` |
| `mount` / `unmount` | повторный монтаж образа / размонтирование + detach | JSON | `main.rs:288-332` |

Что из этого — метрики, а что нет:

* `offline shutdown/snapshot/restart: N ms` — **единственная** готовая метрика; это сумма
  «стоп источника + снапшот + старт источника до готовности», то есть M5 целиком, но без разложения.
* `online backup lock wait: N ms; held through snapshot/release: N ms` — online-метрика,
  которую мы получить не можем (`main.rs:247`).
* Готовность клона и полное время `branch create` инструмент **не печатает** — меряем снаружи.
* `snapshots[].lock_wait_ms/lock_held_ms` в offline всегда `null`.

### 4.2 Чего `branchctl` не умеет (и что это значит для плана)

Метрик нет → все тайминги снимаются внешним харнессом (§5, Приложение B).
Нет удаления ветки → имена `b1..b5`, чистка только сносом образа (§5.11).
Нет XFS → отдельный ручной путь (§3.2, §5.3).
Нет настройки пула/log/порта → все ветки 64M/skip-networking; это фиксированная константа серии.
Нет online на 13.2.1 → M4/M5 только offline-варианты (§1.2).
Нет релизов → сборка из исходников (§4.3).

### 4.3 Сборка

```bash
# на homelab, обычным пользователем (не root)
rustc --version   # нужен >= 1.89: edition 2024, rust-version = "1.89"
cargo --version
git clone https://github.com/drrtuy/mdb-branching.git ~/src/mdb-branching   # приватный, нужен доступ
cd ~/src/mdb-branching
cargo build --release --locked      # ~1-2 мин, зависимости зафиксированы в Cargo.lock
cargo test --locked                 # обычные тесты, без root и без образов
./target/release/branchctl --help
```

* Релизов и тегов в репозитории нет (`gh api .../releases` → 0, `/tags` → 0), только `master`.
  Значит версия = коммит `c0eb83a8`; её и писать в паспорт.
* Если на homelab нет сети до crates.io — `cargo vendor` на машине с сетью,
  перенести `vendor/` и собрать с `.cargo/config.toml` (зависимости чистые Rust: `anyhow`, `clap`, `libc`, `serde`, `serde_json`).
* Root-only acceptance-тесты (`--test offline/online -- --ignored`) на homelab **не запускаем**:
  они создают 2 ГиБ образы в `/tmp` и нам не нужны.
* `RUSTFLAGS='-D warnings' cargo build --release --locked` — если хотим проверить, что сборка без предупреждений.

### 4.4 MariaDB на хосте: обязательное предусловие

`branchctl` работает **не с контейнером**, а с бинарями на хосте:
`/usr/sbin/mariadbd`, `/usr/bin/mariadb-install-db`, `/usr/bin/mariadb` по умолчанию,
и требует, чтобы они были root-owned и не group/world-writable (`src/server.rs:46-51`),
а версия сервера и клиента совпадала (`src/server.rs:77`). `basedir` вычисляется как
`dirname(dirname(server))` (`src/server.rs:204`).

На 15.12 MariaDB 13.2.1 установлена и на хосте: `/usr/sbin/mariadbd` (13.2.1-MariaDB-ubu2604), `/usr/bin/mariadb`, `/usr/bin/mariadb-install-db`; `/opt/mariadb-13.2.1` не создавали (ниже — разведка 14.12, историческая развилка):

| Вариант | Как | Риск |
|---|---|---|
| **A (основной)** | распаковать официальный тарбол `mariadb-13.2.1-linux-systemd-x86_64.tar.gz` из `archive.mariadb.org/mariadb-13.2.1/bintar-linux-systemd-x86_64/` в `/opt/mariadb-13.2.1`, передать пути в `init` | нужно проверить `ldd`: на хосте Ubuntu 26.10 библиотеки новее, чем в сборке; тарбол несёт свои `lib/`, но не всё |
| B (fallback) | вытащить бинари из образа `cdc-bench/mariadb:13.2.1` через `docker cp` | сборка под Ubuntu 24.04, на 26.10 может не найти `libssl.so.3`; хрупко |
| C | поставить пакеты 13.2.1 из `archive.mariadb.org` в систему | поднимет системный `mariadb`, может конфликтовать с docker-стендом и занять порт 3306 |

Проверки для варианта A (обязательны до серии):

```bash
sudo tar -xzf mariadb-13.2.1-linux-systemd-x86_64.tar.gz -C /opt
sudo mv /opt/mariadb-13.2.1-linux-systemd-x86_64 /opt/mariadb-13.2.1
sudo /opt/mariadb-13.2.1/bin/mariadbd --version        # ждём 13.2.1
sudo /opt/mariadb-13.2.1/bin/mariadb --version         # та же версия
ldd /opt/mariadb-13.2.1/bin/mariadbd | grep -i 'not found' || echo 'ldd ok'
sudo chown -R root:root /opt/mariadb-13.2.1 && sudo chmod -R go-w /opt/mariadb-13.2.1
id mysql                                                # пользователь должен существовать
```

Версия — `13.2.1 RC` (release API: «MariaDB Server 13.2.1 RC», 2026-11-23). В паспорт и в статью.
`--online` на 13.2.1 откажет: `ensure!(self.binaries.version == "13.2.2" …)`.
Парсер версии отрезает суффикс сборки (`src/server.rs:53-64`). 13.2.2 берётся из ветки `13.2`
(`build_mariadb_13_2.sh`: клон `MariaDB/server`, сборка в `ubuntu:24.04`, префикс в
`/mnt/branch-ssd/mariadb-13.2.2`; путь должен быть читаем пользователем `mysql`, бинарники — root-owned).

## 5. Процедура

### 5.0 Переменные и общий каркас

Все команды — для homelab, из клона репозитория; `sudo` настроен без пароля (`sudo -n true` проходит).

```bash
export REPO=$HOME/src/cdc-bench-infra       # клон репозитория на homelab
export BR=/srv/branchbench                 # рабочий каталог серии, создаётся один раз
export MDB=/opt/mariadb-13.2.1             # 14.12: тарбол (§4.4); 15.12 — системные /usr/sbin/mariadbd, /usr/bin/mariadb*
export BIN=$HOME/src/mdb-branching/target/release/branchctl
export S=20                                # целевой размер датадира, ГиБ
export LAB=$BR/${S}g/btrfs/lab             # лаборатория branchctl (<= 48 байт!)
export XROOT=$BR/${S}g/xfs                 # корень XFS-части
export LABEL=branching-$(date +%F)
export ART=$REPO/local/artifacts/branching/$LABEL
export RUN=$ART/btrfs-${S}g-r1             # каталог артефактов текущего прогона
mkdir -p "$RUN"
```

Практически батареи гоняет `bench/branching/run_branch_bench.sh` (Приложение B); ручные шаги
ниже — reference implementation: по ним видно, что именно должна делать каждая фаза, и по ним
же отлаживают харнесс, когда он расходится с ожиданием.

Один прогон = один каталог репетиции `run-N/` внутри `$ART`; всё, что снято, лежит там (§7.1).
Артефакты — в клоне репозитория (там `local/artifacts/` уже в `.gitignore`), образы — в `$BR`
на большом FS. Если клона на homelab нет, его надо привезти (`rsync`/`git clone`) до начала серии.

### 5.1 Gate: без этих проверок серия не начинается

| # | Проверка | Команда | Что должно быть |
|---|---|---|---|
| 0 | харнесс видит хост | `bash bench/branching/check_env.sh` (или `--strict`) | все строки PASS, либо SKIP с причиной |
| 1 | `sudo` без пароля | `sudo -n true && echo ok` | `ok` |
| 2 | `branchctl` собран и запускается | `sudo "$BIN" --help` | код возврата 0 |
| 3 | btrfs-progs | `btrfs --version; mkfs.btrfs --version` | любые версии, команды есть |
| 4 | xfsprogs | `mkfs.xfs -V; xfs_info -V` | команды есть |
| 5 | loop | `ls -l /dev/loop-control; losetup -f` | есть control и свободный `/dev/loopN` |
| 6 | MariaDB на хосте | `"$MDB/bin/mariadbd" --version` | `13.2.1`, `ldd` без `not found` |
| 7 | пользователь | `id mysql` | uid ≠ 0 |
| 8 | MariaDB не запущена как сервис | `systemctl is-active mariadb 2>/dev/null` | `inactive`/`unknown` |
| 9 | место | `df -hB1 "$BR"` | свободно ≥ пик + 5 ГБ (§2.2) |
| 10 | мусор от прошлых попыток | `mount \| grep branchbench; losetup -a \| grep branchbench` | пусто |
| 11 | соседи | `docker ps --format '{{.Names}}'; cat /proc/loadavg` | известно, что живёт рядом (§6.1) |
| 12 | sysbench | `sysbench --version` или контейнер `client` | 1.0.20 (как в стенде) |
| 13 | sysstat | `iostat -V; mpstat -V; pidstat -V` | есть |
| 14 | PSI | `ls /proc/pressure` | `cpu io memory` (если нет — писать «нет PSI») |

Если gate не проходит — серия не начинается: половина чисел будет про другое.

Порядок работ по ФС и размерам (он же — порядок в журнале серии):

| Шаг | Размер | ФС | Режим | Что делаем |
|---|---:|---|---|---|
| 1 | 1 ГБ | Btrfs | парный | лаборатория, фикстура, батареи A–D; XFS-образ создаём и переносим фикстуру |
| 2 | 1 ГБ | XFS | парный | те же батареи, вперемешку с Btrfs по 5 пар |
| 3 | 1 ГБ | — | — | калибровка (10 прогонов снапшота), таблица F |
| 4 | 10 ГБ | Btrfs → XFS | последовательный | блок Btrfs целиком, затем блок XFS (место не держит оба) |
| 5 | 20 ГБ | Btrfs → XFS | последовательный (парный — только если `df` позволяет) | главные числа |
| 6 | 100 ГиБ (образ) | Btrfs/XFS | последовательно | выполнено 15.12 на /mnt/branch-ssd (§11.8, §11.9) |

Внутри каждого блока: **A** (снапшоты) → **B** (offline-ветка, готовность, простой) → **C** (место) →
**D** (деградация) → **E** (опционально) → уборка. D идёт последней, потому что она пишет в `main`
и меняет состояние источника для следующих шагов.

### 5.2 Btrfs: образ и лаборатория

```bash
sudo mkdir -p "$BR/${S}g/btrfs" "$BR/${S}g/xfs"
sudo "$BIN" --root "$LAB" init \
  --size-mib $(( S * 1024 + 1024 )) \
  --server "$MDB/bin/mariadbd" \
  --install-db "$MDB/bin/mariadb-install-db" \
  --client "$MDB/bin/mariadb" \
  --user mysql
sudo "$BIN" --root "$LAB" status | jq '{phase, loop_device, main: .instances.main.phase}'
sudo mkdir -p "$LAB/fs/bench"      # только наши снапшоты, вне instances/ и snapshots/
```

`init` создаёт образ, `mkfs.btrfs`, loop, монтирует в `$LAB/fs`, делает `mariadb-install-db`
и стартует `main`. Дальше `main` живёт под управлением `branchctl`; наши сабвольюмы лежат
в `fs/bench/` и state.json не трогают.

Проверить, что получилось ровно то, что думаем:

```bash
sudo btrfs filesystem usage -b "$LAB/fs" | sed -n '1,12p'
sudo findmnt -no TARGET,FSTYPE,OPTIONS "$LAB/fs"
sudo jq '{phase, imagesize: .instances}' "$LAB/state.json" >/dev/null; sudo ls -l "$LAB/disk.img"
```

### 5.3 XFS: образ

```bash
export IMG=$XROOT/xfs.img
sudo mkdir -p "$XROOT/mnt"
sudo fallocate -l $(( (S + 2) * 1024 * 1024 * 1024 )) "$IMG"   # nonsparse, как у branchctl
sudo mkfs.xfs -f -L "bb${S}g" "$IMG"
sudo ls -l "$IMG"                       # размер = (S+2) ГиБ, занято столько же
export LOOP=$(sudo losetup --find --show --nooverlap "$IMG")
sudo mount -t xfs -o noatime,nodiratime "$LOOP" "$XROOT/mnt"
sudo xfs_info "$XROOT/mnt" | tr ',' '\n' | grep -E 'reflink|rmapbt|crc'
sudo mkdir -p "$XROOT/mnt"/{main,branches} "$XROOT/run"/{main,tmp}
```

`xfs_info` должен показать `reflink=1`. Если `reflink=0` — образ сделан с `-m crc=0`,
пересоздать: без reflink весь план по XFS теряет смысл.

### 5.4 Фикстура и перенос в XFS

Порядок важен: фикстура строится **один раз** на Btrfs, потом её байты переносятся на XFS,
чтобы обе ФС мерили один и тот же датадир.

```bash
# 1) база и таблицы sysbench (мало строк, быстро)
SQL() { sudo -u mysql -- "$MDB/bin/mariadb" --no-defaults --protocol=SOCKET \
        --socket="$LAB/run/main/server.sock" --user=mysql --batch --raw --skip-column-names -e "$1"; }
SQL 'CREATE DATABASE bench'
sudo -u mysql -- sysbench oltp_read_write --db-driver=mysql \
  --mysql-socket="$LAB/run/main/server.sock" --mysql-user=mysql --mysql-db=bench \
  --tables=8 --table-size=100000 prepare
SQL 'SELECT COUNT(*) FROM bench.sbtest1'

# 2) наращивание удвоением до цели-3%, затем добор LIMIT
for i in $(seq 1 6); do
  for t in 1 2 3 4 5 6 7 8; do
    SQL "INSERT INTO bench.sbtest$t (id,k,c,pad) SELECT id + (SELECT COUNT(*) FROM bench.sbtest$t), k, c, pad FROM bench.sbtest$t"
  done
  SQL 'SELECT COUNT(*) FROM bench.sbtest1'
done
```

Дальше — добор до цели (число строк считать по измеренному «байт на строку»), таблица под M3,
`ANALYZE` и снятие контрольных чисел:

```bash
SQL 'CREATE TABLE bench.fill4k (id INT PRIMARY KEY, payload VARBINARY(4096) NOT NULL) ENGINE=InnoDB'
SQL 'INSERT INTO bench.fill4k SELECT seq, CONCAT(RANDOM_BYTES(1024), RANDOM_BYTES(1024), RANDOM_BYTES(1024), RANDOM_BYTES(1024)) FROM seq_1_to_262144'
SQL 'ANALYZE TABLE bench.sbtest1, bench.sbtest2, bench.sbtest3, bench.sbtest4, bench.sbtest5, bench.sbtest6, bench.sbtest7, bench.sbtest8, bench.fill4k'
sudo du -sb "$LAB/fs/instances/main" | tee "$RUN/fixture-du.txt"
SQL 'SELECT COUNT(*), MIN(id), MAX(id), SUM(k) FROM bench.sbtest1' | tee -a "$RUN/fixture-check.txt"
```

`seq_1_to_262144` — виртуальная таблица движка `sequence` (в MariaDB доступна по умолчанию;
если вдруг нет — цикл вставок пачками; **проверить** на месте). `RANDOM_BYTES()` появился в
MariaDB 10.10 и принимает **не больше 1024 байт за вызов**, поэтому 4 КиБ собираются из четырёх
вызовов; если функции нет — `UNHEX(REPEAT(SHA2(CONCAT(seq, RAND()), 256), 16))` (медленнее, но один раз).

Перенос в XFS (источник уже остановлен, снапшот read-only — байты не меняются):

```bash
# 3) остановить main и заморозить датадир
sudo "$BIN" --root "$LAB" stop main
sudo btrfs subvolume snapshot -r "$LAB/fs/instances/main" "$LAB/fs/bench/frozen"
sudo btrfs filesystem sync "$LAB/fs/bench"

# 4) скопировать замороженный датадир в XFS (полная копия, не reflink: ФС разные)
sudo cp -a "$LAB/fs/bench/frozen/." "$XROOT/mnt/main/"
sudo sync
sudo du -sb "$XROOT/mnt/main" | tee "$RUN/xfs-main-du.txt"
```

Конфиг для XFS-инстансов — копия того, что генерирует `branchctl` (`src/server.rs:143-145`),
с подставленными путями. Один файл на инстанс, владелец `mysql`, режим 0600:

```bash
mk_cnf() { # $1 = имя инстанса, $2 = datadir, $3 = runtime-каталог
  sudo mkdir -p "$3/tmp"; sudo chown mysql:mysql "$3" "$3/tmp"; sudo chmod 700 "$3"
  sudo tee "$3/server.cnf" >/dev/null <<CNF
[mariadbd]
datadir="$2"
socket="$3/server.sock"
pid-file="$3/server.pid"
log-error="$3/server.err"
tmpdir="$3/tmp"
innodb-buffer-pool-size=64M
innodb-log-file-size=32M
skip-networking
skip-log-bin
skip-slave-start
event-scheduler=OFF
loose-wsrep-on=OFF
CNF
  sudo chown mysql:mysql "$3/server.cnf"; sudo chmod 600 "$3/server.cnf"
}
mk_cnf main "$XROOT/mnt/main" "$XROOT/run/main"
sudo "$MDB/bin/mariadbd" --defaults-file="$XROOT/run/main/server.cnf" --user=mysql &
```

После старта — сверить, что данные те же, и вернуть Btrfs в строй:

```bash
# 5) проверка одинаковости и старт main на Btrfs
sudo -u mysql -- "$MDB/bin/mariadb" --no-defaults --protocol=SOCKET --socket="$XROOT/run/main/server.sock" \
  --user=mysql --batch --raw --skip-column-names -e \
  'SELECT COUNT(*), MIN(id), MAX(id), SUM(k) FROM bench.sbtest1' | tee -a "$RUN/fixture-check.txt"
sudo "$BIN" --root "$LAB" start main
```

Строки `fixture-check.txt` от Btrfs и XFS должны совпасть. Если нет — размеры/данные разные,
серия недействительна (правило дисквалификации §6.4).

### 5.5 Готовность: что считаем «принимает коннекты»

Определение (одно для обеих ФС):

1. **handshake** — удалось подключиться к unix-сокету и получить первый байт приветствия сервера;
2. **select1** — сразу после handshake `SELECT 1` по тому же сокету вернул ответ.

Второй шаг добавляет ~10–20 мс на запуск клиента, поэтому в отчёте два числа и явная пометка.
`branchctl` внутри считает готовностью успешный `SELECT @@datadir` с опросом раз в 100 мс
(`src/server.rs:530-547`) — его «total» квантуется этим интервалом.

Поллер — reference-реализация ниже (`poll_ready.py`; в харнессе то же должен уметь
`measure.py watch`/`ready`, см. Приложение B). В режиме `--once` он ждёт handshake и пишет в CSV
пары «монотонное время, событие»; в режиме `--watch` висит и пишет переходы `ok`/`missing`
(connect refused тоже считается `missing`) — это нужно для M5.

```python
#!/usr/bin/env python3
# poll_ready.py SOCK OUT.csv --once | --watch [--timeout 120]
import socket, sys, time

sock_path, out = sys.argv[1], sys.argv[2]
mode = sys.argv[3] if len(sys.argv) > 3 else "--once"
timeout = 120.0
if "--timeout" in sys.argv:
    timeout = float(sys.argv[sys.argv.index("--timeout") + 1])

def state():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(0.2)
    try:
        s.connect(sock_path)
        return "ok" if s.recv(1) else "missing"
    except OSError:
        return "missing"
    finally:
        s.close()

start = time.monotonic_ns()
deadline = start + int(timeout * 1e9)
last = None
with open(out, "a", buffering=1) as f:
    while time.monotonic_ns() < deadline:
        now = time.monotonic_ns()
        cur = state()
        if cur != last:
            f.write(f"{now},{cur},{time.time_ns()}\n")
            last = cur
            if mode == "--once" and cur == "ok":
                sys.exit(0)
        time.sleep(0.02 if mode == "--watch" else 0.005)
sys.exit(2 if mode == "--once" else 0)
```

`time.monotonic_ns()` — это `CLOCK_MONOTONIC`, он общий для процессов на хосте, поэтому
таймстемпы поллера и харнесса сравнимы. Стенные часы (`time.time_ns`) пишем рядом для отчёта.

### 5.6 Батарея A — M1, чистое время снапшота

Цель: отделить «снапшот» от «снапшот + сброс на диск» и от «пользовательская команда».

**Btrfs, источник работает** (5 повторов, между повторами удаляем сабвольюм).
Обёртка `ms` печатает миллисекунды вокруг команды; запуск python в измеряемое окно не входит:

```bash
ms() { python3 - "$@" <<'PY'
import subprocess, sys, time
t0 = time.monotonic_ns()
rc = subprocess.run(sys.argv[1:]).returncode
print(f"{(time.monotonic_ns() - t0) / 1e6:.1f}")
sys.exit(rc)
PY
}

for r in $(seq 1 5); do
  SNAP=$LAB/fs/bench/a$r
  snap_ms=$(ms sudo btrfs subvolume snapshot -r "$LAB/fs/instances/main" "$SNAP")
  sync_ms=$(ms sudo btrfs filesystem sync "$LAB/fs/bench")
  printf '%s,%s,%s\n' "$r" "$snap_ms" "$sync_ms" >> "$RUN/timings-A-btrfs.csv"
  sudo btrfs subvolume delete "$SNAP"
done
```

То же при остановленном источнике (A3) — это ровно то, что делает offline-ветка:
`stop main`, те же две команды, `start main`.

Если `btrfs subvolume delete` откажет на read-only снапшоте (**проверить** на своей версии btrfs-progs),
сначала снять флаг: `sudo btrfs property set "$SNAP" ro false`, затем удалить.

Варианты, которые надо снять в этой батарее:

| Вариант | Что именно | Зачем |
|---|---|---|
| A1 | `btrfs subvolume snapshot -r`, источник работает | чистая стоимость CoW под живой базой |
| A2 | A1 + `btrfs filesystem sync` | то, что делает `branchctl`; видно цену сброса |
| A3 | то же при **остановленном** источнике | сравнение с offline-веткой |
| A4 | `cp -a --reflink=always` на XFS (источник стоит) | M1 для XFS |
| A5 | A4 + `sync` | M1(б) для XFS |
| A6 | A4 при работающем источнике — **только для M4**, копия невалидна | цена reflink-копии для I/O |

Для каждой строки фиксируем характеристики датадира, иначе XFS-числа будут «про файлы»:

```bash
sudo find "$LAB/fs/instances/main" -type f | wc -l | tee "$RUN/datadir-files.txt"
sudo du -sb "$LAB/fs/instances/main" | tee "$RUN/datadir-bytes.txt"
sudo filefrag -v "$LAB/fs/instances/main/ibdata1" | tail -n +3 | wc -l | tee "$RUN/ibdata1-extents.txt"
```

XFS-копия делается так (дестинация не должна существовать; `cp` должен идти от root, чтобы сохранить владельца):

```bash
X=$(ms sudo cp -a --reflink=always "$XROOT/mnt/main" "$XROOT/mnt/branches/a$r")
Xs=$(ms sudo sync)
sudo rm -rf "$XROOT/mnt/branches/a$r"
```

### 5.7 Батарея B — M2 (готовность) и M5 (простой)

**Btrfs, через `branchctl`** (5 повторов; каждая ветка — новое имя, удаления нет).
Оба поллера поднимаются **до** команды: ветка стартует быстро, и `--once` можно опоздать.

```bash
python3 bench/branching/poll_ready.py "$LAB/run/main/server.sock" "$RUN/outage-b$r.csv" --watch & WATCH=$!
python3 bench/branching/poll_ready.py "$LAB/run/b$r/server.sock"  "$RUN/ready-b$r.csv"  --once --timeout 180 & POLL=$!
sleep 0.3
date +%s%N > "$RUN/cmd-start.ns"
sudo "$BIN" --root "$LAB" branch create "b$r" --from main \
  2> "$RUN/branchctl-b$r.err" > "$RUN/branchctl-b$r.json"
date +%s%N > "$RUN/cmd-end.ns"
wait $POLL; date +%s%N > "$RUN/ready-at.ns"
sudo -u mysql -- "$MDB/bin/mariadb" --no-defaults --protocol=SOCKET \
  --socket="$LAB/run/b$r/server.sock" --user=mysql --batch --raw --skip-column-names -e 'SELECT 1' >/dev/null
kill $WATCH; wait $WATCH 2>/dev/null || true
grep -o 'offline shutdown/snapshot/restart: [0-9]* ms' "$RUN/branchctl-b$r.err"
```

Что даёт этот прогон:

* `offline shutdown/snapshot/restart: N ms` — простой **источника** по часам `branchctl` (M5);
* `outage-b$r.csv` — простой с точки зрения клиента (последний `ok`, затем `missing`, затем `ok`):
  независимая проверка той же величины, расхождение > 10 % — разбираться;
* `cmd-end − cmd-start` — полное время ветки (то, что чувствует пользователь): M2 + M5 + JSON;
* `ready-at.ns − cmd-start.ns` — время до готовности ветки (M2) по внешним часам;
* из `branchctl-b$r.json` берём `instances.b$r.phase` и `snapshots.*.phase`, чтобы не принять
  неудачный прогон за результат.

Разложение M5 для Btrfs (приблизительное, но проверяемое):

* `shutdown` = первое `missing` сокета `main` минус последний `ok`;
* `ready_src` = первое `ok` сокета `main` после этого — момент мы видим, а вот момент *запуска* нет;
* `snapshot` = из батареи A (отдельное измерение);
* `residual = outage − shutdown − snapshot − ready_src` — остаток, который нельзя разложить снаружи.

Файл `ready-b$r.csv` даст `handshake_ns`; `SELECT 1` после него — это уже «готов принимать запросы».

Тёплый рестарт (отдельная метрика, не смешивать с первым стартом):

```bash
sudo "$BIN" --root "$LAB" stop "b$r"
python3 bench/branching/poll_ready.py "$LAB/run/b$r/server.sock" "$RUN/restart-b$r.csv" --once &
sudo "$BIN" --root "$LAB" start "b$r"
```

Важная оговорка: offline-ветка — это копия **чисто остановленной** базы, recovery при старте нет.
Поэтому M2 здесь — «холодная инициализация», а не «recovery crash-consistent образа».
Для online-ветки M2 была бы больше; это надо написать в отчёте.

**XFS, руками** (те же 5 повторов, каждый раз чистая копия):

```bash
python3 bench/branching/poll_ready.py "$XROOT/run/main/server.sock" "$RUN/outage-x$r.csv" --watch & WATCH=$!
t0=$(date +%s%N)
sudo -u mysql -- "$MDB/bin/mariadb-admin" --no-defaults --protocol=SOCKET \
  --socket="$XROOT/run/main/server.sock" --user=mysql shutdown
timeout 60 sh -c 'while [ -e "$1" ]; do sleep 0.02; done' _ "$XROOT/run/main/server.sock"
t1=$(date +%s%N)
sudo cp -a --reflink=always "$XROOT/mnt/main" "$XROOT/mnt/branches/b$r"; t2=$(date +%s%N)
mk_cnf "b$r" "$XROOT/mnt/branches/b$r" "$XROOT/run/b$r"
python3 bench/branching/poll_ready.py "$XROOT/run/b$r/server.sock" "$RUN/ready-x$r.csv" --once --timeout 180 & POLL=$!
date +%s%N > "$RUN/start-x$r.ns"
sudo -b "$MDB/bin/mariadbd" --defaults-file="$XROOT/run/b$r/server.cnf" --user=mysql
wait $POLL; t3=$(date +%s%N)
sudo -u mysql -- "$MDB/bin/mariadb" --no-defaults --protocol=SOCKET --socket="$XROOT/run/b$r/server.sock" \
  --user=mysql --batch --raw --skip-column-names -e 'SELECT 1' >/dev/null
kill $WATCH; wait $WATCH 2>/dev/null || true
# shutdown=(t1-t0)/1e6, copy=(t2-t1)/1e6, ready=(t3-t2)/1e6 — писать в timings.csv
```

`sudo -b` нужен, чтобы `mariadbd` не умер вместе с shell и не получал SIGHUP; останавливать его
всегда через `mariadb-admin … shutdown` (§5.11), а не `kill`. `timeout` вокруг ожидания сокета —
чтобы скрипт не завис, если сокет не удалился.

Здесь разложение точное, потому что каждый шаг делает наш скрипт. Именно эти числа
показывают, что «простой» — это в основном shutdown и старт, а не копия.

**Простой под нагрузкой** (реалистичный offline): тот же сценарий, но в это время на `main`
идёт sysbench (§5.9). Источник останавливается с грязными страницами → shutdown дольше.
В отчёт — отдельной строкой `offline-under-load`.

### 5.8 Батарея C — M3, прирост места

Схема: контрольная ветка без записей и ветка с 1 ГиБ записей; разница минус контроль = цена записей.

```bash
# 1) обе ветки создаём заранее и сразу чисто останавливаем: их фиксированная цена
#    (redo, undo, метаданные) войдёт в used_ctl и не смешается с записями
used_before=$(sudo btrfs filesystem usage -b "$LAB/fs" | awk '/Used:/ {print $2}')
sudo "$BIN" --root "$LAB" branch create bg0 --from main
sudo "$BIN" --root "$LAB" branch create bg1 --from main
sudo "$BIN" --root "$LAB" stop bg0
sudo "$BIN" --root "$LAB" stop bg1
sudo btrfs filesystem sync "$LAB/fs"
used_ctl=$(sudo btrfs filesystem usage -b "$LAB/fs" | awk '/Used:/ {print $2}')

# 2) пишем 1 ГиБ в bg1 и снова чисто останавливаем
sudo "$BIN" --root "$LAB" start bg1
SQLB() { sudo -u mysql -- "$MDB/bin/mariadb" --no-defaults --protocol=SOCKET \
          --socket="$LAB/run/bg1/server.sock" --user=mysql --batch --raw --skip-column-names -e "$1"; }
for a in 0 65536 131072 196608; do
  b=$((a + 65535))
  SQLB "UPDATE bench.fill4k SET payload = CONCAT(LEFT(payload,4095), CHAR(65 + (id % 26))) WHERE id BETWEEN $a AND $b"
done
sudo "$BIN" --root "$LAB" stop bg1
sudo btrfs filesystem sync "$LAB/fs"
used_after=$(sudo btrfs filesystem usage -b "$LAB/fs" | awk '/Used:/ {print $2}')
sudo btrfs filesystem du -s "$LAB/fs/instances/bg1" | tee "$RUN/du-bg1.txt"
```

Формулы для отчёта:

* `delta_ctl = used_ctl − used_before` — фиксированная цена «появления ветки» (redo, undo, метаданные);
* `delta_grow = used_after − used_ctl` — цена 1 ГиБ записей;
* `amp = delta_grow / 1 ГиБ` — амплификация;
* `Innodb_pages_written` до/после — проверка, что записали именно ~1 ГиБ страниц (иначе запись не доехала).

Почему `UPDATE` такой странный: `LEFT(payload,4095) + один символ` даёт ровно 4096 байт и меняет
одну строку, но InnoDB всё равно переписывает всю страницу 16 КиБ — то есть 262 144 строки
по 4 КиБ = 65 536 страниц = ровно 1 ГиБ грязных страниц. Дешевле по CPU, чем генерировать
4 КиБ случайных данных на каждую строку.

`stop` перед измерением обязателен: InnoDB сбрасывает грязные страницы при clean shutdown,
иначе часть данных останется в буферном пуле и место «не прибавится».

XFS: то же самое, но вместо `branchctl` — `cp` и ручной старт, вместо `btrfs filesystem usage` — `df -B1`,
и дополнительно `du -s` vs `du -s --apparent-size` (показать, что `du` врёт из-за shared-блоков):

```bash
df -B1 "$XROOT/mnt" | awk 'NR==2 {print $3" "$4}'
du -s "$XROOT/mnt/branches/bg1" "$XROOT/mnt/main"
du -s --apparent-size "$XROOT/mnt/branches/bg1"
sudo filefrag -v "$XROOT/mnt/branches/bg1/bench/fill4k.ibd" | head -20   # проверить флаг shared
```

Повторов — 3 (дорого), медиана; контроль меряется один раз на размер и переиспользуется.

### 5.9 Батарея D — M4, деградация под записью

Нагрузка: sysbench 1.0.20 `oltp_read_write`, 4 потока, фиксированный `--rate` (200–300), 180 с,
`--report-interval=1`. Низкий rate нужен, чтобы машина не была в насыщении: иначе снапшот утонет
в очереди и эффект не отделить от общей перегрузки.

```bash
sudo -u mysql -- sysbench oltp_read_write --db-driver=mysql \
  --mysql-socket="$LAB/run/main/server.sock" --mysql-user=mysql --mysql-db=bench \
  --tables=8 --table-size=$TARGET_ROWS --threads=4 --rate=250 --time=180 \
  --report-interval=1 --percentile=99 run > "$RUN/sysbench.txt" 2>&1 &
SB=$!
sleep 60                                            # baseline
date +%s%N > "$RUN/trigger.ns"
sudo btrfs subvolume snapshot -r "$LAB/fs/instances/main" "$LAB/fs/bench/d$r"
sudo btrfs filesystem sync "$LAB/fs/bench"
wait $SB
```

Анализ:

* окна: baseline — 10–55 с, снапшот — `trigger..trigger+15 с`, восстановление — 150–180 с;
* метрики: TPS (по интервалам), p95/p99 интервала, максимальная пауза (видна по p99 и по `errors`),
  отношение `p95_snap / p95_base`;
* дополнительные счётчики: `Innodb_pages_written`, `Innodb_buffer_pool_pages_flushed`,
  `iostat` `%util`/`await` в окне — они объясняют, куда ушло время;
* отдельно — контрольный прогон без триггера: сколько «шума» даёт сам sysbench;
* повторов — 3, медиана по окнам; `rate` и `threads` не меняются между ФС.

Для XFS триггер — `cp -a --reflink=always` под нагрузкой. Копия при этом **невалидна**
(файлы менялись во время копии); нас интересует только влияние на sysbench, в отчёт это идёт
строкой `under-load`, а не как ветка.

### 5.10 Батарея E — BACKUP STAGE (необязательно, вне пяти метрик)

Нужна только если Роман захочет показать «а что было бы в online». Важно: это **не** ветка
через `branchctl` (он откажет по версии) и **не** то же самое, что online-режим: меряем только
окно блокировки коммитов на 13.2.1. В основной отчёт не входит; в статью — только как оговорка
или отдельная врезка.

```sql
-- одно постоянное соединение, таймауты как у клиента branchctl
SET SESSION lock_wait_timeout=3, max_statement_time=5, wait_timeout=15;
BACKUP STAGE START;
BACKUP STAGE BLOCK_COMMIT;      -- с этого момента новые коммиты ждут
-- здесь снаружи делается btrfs snapshot + sync, время пишется
BACKUP STAGE END;
```

Что фиксировать: время до подтверждения `START` (flush + ожидание DDL), время до подтверждения
`BLOCK_COMMIT`, длительность снапшота, время до `END` и главное — паузы коммитов на втором
соединении (p95/max, сколько транзакций не смогли закоммититься).

Риски и правила:

* коммиты блокируются на всё окно; если наша сессия зависнет — блокировка до `wait_timeout`/kill;
* `BACKUP STAGE START` может ждать активный DDL — на стенде без DDL это мгновенно;
* команды есть в документации MariaDB, а `branchctl` разрешает online только на 13.2.2 — мы собрали её
  из ветки `13.2` (§11.19); это сборка разработки, не релиз;
* результат никогда не публикуется как «online-ветка MariaDB».

### 5.11 Уборка и учёт места

Между размерами образы удаляются **полностью** (иначе следующий размер не влезет).
Между прогонами внутри размера чистим то, что можно: XFS-копии веток — `rm -rf` после снятия
метрик; Btrfs-ветки удалить нельзя (`branchctl` не умеет, а правка `state.json` запрещена),
поэтому их копится ровно столько, сколько имён предусмотрено блоком (`b1..b5`, `bg0`, `bg1`).

```bash
# Btrfs: остановить всё, размонтировать, снять образ
for n in bg0 bg1 b1 b2 b3 b4 b5 main; do sudo "$BIN" --root "$LAB" stop "$n" 2>/dev/null || true; done
sudo "$BIN" --root "$LAB" unmount
sudo losetup -a | grep "$LAB" && echo 'ОСТАЛСЯ LOOP' || true
sudo rm -rf "${BR:?}/${S:?}g/btrfs"

# XFS: остановить инстансы, размонтировать, снять образ
for d in "$XROOT"/run/*/server.sock; do
  sudo -u mysql -- "$MDB/bin/mariadb-admin" --no-defaults --protocol=SOCKET --socket="$d" --user=mysql shutdown || true
done
LOOP=$(findmnt -no SOURCE "$XROOT/mnt")          # не полагаемся на переменную из другого shell
sudo umount "$XROOT/mnt" && sudo losetup -d "$LOOP" && sudo rm -f "${IMG:?}"
```

Проверка после уборки (обязательна, иначе следующий шаг упадёт на занятом loop/месте):

```bash
findmnt | grep -c branchbench || true      # 0
losetup -a | grep -c branchbench || true   # 0
df -h "$BR"
```

Учёт места по фазам (для журнала серии):

| Фаза | Что занимает | Ожидаемо при S=20 |
|---|---|---|
| Btrfs: фикстура | образ | ~21 ГиБ |
| Btrfs: ветки b1..b5 | shared extents + redo/undo каждой | +0,5–2 ГиБ |
| Перенос в XFS | второй образ | пик ~44 ГиБ |
| XFS: копии веток | shared + расхождение | +0,5–2 ГиБ |
| M3 | 1 ГиБ записей в ветке | +1–1,3 ГиБ |
| Артефакты | логи iostat/vmstat/sysbench | десятки МиБ |

### 5.12 Шумовые коллекторы (запускаются на каждый прогон)

```bash
start_noise() { # $1 = каталог прогона
  local d=$1; mkdir -p "$d"; : > "$d/pids"
  iostat -xdm 1 -t > "$d/iostat.txt" 2>&1 & echo $! >> "$d/pids"
  vmstat 1 > "$d/vmstat.txt" 2>&1 & echo $! >> "$d/pids"
  mpstat -P ALL 1 > "$d/mpstat.txt" 2>&1 & echo $! >> "$d/pids"
  pidstat -dru -h -C mariadbd 1 > "$d/pidstat.txt" 2>&1 & echo $! >> "$d/pids"
}

stop_noise() { local d=$1; while read -r p; do kill "$p" 2>/dev/null || true; done < "$d/pids"; wait 2>/dev/null || true; }

noise_fingerprint() { # $1 = файл
  { date -Is; cat /proc/loadavg;
    cat /proc/pressure/cpu /proc/pressure/io /proc/pressure/memory 2>/dev/null || echo 'PSI: нет';
    free -m | head -2; df -hB1 "$BR";
    docker ps --format '{{.Names}}' 2>/dev/null | sort | tr '\n' ' '; echo;
    nvidia-smi --query-gpu=utilization.gpu,memory.used --format=csv,noheader 2>/dev/null || true;
  } > "$1"
}
```

Перед каждым таймируемым запуском — «тихое окно»: дождаться, чтобы `iostat` `%util` был < 5 %
три секунды подряд и PSI `io some avg10` < 1 %. Это дешевле и честнее, чем потом выкидывать прогоны.

В серии 15.12 тихие окна не выделяли (Приложение F) — правило не применялось, шум в оговорках §11.15–11.16.

### 5.13 Необязательные варианты (если останется время)

| Вариант | Что сделать | Что показывает |
|---|---|---|
| «Много мелких таблиц» | 5 000 таблиц × 100 строк, суммарно ~1 ГБ; снять M1 на обеих ФС — **сделано 15.12, §11.12** | XFS-копия деградирует по числу файлов, Btrfs — почти нет; это ответ на вопрос из BLOG_POST |
| Холодный кэш | `sync; echo 3 > /proc/sys/vm/drop_caches` перед прогоном (только с согласия владельца) | насколько M2 зависит от кэша; без согласия — не делать |
| Ветка от ветки | `branch create b6 --from b1` | что цепочка не ломается (функциональная проверка) |
| 100 ГБ | другой диск / AWS — **сделано 15.12 на SSD, §11.8–11.9** | масштабирование M1/M2/M5 |
## 6. Шум homelab и как его учитывать
### 6.1 Источники шума

| Источник | Как проявляется | Что делаем |
|---|---|---|
| Соседние контейнеры стенда `cdc-bench-*` и чужие контейнеры | скачки CPU и I/O, `%util` 100 % в чужом окне | фиксируем `docker ps` в отпечатке; на время блока не гоняем CDC-замеры |
| LLM-брокер на GPU (см. `~/.dsh/AGENTS.md`) | пакетные задания занимают GPU и диск | на время блока не запускать GPU-задачи; проверять `nvidia-smi` |
| Общий диск (docker-тома + наши образы) | выбросы `await`/`%util`, «плавающий» `sync` | образы и артефакты — на одном заранее выбранном FS; `iostat` в каждом прогоне |
| Кэш страниц Linux | второй прогон быстрее первого | прогрев отбрасываем; `Cached`/`Dirty` пишем; холодный кэш — отдельный вариант (§5.13) |
| `vm.dirty_*` | время `btrfs filesystem sync` зависит от порогов сброса | значения записываем один раз и не меняем; меняются — серия недействительна |
| Дрейф фикстуры | `main` растёт от прогонов M4 | M4 — последняя батарея (§5.0); размер до/после пишем |
| Часы | скачок NTP ломает `date`-разницы | тайминги — по `CLOCK_MONOTONIC` (`time.monotonic_ns`), стенные — только для отчёта |

Отдельно фиксируем `steal time` (`vmstat`, колонка `st`): на виртуалке это чужой гипервизор,
и если `st` > 2 %, блок помечается шумным.

### 6.2 Калибровка: 10 прогонов одного и того же

Перед первой содержательной батареей (и в начале каждого нового блока, если блок идёт в другое время суток):

* 10 прогонов **одной и той же** операции — `btrfs subvolume snapshot -r` + `sync` на размере 1 ГБ;
* считаем `med`, `IQR = q75 − q25`, `CV = σ/μ`;
* разрешение: `2 × IQR / med`. ≤ 10 % — можно искать эффекты от 10 %; 15–25 % — только от 20–25 %;
  > 30 % — в этот день стенд годится только для «работает / не работает»;
* результат калибровки — обязательная строка в отчёте (§7.3, таблица F).

Калибровать надо именно ту операцию, которой принимается решение, а не «вообще шум»:
у снапшота и у sysbench разные распределения.

### 6.3 Сколько повторов и что считать медианой

| Метрика | Повторов | Почему | Что в таблицу |
|---|---:|---|---|
| M1 (снапшот, обе ФС) | **5** | дёшево, разброс маленький | медиана, min..max, CV |
| M2 (готовность) | **5** | дёшево, но разброс от кэша | медиана, min..max |
| M5 (простой) | **5** | идёт вместе с M2 | медиана, min..max, разложение |
| M3 (место) | **3** | дорого (записи + stop + sync) | медиана, min..max |
| M4 (деградация) | **3** | 3 минуты sysbench на прогон | медиана p95/TPS по окнам |

Правила:

* **Первый прогон блока — прогревочный, в медиану не идёт** и это фиксируется в паспорте:
  то есть на блок из 5 учитываемых — 6 запусков, на блок из 3 — 4 запуска;
* медиана — по повторам одной конфигурации; для сравнения ФС на 1 ГБ — медиана **парных разностей**
  (а не разность медиан): `Δ_i = XFS_i − Btrfs_i`, затем `med(Δ)`, `IQR(Δ)`, число знаков;
* порядок внутри пары чередуется: `B X | X B | B X | X B | B X` — чтобы дрейф не приписывался одной стороне;
* на 10/20 ГБ парный дизайн возможен только если место позволяет держать оба образа (§2.2);
  иначе — последовательные блоки, и тогда сравнение ФС опирается на калибровку и на то,
  что разница заведомо больше шума;
* эффект считается установленным, если `|med(Δ)| ≥ T`, где `T = max(10 % × med(Btrfs), 2 × IQR_cal)`,
  и минимум 4 из 5 разностей одного знака (адаптация правил [bench.md](bench.md) §2.3).

### 6.4 Правила дисквалификации

1. `load1` на одной стороне пары больше, чем на другой, в 2 раза и выше — пара перегоняется.
2. `st` > 2 % или PSI `io some avg10` > 10 % в окне — прогон помечается шумным.
3. `COUNT(*)`/`SUM(k)` Btrfs и XFS не совпали — блок недействителен (§5.4).
4. Размер датадира ушёл от цели больше чем на 5 % — размер пересобирается, числа не смешиваются.
5. Монотонный тренд метрики по номеру прогона (виден глазами на 5 точках) — блок недействителен.
6. `branchctl` вернул не-`ready` фазу, `snapshots.*.phase != ready`, или в `server.err` есть
   `Shutdown complete` не после нашего `stop` — прогон недействителен, разбираемся.
7. `btrfs filesystem usage` показывает `Device unallocated` < 10 % образа — риск ENOSPC,
   место чистим, прогон перегоняем (иначе получим не метрику, а отказ).

### 6.5 Тёплый кэш как ограничение, а не как настройка

`drop_caches` на homelab — общесистемная операция: она выбьет кэш и у docker-стенда, и у чужих
сервисов. По умолчанию **не делаем**. Следствие:

* на 20 ГБ при 62 ГБ RAM часть датадира уже в кэше, поэтому M2 может выглядеть лучше, чем
  на холодной машине;
* M1 от кэша почти не зависит (метаданные), M3 — не зависит, M4 — зависит через writeback.

В отчёте это формулируется так: «числа получены на тёплом кэше страниц; холодный старт не измерялся».
Если владелец разрешит — делаем один дополнительный блок с `sync; echo 3 > /proc/sys/vm/drop_caches`
и показываем разницу отдельной строкой.

## 7. Артефакты и таблица результатов

### 7.1 Раскладка каталогов

Раскладка — как у существующего харнесса `bench/branching` (см. Приложение B); мы её не меняем,
чтобы план и код говорили на одном языке.

```text
local/artifacts/branching/<label>/          # label = br-<fs>-<size>g, в git не попадает
  metrics.csv                              # long-format: timestamp,label,run,phase,metric,value,unit,fs,size_gib,note
  meta.env / meta.json                     # паспорт прогона (§7.2)
  run.log                                  # каждая команда и предупреждение
  run-1/ run-2/ …                          # по каталогу на репетицию:
    branchctl-*.json, snapshot.json, sysbench-*.txt, ready-*.csv, outage-*.csv
  summary.md summary.csv summary.json      # сводка (summarize.py)
```

Образы и лаборатория лежат **не здесь**, а в bench-root харнесса
(`MDB_DEFAULT_ROOT`, по умолчанию `/var/tmp/mdb-branch-bench`); в плане это `$BR`, на homelab его
надо переопределить на большой FS: `--root /srv/branchbench` или `export MDB_DEFAULT_ROOT=…`.
`local/artifacts/` уже в `.gitignore`, `*.log`/`*.cnf` тоже — сырьё в репозиторий не попадёт.

### 7.2 Паспорт прогона (обязательные поля)

К полям паспорта [bench.md](bench.md) §1.6 добавляются:

```text
label            branching-YYYY-MM-DD
ветка/коммит     cdc-bench-infra @ <sha>; mdb-branching @ c0eb83a8
ФС и размер      btrfs|xfs, S=1|10|20|100 ГБ, фактический du датадира
образ            размер образа, mkfs-опции, mount-опции, UUID
cnf              pool=64M, log=32M, skip-networking, skip-log-bin
фикстура         8×sbtestN по <rows>, fill4k=262144×4 КиБ, COUNT/SUM, seed
режим            offline | snapshot-only | under-load (в каждой строке!)
повторы          n=5|3, порядок, какой прогон прогрев и выброшен
шум              load1 до/после, PSI, st, iostat util/await, docker ps, nvidia-smi
результат        медиана [min..max], IQR или CV
сырые данные     путь к каталогу прогона
```

### 7.3 Таблицы результатов

**Таблица A. Основные метрики** (одна строка = ФС × размер × метрика × режим):

| ФС | S факт, ГиБ | Метрика | Режим | n | Медиана | min | max | CV, % | Шум (load1 / PSI io) | Комментарий |
|---|---:|---|---|---:|---:|---:|---:|---:|---|---|

**Таблица B. Парное сравнение на 1 ГБ** (медиана разностей):

| Метрика | med Btrfs | med XFS | med(Δ) | IQR(Δ) | Знаков | T = max(10 %, 2×IQR_cal) | Вердикт |
|---|---:|---:|---:|---:|---|---:|---|

**Таблица C. Прирост места** (M3):

| ФС | S, ГиБ | `delta_ctl`, МиБ | `delta_grow`, МиБ | Амплификация × | `Innodb_pages_written`, МиБ | Комментарий |
|---|---:|---:|---:|---:|---:|---|

**Таблица D. Деградация** (M4):

| ФС | Окно | TPS | p95, мс | p99, мс | p95 snap / p95 base | Ошибки | Комментарий |
|---|---|---:|---:|---:|---:|---:|---|

**Таблица E. Простой** (M5):

| ФС | Режим | Клиентский простой, мс | `branchctl` (stderr), мс | shutdown | snapshot | start→ready | Остаток |
|---|---|---:|---:|---:|---:|---:|---:|

**Таблица F. Калибровка** (обязательна в каждом блоке):

| Блок | Операция | n | med, мс | IQR, мс | 2×IQR/med, % | Разрешение |
|---|---|---:|---:|---:|---:|---|

Таблицы A–F — шаблоны: строки в них генерирует `summarize.py` из `runs.csv`, руками их не набирают. Результаты первых прогонов — §11.

Правила заполнения:

* режим (`offline`/`snapshot-only`/`under-load`) — в каждой строке, без него строка не читается;
* если калибровки для блока нет, таблица результатов этого блока недействительна;
* `branchctl`-число и клиентский простой — рядом: расхождение больше 10 % означает,
  что мы неверно поняли, что именно мерили.

### 7.4 Что пойдёт в `BLOG_POST.md`

> Хроника 14.12: ниже — план, каким он был до серии. Факт на 15.12: объёмы — 3,63–47 ГиБ данных и образы 10/20/100 ГиБ (§11.8–11.16); 100 ГиБ измерено; online — нет.

Сейчас в BLOG_POST написано: «measurements on populated 20 GB and 100 GB databases are planned».
После серии туда добавляется:

1. **Метод** — один абзац: 13.2.1 RC, offline-ветвление, Btrfs против XFS, размеры 1/10/20 ГБ,
   `n=5`, медианы, та же фикстура; online измерен отдельно на 13.2.2 из ветки `13.2` (§11.19).
2. **Таблица 1** — M1/M2/M5 по ФС и размерам (медиана и размах).
3. **Таблица 2** — M3: сколько диска стоит 1 ГиБ записей в ветке.
4. **Рисунок 1** — M1 и M2 от размера (лог-шкала): видно, что M1 не растёт, а M2 растёт слабо.
5. **Врезка «почему XFS ≠ Btrfs»** — атомарность, offline-ограничение, стоимость по файлам;
   одна фраза, что «XFS-цифры не про online».
6. **Раздел «Чего не измерили»** — 100 ГБ (нет диска), online на релизной версии (13.2.2 — сборка ветки, не релиз),
   холодный кэш, несколько веток одновременно.
7. **Оговорка к старому числу** — «150 ms lock-holding window» из прошлой демонстрации:
   это 2 ГиБ образ и почти пустая база; на 20 ГБ мы это не воспроизводили и не можем на 13.2.1.

Чего в BLOG_POST не будет: сравнения «Btrfs быстрее XFS» без указания режима; любых online-чисел;
чисел для 100 ГБ; выводов про продакшн-диски (loop на ext4 — не NVMe и не gp3).

### 7.5 Что пойдёт в репозиторий

| Файл | Что внутри |
|---|---|
| `branching.md` | план и первые результаты (§11) |
| §11 этого файла | числа серии, паспорт, шумовая секция, выводы (по шаблону §7.2–7.3) |
| `bench/branching/` | харнесс обновлён 15.12: `run_xfs_branch.sh`, `run_lvm_thin_branch.sh`, `--datadir-src`, `--baseline-warmup`, `build_scaled_fixture.sh` (README §11) |
| `README.md` | строка в таблице `docs/` |

## 8. Чек-лист предусловий

### 8.1 Место

* [ ] `df -hB1 /srv` — свободно ≥ пик + 5 ГБ для выбранного размера (§2.2);
* [ ] `vgs`/`lvs -o +data_percent` — понятно, есть ли куда расширяться (для 100 ГБ);
* [ ] `docker system df` — сколько занимают тома и образы стенда;
* [ ] выбран каталог `$BR` на **одном** FS (не на разных), иначе `%util` будет разный;
* [ ] в `$BR` нет остатков прошлых серий (`mount | grep branchbench`, `losetup -a`).

### 8.2 Права

* [ ] `sudo -n true` (без пароля) — иначе автоматизация невозможна;
* [ ] `branchctl` запускается только от root (`main.rs:454`); SQL — от OS-пользователя `mysql`;
* [ ] `id mysql` есть, uid ≠ 0, домашний каталог не нужен;
* [ ] `sudo -u mysql -- mariadb …` проходит (проверить на живом инстансе).

### 8.3 Пакеты и версии

* [ ] `btrfs-progs` (`btrfs`, `mkfs.btrfs`);
* [ ] `xfsprogs` (`mkfs.xfs`, `xfs_info`);
* [ ] `util-linux` (`losetup`, `mount`, `findmnt`, `blkid`);
* [ ] `sysstat` (`iostat`, `mpstat`, `pidstat`), `procps` (`vmstat`, `free`), `jq`;
* [ ] `sysbench` 1.0.20 (или контейнер `cdc-bench/client:local`);
* [ ] Python 3 (поллер, `ms`, `summarize.py`);
* [ ] всё это записано в паспорт серии (`dpkg -l` по этим пакетам).

### 8.4 Сборка и бинари

* [ ] `rustc`/`cargo` ≥ 1.89, `cc` (gcc) для линковки;
* [ ] `cargo build --release --locked` → `target/release/branchctl`;
* [ ] `cargo test --locked` зелёный (без root-тестов);
* [ ] тарбол MariaDB 13.2.1 распакован в `/opt/mariadb-13.2.1`, `ldd` без `not found`;
* [ ] `mariadbd --version` = `mariadb --version` = 13.2.1;
* [ ] бинари root-owned, `chmod go-w`;
* [ ] `branchctl init` с `--server/--install-db/--client` на эти пути проходит (пилот).

### 8.5 Стенд и соседи

* [ ] известно, что запущено на homelab: `docker ps`, `nvidia-smi`, `cat /proc/loadavg`;
* [ ] на время блока не запускаются CDC-замеры, сборки и GPU-задачи;
* [ ] время серии согласовано (лучше — ночь/выходные, когда машина тише);
* [ ] `timedatectl` — синхронизация времени включена.

### 8.6 Границы: что не трогаем

* [ ] не меняем `vm.dirty_*`, `drop_caches` не делаем без согласия;
* [ ] не трогаем docker-тома стенда (`local/down.sh --volumes` НЕ запускаем);
* [ ] не форматируем ничего, кроме наших образов в `$BR`;
* [ ] не оставляем за собой loop-устройства и монтирования;
* [ ] чужие GPU-задачи не отменяем;
* [ ] пакеты не ставим без согласия владельца.

## 9. Риски и что делать

| Риск | Признак | Действие |
|---|---|---|
| Нет места на образ | `fallocate`/`init` падает с ENOSPC | освободить, взять размер меньше, заново пройти gate |
| Посыпался `sync` и число нестабильно | CV > 30 % в калибровке | уменьшить размер, повторить блок в другое время, писать как «не решено» |
| `branchctl` отказывает в старте ветки | `phase != ready`, `server.err` | смотреть `server.err`, чаще всего порт/сокет/плагин; не «лечить» правкой state.json |
| Ветки накопились и съели место | `btrfs filesystem usage` растёт | снести образ целиком между размерами (§5.11) |
| Перепутали режим | в таблице есть строки без режима | перегонять блок: строка без режима недействительна |
| Обнаружили, что 100 ГБ не влезает уже после начала | `df` не проходит gate | 100 ГБ уходит в «план на AWS», статья не блокируется |
| `mariadbd` не стартует на XFS-копии | «unknown variable»/«cannot open» в `server.err` | сравнить `server.cnf` с `$LAB/run/main/server.cnf`; проверить владельца файлов |
| Разные данные на Btrfs и XFS | `fixture-check.txt` расходится | блок недействителен, переносить заново (§5.4) |

## 10. Порядок фаз и бюджет

| Фаза | Что | Время | Выход |
|---|---|---:|---|
| 0 | gate + сборка + тарбол + пилот на S=1 (Btrfs и XFS, по одному прогону) | 1,5–2 ч | что всё запускается, команды сходятся |
| 1 | калибровка 10 прогонов (S=1, снапшот) | 0,5 ч | таблица F, разрешение стенда |
| 2 | S=1: 5 пар Btrfs/XFS (M1, M2, M5) + M3 (3) + M4 (3) | 2–2,5 ч | таблица B целиком |
| 3 | S=10: блок Btrfs и блок XFS последовательно | 2–2,5 ч | строки 10 ГБ в таблицах A/C/D/E |
| 4 | S=20: так же (парный режим — только если `df` позволяет) | 2–3 ч | главные числа для статьи |
| 5 | опции: 5 000 мелких таблиц, BACKUP STAGE (если решено) | 1–1,5 ч | врезки в статью |
| 6 | сводка, `summary.md`, §11 этого файла, правка BLOG_POST | 2–3 ч | отчёт и статья |

Итого ~9–12 ч машинного времени и 2–3 ч на текст; лучше разбить на 2–3 дня,
начиная каждый блок с калибровки (машина меняется от часа к часу).

100 ГБ в этот бюджет **не входит** — это отдельная фаза после решения по диску (§2.2). Сделано 15.12: §11.8–11.9.

## 11. Результаты локальных прогонов

> Замер на homelab, 14.12.2026 (разделы §11.1–11.7): прямой Btrfs-путь без `branchctl`. 15.12 `branchctl` собран и прогнан offline на 13.2.1 (§11.9); MariaDB ровно 13.2.2 нужна только для `--online` (собрана из ветки `13.2`, §11.19).

### 11.1 Что измеряли

- образ Btrfs 3 ГиБ, `compress=zstd`, loop-файл;
- копия datadir реплики (1,24 ГиБ, 223 файла) в образ;
- writable-снапшот `btrfs subvolume snapshot`, затем второй `mariadbd` на снапшоте;
- вставка 20 000 строк, затем sysbench `oltp_write_only` 10 с по сокету;
- параллельно опрос живого инстанса (`SELECT 1`), чтобы увидеть просадку.

Это **не** `branchctl`-сценарий: нет read-only снапшота, `reflink`-клона и `branch create`, поэтому числа не сравниваются с `branch_cmd_ms`. Смысл — стоимость CoW-снапшота и старта второй базы на этом хосте.

### 11.2 Числа (3 прогона)

| Метрика | Медиана | min | max |
|---|---:|---:|---:|
| CoW-снапшот | **17 мс** | 16 | 18 |
| Сброс на диск после снапшота | 10 мс | 10 | 10 |
| Старт второй базы до коннекта | **1050 мс** | 655 | 1358 |
| Старт до первого `SELECT 1` | 1082 мс | 687 | 1680 |
| Прирост места после 20k строк | 16,5 МиБ | 16,5 | 16,5 |
| Прирост места после sysbench 10 с | 15,5 МиБ | 12,1 | 16,5 |
| TPS на ветке | 790 | 449 | 891 |
| Просадка p50 живого инстанса | 1,00× | 1,000 | 1,786 |
| Снапшот на 1 ГиБ данных | **14,0 мс/ГиБ** | 13,2 | 14,9 |

Отдельно: копия datadir заняла 933 мс, простой реплики на копирование — 2,43 с (это подготовка, а не ветвление).

### 11.3 Что это значит

1. **Снапшот действительно почти бесплатный** — 17 мс на 1,24 ГиБ, то есть ~14 мс на ГиБ. Роман просил именно это число для блогпоста.
2. **Дорого не ветвление, а старт второй базы** — около 1 секунды с разбросом до 1,4 с. Значит «поднять копию за секунды» — верно, но это секунды, а не миллисекунды.
3. **CoW экономит место:** 20 тысяч вставок дали +16,5 МиБ, sysbench-нагрузка — ещё +15,5 МиБ, а не полную копию 1,24 ГиБ.
4. **Живой инстанс не просел** (медиана 1,00×), но один прогон дал 1,79× — то есть при неудачном совпадении деградация возможна, и это надо мерить сериями, а не одним прогоном.

### 11.4 Ограничения

### 11.4 Ограничения первого блока (14.12; актуальное состояние — §11.8–11.16)

- Медиана по трём прогонам, машина шумная; TPS ветки разъехался в 2 раза (449–891).
- Тогда не было XFS-плеча и `branchctl` — теперь есть: `run_xfs_branch.sh` (§11.7–11.8), `branchctl` offline (§11.9). `--online` измерен 15.12 на 13.2.2 из ветки `13.2` (§11.19).
- Объём данных прогонялся: 3,63 / 12,0 / 23,7 / 47,0 ГиБ (§11.8, §11.11, §11.13, §11.15) и 5000 мелких таблиц (§11.12); полной сетки 1/10/20/100 ГиБ по объёму данных нет.

### 11.5 Как повторить

```bash
sudo bash bench/branching/run_raw_branch.sh --size-gib 3 --runs 3 --label raw-3g-r3
# артефакты: bench/branching/artifacts/raw-3g-r3/{metrics.csv,summary.md}
```

Серия 15.12 (SSD): `run_raw_branch.sh --root /mnt/branch-ssd/raw --size-gib 100 ...` и
`run_xfs_branch.sh --root /mnt/branch-ssd/xfs --size-gib 100 ...` (§11.8); `run_branch_bench.sh --fs btrfs --size 10 --runs 3` (§11.9);
`run_lvm_thin_branch.sh --size-gib 10 --runs 3` (§11.10); `--datadir-src /mnt/branch-ssd/fix/datadir` (§11.11–11.15).

### 11.6 Результаты на образе 10 ГиБ

Тот же сценарий на образе 10 ГиБ, 2 прогона:

| Метрика | Медиана | min | max |
|---|---:|---:|---:|
| CoW-снапшот | **17 мс** | 15 | 19 |
| Сброс на диск | 10 мс | 10 | 10 |
| Старт второй базы до `SELECT 1` | 651 мс | 554 | 747 |
| Прирост места после 20k строк | 16,5 МиБ | 16,5 | 16,5 |
| TPS на ветке | 808 | 711 | 905 |
| Просадка живого инстанса | 1,00× | 1,00 | 1,00 |

Снапшот остался теми же 17 мс, хотя образ вырос с 3 до 10 ГиБ: Btrfs снапшотит **данные**, а не размер образа. Это важный аргумент для статьи — «поднять копию за секунды» зависит от объёма данных, а не от размера диска.

Артефакты: `bench/branching/artifacts/raw-10g/`.

### 11.7 XFS: reflink-копия вместо снапшота (первый живой прогон)

Образ XFS 4 ГиБ, датадир реплики 3,0 ГиБ (230 файлов), один прогон. Копия через `cp -a --reflink=always`, CoW доказан `filefrag` (первый экстент копии на том же физическом блоке), место считалось по `statvfs` — `du` для reflink бесполезен, обе стороны показывают полный размер.

| Метрика | Значение |
|---|---:|
| `cp -a --reflink=always` | **37 мс** |
| Сброс на диск после копии | 39 мс |
| Место, которое добавила копия | **0,1 МиБ** |
| Файлов скопировано | 230 |
| Общие экстенты (filefrag) | подтверждены |
| Копия на ГиБ данных | 12,4 мс/ГиБ |
| Файлов в секунду | 6 216 |
| Старт второй базы до `SELECT 1` | 407 мс |

**Главное отличие от Btrfs:** там снапшот — O(1), 17 мс независимо от числа файлов (проверено на 3 и 10 ГиБ). Здесь копия — **O(файлы)**: 37 мс на 230 файлов ≈ 160 мкс на файл. Датадир MariaDB на миллион строк — это сотни файлов; на десятках тысяч файлов XFS-копия станет секундами, и это ровно тот аргумент, который нужен в статье.

Оговорки, которые надо держать в голове: копия пофайловая и **неатомарная** (снимать только offline), сравнивать её с Btrfs-снапшотом «в лоб» нельзя, а старты второй базы в двух сценариях отличаются путём запуска (в XFS — тот же образ без entrypoint-обвязки), поэтому 407 мс против 1082 мс — это разные способы старта, а не свойство ФС.

#### 11.7.1 Как повторить

```bash
sudo bash bench/branching/run_xfs_branch.sh --size-gib 4 --runs 3 --label xfs-4g
```

Требует `mkfs.xfs >= 5.1` (reflink по умолчанию), GNU `cp` с `--reflink`, `filefrag`. Артефакты: `bench/branching/artifacts/xfs-4g/`.

### 11.8 Выделенный SSD: серия 10 / 20 / 100 ГиБ (15.12)

15.12 владелец добавил отдельный SSD; на нём и прогнана серия, которой раньше
не хватало места.

**Железо и подготовка.** Samsung SSD 840 EVO 250GB (SATA, `S1DBNSAF427912K`),
232.9 ГиБ. Старые RAID-метаданные (`md124`–`md127` от прежней системы) сняты,
GPT, один раздел `/dev/sda1` → `mkfs.ext4 -m 0 -L branch-ssd`, смонтирован в
`/mnt/branch-ssd` (`noatime,nodiratime`, запись в `/etc/fstab` по UUID). На нём
два корня: `/mnt/branch-ssd/raw` (Btrfs-плечо) и `/mnt/branch-ssd/xfs` (XFS-плечо) —
loop-образ нужной ФС создаётся на SSD, как раньше на LVM.

Фикстура — копия датадира `cdc-bench-replica`: 3 899 856 977 байт, 223 файла
(было 1,24 ГиБ 14.12; CDC дописал — это тот же датадир, но другого объёма).
Размеры — размер образа (`--size-gib`): 10, 20 и 100 ГиБ, по 3 прогона на плечо.

**Btrfs (`run_raw_branch.sh`), медиана [min–max], 3 прогона:**

| образ | снапшот, мс | sync, мс | старт до `SELECT 1`, мс | TPS ветки | +место после 20k строк | +место после sysbench |
|---|---:|---:|---:|---:|---:|---:|
| 10 ГиБ | 30 [17–31] | 3 | 465 | 188,4 | 16,5 МиБ | 9,0 МиБ |
| 20 ГиБ | 23 [18–37] | 2 | 527 | 184,8 | 16,5 МиБ | 9,0 МиБ |
| 100 ГиБ | 19 [19–19]\* | 3 | 322 | 188,4 | 16,5 МиБ | 9,1 МиБ |
| 100 ГиБ, повтор | 30 [26–38] | 3 | 283 | 187,5 | 16,5 МиБ | 8,9 МиБ |

\* первый снапшот 100 ГиБ-прогона занял **12 939 мс**, два следующих — 19 и 19 мс;
повтор 100 ГиБ этого не повторил (38, 26, 30 мс). Единичный выброс, причину не
нашли; медиану не портит, но держим в виду.

**XFS (`run_xfs_branch.sh`), медиана [min–max], 3 прогона:**

| образ | копия `cp --reflink=always`, мс | flush, мс | старт до `SELECT 1`, мс | TPS ветки | место копии | удаление копии, мс |
|---|---:|---:|---:|---:|---:|---:|
| 10 ГиБ | 28 [28–29] | 29 | 681 | 290,9 | 0,1 МиБ | 41 |
| 20 ГиБ | 28 [28–29] | 28 | 458 | 288,5 | 0,1 МиБ | 40 |
| 100 ГиБ | 28 [27–30] | 34 | 526 | 288,5 | 0,1 МиБ | 41 |

Файлов в копии во всех прогонах — 230; общие экстенты доказаны `filefrag`.

**Что это значит.**

1. **Btrfs-снапшот не растёт с размером образа:** медианы 30 / 23 / 19 / 30 мс на
   10, 20 и 100 ГиБ — то же, что 17 мс на общем томе. O(1) подтверждён на
   выделенном диске. По объёму данных — слабо растёт: 24 → 36 мс при ×12,9 данных (§11.15).
2. **XFS-копия не растёт с размером, потому что зависит от числа файлов:** 28 мс на
   230 файлов ≈ 122 мкс/файл (на LVM было 37 мс / 160 мкс). Считает файлы, а не
   гигабайты.
3. Место и деградация те же, что были: +16,5 МиБ на 20k строк, ~9 МиБ на
   sysbench, `main_probe_p50_ratio` = 1.000 во всех прогонах.
4. **Абсолютные TPS на SATA-SSD ниже, чем были на NVMe LVM:** Btrfs 185–188 против
   790–905, XFS 289–291 против 210 (там был один прогон). Сравнивать эти числа
   между собой нельзя: и диск другой, и датадир вырос с 1,24 до 3,63 ГиБ.
   Значимы только сравнения внутри серии.
5. Плечи по-прежнему не сравниваются лоб в лоб (снапшот против пофайловой
   копии); «парный дизайн» тут не про разности, а про одинаковую фикстуру и
   одинаковое железо — оба плеча сняты на одном SSD и одном датадире.

**Найденный попутно баг таймера.** `date +%s%3N` на homelab — это uutils
coreutils 0.12, и он изредка возвращает время **назад** (наблюдали −685 мс).
Первая серия на SSD (07:08–07:14) получила 6 отрицательных значений
(`image_mkfs_ms`, `copy_flush_ms`, `rows_insert_ms`, `rows_flush_ms`,
`copy_cmd_ms`, `write_flush_ms`). Исправлено: `mb_now_ms` в `lib/common.sh`
переведён на bash-встроенный `EPOCHREALTIME` (микросекунды, без fork), запасной
вариант — python3. Первая серия сохранена как `preclock-*`, серия заново прогнана
после исправления (отрицательных значений нет).

**Как повторить:**

```bash
sudo bash bench/branching/run_raw_branch.sh --root /mnt/branch-ssd/raw --size-gib 100 --runs 3 --label raw-ssd-100g
sudo bash bench/branching/run_xfs_branch.sh --root /mnt/branch-ssd/xfs --size-gib 100 --runs 3 --label xfs-ssd-100g
```

Артефакты: `bench/branching/artifacts/{raw,xfs}-ssd-{10,20,100}g/`.

### 11.9 branchctl на SSD: 10 / 20 / 100 ГиБ (15.12)

`drrtuy/mdb-branching` склонирован, `branchctl 0.1.0` собран (`cargo build --release --locked`,
Rust 1.100.1) и прогнан полный харнесс `run_branch_bench.sh --fs btrfs --size 10|20|100 --runs 3`
с root на SSD (`/mnt/branch-ssd/bct`).

По дороге починены два бага харнесса: `prepare_fs.sh` не создавал точку монтирования (mount
падал), а `run_branch_bench.sh` передавал sysbench `--threads N` без `=` (→ `Unrecognized
command line argument: prepare`). Первый заход на 100 ГиБ упал в `branchctl snapshot s1`:
`branchctl: No such file or directory (os error 2)`; ручной `btrfs subvolume snapshot -r` на
том же лабе работает, перезапуск прошёл все 3 прогона. Похоже на редкую гонку внутри
branchctl (`is_alive` читает `/proc/<pid>/status` и может поймать ENOENT в момент выхода
mariadbd) — в отчёт как оговорка.

Фикстура харнесса — sysbench 8×1M (`fill_bytes_estimate` 1.78 ГиБ), lab init ~24.5 с, заливка
~286–291 с. Медианы 3 прогонов, в скобках min–max:

| метрика | 10 ГиБ | 20 ГиБ | 100 ГиБ |
|---|---:|---:|---:|
| `snapshot.snapshot_cmd_ms` (команда целиком) | 1803 [1703–2354] | 1602 [1502–2404] | 1502 [1452–1853] |
| `snapshot.snapshot_downtime_ms` | 1402 | 1302 | 1202 |
| `branch.branch_cmd_ms` | 2506 | 2003 | 2504 |
| `branch.branch_downtime_ms` | 1403 | 701 | 1202 |
| `startup.branch_start_ms` | 584 | 585 | 543 |
| `write.write_branch_tps` | 34,0 | 35,0 | 33,1 |
| `write.write_baseline_tps` | 24,8 | 26,4 | 23,5 |
| `derived.write_slowdown_pct` | −37,4 | −32,7 | −40,8 |
| `after-snapshot.space_snapshot_exclusive_gib` | 0 | 0 | 0 |
| `after-branch.space_branch_exclusive_gib` | 0,0117 | 0,0117 | 0,0117 |

**Как это читать.**

- `snapshot_cmd_ms` — команда `branchctl snapshot` целиком: остановить `main` (≈1,2–1,4 с),
  снять read-only снапшот, поднять `main` обратно. Чистый `btrfs subvolume snapshot` в
  raw-плече — 19–30 мс (§11.8), т.е. почти вся цена «снапшота» здесь — offline-остановка.
- `branch_cmd_ms` 2,0–2,5 с: `branch create` внутри заново делает capture (стоп → снапшот →
  старт), затем writable-клон и старт ветки. Это не «создание ветки от готового снапшота».
- `branch_start_ms` 543–585 мс — холодный рестарт уже созданной ветки (`stop` + `start`).
- `snapshot exclusive = 0`, `branch exclusive = 0.0117 ГиБ` — ветка добавляет <12 МиБ
  метаданных; после 30-с записи sysbench `after-write space_branch_exclusive_gib` ≈ 0,09–0,10 ГиБ.
- **`write_slowdown_pct` отрицательный (−33…−41 %): ветка «быстрее» baseline.** Это не
  результат про ФС: `write_baseline` гоняется сразу после заливки, когда buffer pool ещё
  холодный, а ветка стартует после того, как `main` успел прогреться. Для честного M4 нужен
  прогрев/повтор baseline; сейчас читать как «заметной деградации нет», а не «ускорение».
  Прогрев пробовали (§11.14): гэп не ушёл → для статьи только `main_probe_p50_ratio` ≈1.000.
- Размер образа на числа не влияет: 10 / 20 / 100 ГиБ дают одну картину (snapshot 1.5–1.8 с,
  branch 2.0–2.5 с, start 0.54–0.59 с).

- **BACKUP STAGE** (reference, не online-снапшот): на 13.2.1 поддерживается (`supported=1`),
  сессия 16,5–17,2 мс, `start` 0,15–0,16 мс, `block_commit` 0,040–0,042 мс, `end` 0,27–0,29 мс,
  `hold` ≈0,19–0,20 мс, total ≈0,47–0,48 мс. Это окно блокировки коммитов — не онлайн-снапшот;
  сырые числа — в `summary.md` (фаза `backup-stage`).

Артефакты: `local/artifacts/branching/bct-btrfs-{10,20,100}g/`.

### 11.10 LVM thin snapshot: третий механизм (15.12)

После Btrfs и XFS попробовали ещё один block-level способ, уже не Btrfs: **LVM thin snapshot**.
Скрипт — `run_lvm_thin_branch.sh`, артефакты — `local/artifacts/branching/thin-10g/`.

Постановка: loop-образ 24 ГиБ на SSD → PV → VG `vgbr` → thin pool 20 ГиБ → thin-LV `main`
10 ГиБ → ext4 → копия датадира `cdc-bench-replica` (3,63 ГиБ, 223 файла) → `main` mariadbd.
Прогон: `lvcreate -s` → `lvchange -kn` (снять activation-skip) → `lvchange -ay` → mount →
mariadbd → `SELECT 1` → INSERT 20 000 строк → стоп → umount → `lvremove`.

| метрика (медиана 3 прогонов) | значение |
|---|---:|
| `snapshot_cmd_ms` (lvcreate + активация + udevadm settle) | 265 мс |
| — `lvcreate -s` | 126 мс |
| — снять skip + активировать | 158 мс |
| `branch_ready_ms` (старт mariadbd → SELECT 1) | 548 мс |
| `rows_insert_ms` (20 000 строк) | 858 мс |
| место снапшота (дельта thin pool) | ≈0 |
| после 20k строк thin pool | ~4–10 МиБ (4,1 / 10,2 / 6,1) |

**Чего стоит эта цифра.** LVM thin snapshot — не одна операция: `lvcreate -s` создаёт LV с
флагом activation-skip, и `/dev/vgbr/snap1` не появляется, пока не сделать `lvchange -kn` и
`lvchange -ay` (иначе mount: «special device /dev/vgbr/snap1 does not exist»). В 265 мс
почти всё — время трёх команд lvm и `udevadm settle`; одна `lvcreate -s` — 126 мс. Это всё
равно в 9–14 раз медленнее Btrfs-снапшота (19–30 мс) и в 9,5 раза медленнее XFS-копии (28 мс).
Старт ветки того же порядка (548 мс; §11.8: Btrfs 322–527, XFS 458–681), прирост места после
20k строк того же порядка (4–10 МиБ).

Вывод: LVM thin — рабочий третий вариант, но «мгновенным» его сделать не удалось: перед
монтированием нужны три команды и активация. Для сравнения «block-level CoW» этого достаточно.

### 11.11 Масштаб по объёму данных: 12 ГиБ (15.12)

Сделано то, чего не хватало: не только образ, но и данные. Новый датадир на SSD
(`/mnt/branch-ssd/fix/datadir`) собран из чистого `mariadb-install-db`:
`branch_big.sbtest1..8` — 8 таблиц sysbench, по 6,15–6,31 млн строк (≈50 млн всего),
1,49 ГиБ на таблицу → **12,88 ГБ (12,0 ГиБ), 223 файла**. Сборка: `sysbench ... prepare`
8×100k, потом удвоение `INSERT ... SELECT` по §2.3 (8 раундов, ~9 минут).

Плечи: `--datadir-src /mnt/branch-ssd/fix/datadir`, образ 20 ГиБ, `--runs 3` — та же
методика, что в §11.8, но датадир в 3,30 раза больше (3,63 → 12,0 ГиБ).

| метрика (медиана) | Btrfs | XFS |
|---|---:|---:|
| снапшот / reflink-копия | **24 мс** [19–25] | **30 мс** [29–30] |
| sync/flush | 2 мс | 34 мс |
| старт ветки до `SELECT 1` | 437 мс | 362 мс |
| TPS ветки | 188,8 | 268,9 |
| +место после 20k строк | 16,5 МиБ | 16,6 МиБ |
| +место после sysbench | 9,0 МиБ | 10,1 МиБ |
| деградация p50 | 1.000 | 1.000 |

Копия датадира (`cp -a`) в prepare — 58–60 с.

**Вывод.** Увеличение данных в 3,30× не сдвинуло время снапшота (24 мс против 19–30 на
3,63 ГиБ) и не сдвинуло XFS-копию (30 против 28 мс; файлов 230 против 223). M1
масштабируется по числу файлов, а не по объёму данных — подтверждено на 12 ГиБ.
Оговорка: это один размер данных (12 ГиБ), не полная сетка 10/20/100.

Артефакты: `bench/branching/artifacts/{raw,xfs}-ssd-data12g/`; фикстура осталась
в `/mnt/branch-ssd/fix/datadir`.

### 11.12 5000 мелких таблиц: O(файлы) против O(1) (15.12)

К фикстуре §11.11 добавили `branch_small.t1..t5000` (по 100 строк, `CREATE TABLE` в цикле,
2,5 минуты) → датадир 13,30 ГБ, **10 224 файла** (было 223). `--datadir-src`, образ 20 ГиБ,
3 прогона.

| метрика (медиана) | Btrfs | XFS |
|---|---:|---:|
| снапшот / reflink-копия | **26 мс** | **1146 мс** |
| было на 223 файлах | 24 мс | 30 мс |
| старт ветки до `SELECT 1` | 289 мс | 380 мс |
| TPS ветки | 183,6 | 296,3 |
| удаление копии | — | 353 мс |
| место копии | — | 5,4 МиБ |
| файлов/с; мкс на файл | — | 8928; ~112 |

Btrfs: 24 → 26 мс при росте числа файлов в 45 раз (O(1), почти не изменилось).
XFS: 30 → 1146 мс, ×38 при 44× файлов; ~112 мкс/файл (было ~122). Это ровно то, что
предсказывал §5.13 — ответ на вопрос из BLOG_POST, почему XFS-копия не масштабируется
на базы с тысячами таблиц.

Артефакты: `bench/branching/artifacts/{raw,xfs}-ssd-small5k/`.

### 11.13 Данные 24 ГиБ: вторая точка масштаба (15.12)

После §11.12 5000 мелких таблиц удалили и удвоили `branch_big`: 8 таблиц по 12,8 млн строк,
**25,47 ГБ (23,7 ГиБ), 223 файла**. `--datadir-src`, образ 36 ГиБ, 3 прогона.

| медиана | Btrfs | XFS |
|---|---:|---:|
| снапшот / reflink-копия | **30 мс** [29–32] | **31 мс** [29–40] |
| старт ветки до `SELECT 1` | 233 мс | 493 мс |
| TPS ветки | 188,8 | 287,5 |
| +место после 20k строк | 16,5 МиБ | 16,7 МиБ |
| +место после sysbench | 8,9 МиБ | 10,1 МиБ |
| деградация p50 | 1.000 | 0.999 |

Ряд по объёму данных: 3,63 → 12,0 → 23,7 ГиБ. Btrfs-снапшот 24 → 24 → 30 мс, XFS-копия
28 → 30 → 31 мс. На росте данных в 6,5× время снапшота меняется в пределах ~6 мс —
зависимость слабая (растёт не объём данных, а метаданные). Копия датадира (`cp -a`) — 145 с.

Артефакты: `bench/branching/artifacts/{raw,xfs}-ssd-data24g/`.

### 11.14 Греем baseline: `--baseline-warmup` (15.12)

В §11.9 `write_slowdown_pct` вышел отрицательным: ветка «быстрее» baseline. Гипотеза — baseline
гоняется сразу после заливки с холодным buffer pool. Добавили `--baseline-warmup N`: N секунд
неперезаписываемого sysbench write на `main` перед baseline. Прогоны на 10 ГиБ:

| warmup | baseline TPS | branch TPS | write_slowdown_pct |
|---|---:|---:|---:|
| 0 мс | 24,76 | 34,02 | −37,4 % |
| 30 с | 28,96 | 32,27 | −11,4 % |
| 120 с | 29,60 | 35,95 | −21,5 % |

Прогрев поднимает baseline (24,8 → 29), но гэп не уходит: ветка всё равно быстрее на 11–22 %.
Значит, холодный buffer pool — не главная причина; остаток скорее всего от состояния InnoDB
после рестарта (свежий redo log) или накопленного purge. Для статьи `write_slowdown_pct`
использовать нельзя; M4 (деградация) — только проба `main_probe_p50_ratio` из raw-плечей.

Артефакты: `local/artifacts/branching/bct-btrfs-10g-warm{,120}/`.

### 11.15 Данные 47 ГиБ и сводка масштаба по объёму (15.12)

После §11.13 фикстуру снова удвоили: 8 таблиц по 25,6 млн строк, датадир
50 481 219 292 Б (**47,0 ГиБ**), 223 файла; образ 68 ГиБ, 3 прогона.

| медиана | Btrfs | XFS |
|---|---:|---:|
| снапшот / reflink-копия | **36 мс** [33–43] | **45 мс** [43–71] |
| старт ветки до `SELECT 1` | 622 мс | 1832 мс |
| TPS ветки | 166,4 | 259,7 |
| +место после 20k строк | 16,5 МиБ | 16,6 МиБ |
| деградация p50 | 1.001 [0.729–1.450] | 1.005 [0.994–1.225] |

Сводка по объёму данных (образ всегда с запасом ≥ 25 %):

| данные | файлов | Btrfs-снапшот | XFS-копия |
|---|---:|---:|---:|
| 1,02 ГиБ | 223 | 18–26 мс (мед. 24; **первый снапшот 1–7 с**, §11.20) | 28 мс (образ 20 ГиБ), 46 мс (образ 6 ГиБ) |
| 3,63 ГиБ | 223 | 19–30 мс (мед. 23) | 28 мс |
| 12,0 ГиБ | 223 | 24 мс | 30 мс |
| 23,7 ГиБ | 223 | 30 мс | 31 мс |
| 47,0 ГиБ | 223 | 36 мс | 45 мс |

С учётом точки 1 ГиБ (§11.18) ряд: 1,02 → 3,63 → 12,0 → 23,7 → 47,0 ГиБ. Данные выросли в 12,9× (3,63 → 47 ГиБ) — Btrfs-снапшот 24 → 36 мс (×1,5), XFS-копия
28 → 45 мс (×1,6). Рост медленный: Btrfs копирует метаданные (деревья), а не блоки;
у XFS к reflink-цене добавляется число экстентов на файл (файлов как было 223→223).
Старт ветки на 47 ГиБ подрос (622 / 1832 мс) и шумный; деградация p50 на Btrfs
гуляла 0.729–1.450 — единичный выброс, а не вывод.

Артефакты: `bench/branching/artifacts/{raw,xfs}-ssd-data48g/`.

### 11.16 Итог: числа для блогпоста (15.12)

Сводка того, что можно цитировать (подробности и оговорки — §11.8–11.15):

| что | число |
|---|---|
| Btrfs `subvolume snapshot`, данные 1,02–47 ГиБ (после `sync`) | **18–36 мс** (слабо зависит от объёма: ×1,5–1,9 при ×46 данных) |
| Btrfs snapshot **первый после заливки данных, без `sync`** | **1–13 с** (0,98 / 6,7 / 6,9 / 12,9 с в четырёх сериях; ≈2–4 с на ГиБ несброшенных данных, §11.20) |
| Btrfs snapshot, образ 10/20/100 ГиБ | 30 / 23 / 19 мс |
| XFS `cp --reflink=always`, 223–230 файлов, данные 1,02–47 ГиБ | **28–45 мс** (46 мс на образе 6 ГиБ, §11.18) |
| XFS reflink, 10 224 файла датадира (10 231 в копии), 5000 таблиц | **1146 мс** (~112 мкс/файл) |
| старт второй mariadbd до `SELECT 1` | 0,23–0,62 с Btrfs / 0,36–1,83 с XFS (медианы) |
| `branchctl snapshot` (offline: стоп → снапшот → старт) | 1,3–1,8 с |
| `branchctl branch create` (capture + клон + старт) | 2,0–2,5 с |
| холодный рестарт ветки (`stop` + `start`) | 0,54–0,59 с (§11.9; в warm-сериях 0,68–0,84 с) |
| LVM thin snapshot (lvcreate + активация) | 255–328 мс (данные 1,02 и 3,63 ГиБ) |
| `branchctl snapshot --online` (13.2.2): окно блокировки коммитов | **0,18–0,43 с** (`lock_held_ms`), данные 1 и 10 ГиБ, под нагрузкой (§11.19) |
| `branchctl snapshot` offline под нагрузкой: простой записи | 4,0–7,2 с (на простое 1,2–1,8 с) |
| `branchctl branch create --online`: команда целиком / окно блокировки | 1,4–2,1 с / 0,27–0,43 с |
| место: снапшот / ветка | 0 / ~12 МиБ |
| +место после 20k строк / sysbench | 16,5 МиБ / ~9 МиБ |
| деградация живого инстанса (p50) | ~1.000 |

Оговорки: online измерен на 13.2.2 из ветки `13.2` (не релиз, §11.19); `write_slowdown_pct` для
статьи не годится (ветка «быстрее» baseline даже с прогревом); TPS ветки в raw-плечах на
SATA-SSD ниже NVMe-шных (188 vs 790–905) — сравнивать только внутри серии; деградация
на 47 ГиБ шумит (0.73–1.45).

Артефакты: `bench/branching/artifacts/` — raw-ssd-*, xfs-ssd-* (и старые raw-3g-*);
`local/artifacts/branching/` — bct-btrfs-*, thin-10g. Индекс — Приложение G.

### 11.17 Выводы и рекомендации (15.12; пересмотрено после повторного разбора)

**Зачем мерили.** Из созвона 12.12 (00:54–01:00): Роману нужны числа «сколько занимает бранч базы
на 1/10/100 ГБ» для блогпоста — гипотеза «MariaDB как база для AI-агентов», ветка как worktree
для проверки гипотез. Наша надстройка — мерить не только снапшот, а весь путь (M1–M5).

**Что показали числа.**

1. **CoW-снапшот почти бесплатный, если данные сброшены.** Btrfs `subvolume snapshot` — 18–36 мс на
   1,02–47 ГиБ данных: данные ×46, время ×1,5–1,9. Закон: ≈ плоская линия до ~12 ГиБ (разброс ±5 мс),
   выше — порядка +6 мс на удвоение объёма (дерево экстентов глубже). XFS reflink: 28–31 мс до 24 ГиБ,
   45 мс на 47 ГиБ.
2. **Но первый снапшот после заливки данных без `sync` стоит секунды, а не миллисекунды.** Выброс 12,9 с
   на 100 ГиБ не случайность: снапшот Btrfs сначала сбрасывает на диск несброшенные данные подтома.
   Прямой опыт (§11.20): после `cp -a` 1 ГиБ без `sync` снапшот 2,2–4,2 с, после `btrfs filesystem sync` —
   10–16 мс. В серии 1 ГиБ тот же эффект дал 0,98 / 6,7 / 6,9 с на первом снапшоте и 18–26 мс на
   остальных. Для статьи: «20–40 мс» верно для базы, которую уже сбросили; для свежезагруженной —
   плата идёт за грязные данные, и она ∝ их объёму.
3. **XFS-копия не альтернатива для большой схемы.** 28–45 мс на 223–230 файлах, но **1146 мс** на
   10 224 файлах (5000 таблиц): ∝ числу файлов (~112–122 мкс/файл), плюс копия пофайловая и неатомарная.
   Btrfs от числа файлов не зависит (24 → 26 мс при ×45 файлов). Удаление: XFS-копия 41 мс (230 файлов)
   и 353 мс (10 231), Btrfs-снапшот 13–21 мс.
4. **Пользовательская цена — не снапшот, а стоп/старт.** `branchctl snapshot` offline на простое 1,2–1,8 с,
   `branch create` 1,7–2,5 с; старт второй mariadbd до `SELECT 1` 0,2–0,8 с (Btrfs), 0,3–0,9 с (XFS);
   выше 24 ГиБ XFS-старт растёт (1832 мс на 47 ГиБ). Под нагрузкой offline-простой — 4,0–7,2 с (§11.19).
5. **Online-режим измерен (§11.19).** `branchctl snapshot --online` держит блокировку коммитов 0,18–0,43 с
   (`lock_held_ms`; ожидание получения 46–75 мс) против 4,0–7,2 с простоя offline; по макс. разрыву коммитов (с шумом) выигрыш ~11–14×
   на 1 и 10 ГиБ данных. Окно не зависит от объёма (1 ГиБ: 0,18–0,40 с; 10 ГиБ: 0,19–0,38 с). Цена
   окна — не `BACKUP STAGE` (доли мс), а Btrfs-снапшот плюс `btrfs filesystem sync` внутри окна.
6. **Место:** снапшот ≈0, ветка ≈12 МиБ, +16,5 МиБ на 20k строк, sysbench 30 с ≈9 МиБ (не зависит от
   объёма данных 1–47 ГиБ: прирост ∝ записанному). Долгий рост не мерили.
7. **Деградации живого инстанса не видно:** `main_probe_p50_ratio` = 1,000 ± 0,001 во всех сериях до
   24 ГиБ; на 47 ГиБ 0,73–1,45 (шум). `write_slowdown_pct` — артефакт, не цитировать (причина — §11.20, п. 2).
8. **LVM thin — третий путь, 255–328 мс:** FS-agnostic; `lvcreate -s` 120–143 мс + активация 150–200 мс
   (activation-skip). Не зависит от объёма (1,02 и 3,63 ГиБ).
9. **BACKUP STAGE как reference** на простом 13.2.1: окно <0,5 мс (§11.9). На 13.2.2 сразу после заливки
   10 ГиБ тот же reference дал 156 мс (1 ГиБ: 55 мс): окно считается от `BLOCK_COMMIT`, пока идёт
   сброс после заливки. Цифра «<0,5 мс» верна только для спокойного сервера.
10. **Полная копия — O(данные), снапшот — O(1)** (16.12, §11.21.1): полная копия 1 → 47 ГиБ — 2,2 → 185 с (2–6 с/ГБ на
    SATA SSD), mariabackup с работающего источника — столько же; Btrfs-снапшот тех же данных — 16–24 мс.
11. **Удалить ветку — мгновенно (мс), но Btrfs отдаёт место не сразу, а до ~30 с спустя** — со следующим
    коммитом транзакции, независимо от объёма ветки (сразу после `sync` — полные 30 с); XFS и LVM thin —
    сразу (§11.21.2).
12. **Ветка от ветки работает до глубины 32** на Btrfs, XFS reflink, LVM thin и через `branchctl`: данные,
    суммы и `CHECK TABLE` верны, корень изолирован. Снапшот Btrfs и thin от глубины не дорожает, XFS reflink —
    30 → 112 мс (§11.21.3).
13. **16 веток одновременно:** механизм — 2,2 с до готовности всех (Btrfs), а `branchctl` — 15 с online и
    26 с offline: инструмент пропускает вызовы строго по одному, а без внешней очереди лишние вызовы сразу
    падают с «lab is busy» (§11.21.5). Память ≈120–165 МиБ на ветку.
14. **Ветка из online-снимка совпадает с закоммиченным состоянием источника на момент снимка:** 3 из 3
    online и 3 из 3 offline, без потерянных, лишних и половинных транзакций (§11.21.6).

**Что мы пропустили в первом проходе (повторный разбор артефактов).**

- **Выбросы первого снапшота — один механизм, а не «единичный выброс»** (п. 2 выше; §11.20). Первый
  прогон серии систематически медленнее: в 5 из 7 raw-серий и 5 из 6 XFS-серий run 1 ≥ run 2–3;
  `branch_ready_ms` run 1 — медиана 696 мс (raw) / 729 мс (XFS) против 419 / 476 мс в run 2–3;
  `branchctl snapshot` run 1 — 2,2–3,4 с против 1,4–1,8 с в run 2–3 (сброс InnoDB после заливки).
  Следствие: брать медиану трёх прогонов, где run 1 — выброс, нельзя вслепую: для агента именно
  «первая ветка после загрузки данных» — самая частая.
- **Скобки `[a–b]` в таблицах `summary.md` у `branchctl` — это p25–p75, а не min–max.** Из-за этого в §11.9
  не видны первые снапшоты 2,9 с (10 ГиБ), 3,2 с (20 ГиБ), 2,2 с (100 ГиБ); медианы верны.
- **`branchctl` сам запускает mariadbd с `innodb-buffer-pool-size=64M`, `innodb-log-file-size=32M`
  (`src/server.rs:144`).** Отсюда: (а) TPS 22–35 против 188–290 в raw-плечах (там пул 512 МиБ) —
  сравнивать нельзя; (б) offline-простой не растёт с объёмом данных — стоп сбрасывает ≤64 МиБ грязных
  страниц; (в) `write_slowdown_pct` < 0: baseline и ветка работают на разных состояниях redo/пула.
  Для баз с реальным пулом (гигабайты) offline-стоп будет дольше — не измерено.
- **TPS ветки: XFS 289 против Btrfs 188 (−35 % на Btrfs)** во всех сериях при одинаковых данных. Это цена
  CoW-записи Btrfs на ветке, а не механизма снапшота; для агента, который пишет в ветку, она важнее 20 мс.
  На 47 ГиБ TPS падает у обоих (Btrfs 166, XFS 260; размах 160–185 и 204–261).
- **Размер образа XFS влияет:** на образе 6 ГиБ с теми же 1,02 ГиБ данных копия 46 мс и TPS 269, на
  образе 20 ГиБ — 28–30 мс и TPS 289. Причина не выяснена (число AG? заполнение?); серия 3,63→47 ГиБ шла
  на образах 20–68 ГиБ, поэтому там эффект не виден.
- **Гонка `ENOENT` в `branchctl` (не «один раз на 100 ГиБ»):** в этой сессии воспроизводилась 4–5 раз за
  ~70 `stop`/offline-снапшотов под нагрузкой, ни разу на простое (120 из 120 циклов прошли). Механизм по коду:
  `is_alive` читает `/proc/<pid>/{status,exe,cmdline}`; когда mariadbd завершается, mm уже снят и
  `readlink exe` даёт `ENOENT`, но процесс ещё не зомби — вторая проверка `proc_stat` его видит, и
  ошибка выходит наружу (§11.20). Исправлено 16.12 локально (не отправлено): выходящий процесс (`PF_EXITING`)
  считается живым, пока не станет зомби; под нагрузкой 0 падений из 260 против 11 из 260 у `master`
  (§11.21.4, `mdb-branching-is-alive-race.patch`).
- **Старт ветки не ∝ объёму данных** до 24 ГиБ (Btrfs 0,23–0,82 с, XFS 0,36–0,86 с) и подскакивает
  только на 47 ГиБ у XFS (1,83 с); первый старт серии медленнее остальных (см. выше).
- **Загрузка хоста влияет на offline-простой и TPS, не на M1.** Серия 1 ГиБ под load ≈ 20 дала
  `branchctl snapshot` 1,2 с (run 2–3), quiet-повтор при load 3–7 — 1,5 с; снапшоты raw/XFS те же.

**Что это значит для агентных нагрузок (BranchBench, arXiv 2604.17180).** Бенчмарк описывает пять
нагрузок — агентная разработка ПО, воспроизведение сбоев, подготовка данных, MCTS и симуляции — и меряет
создание/переключение ветки и деградацию чтения при глубине веток. По нашим числам:
(а) для цикла «ветка → мутация → оценка» доминирует не CoW (20–40 мс), а запуск mariadbd (0,3–0,8 с) и
`branchctl` offline (1,4–2,5 с) — онлайн-режим снимает остановку источника, но `branch create` всё равно
1,4–2,1 с; для MCTS с тысячами ветвей нужен пул заранее поднятых серверов или более дешёвый старт;
(б) первая ветка после массовой заливки платит за несброшенные данные (секунды), поэтому после загрузки
данных агенту надо делать `sync`/checkpoint; (в) число файлов (XFS 112 мкс/файл) убивает реальные
схемы с тысячами таблиц — Btrfs-путь; (г) глубину и параллельность теперь измерили (§11.21.3, §11.21.5):
глубина 32 ничего не ломает, point select не меняется, полный проход на глубине 32 на Btrfs/XFS на 40–80 %
медленнее; параллельность упирается не в CoW, а в блокировку `branchctl` (16 веток — 15–26 с вместо 2 с).
Не измерены переключение между ветками и долгий рост места.

**Какая ФС под какой юзкейс.**

| Сценарий | Что брать | Почему |
|---|---|---|
| Клон базы «на попробовать», ветка для гипотезы | **Btrfs** subvolume snapshot | 18–36 мс, атомарно, слабо зависит от объёма; сделать `sync` до снапшота |
| Схема с тысячами таблиц | **только Btrfs** | XFS 1146 мс на 5000 таблиц против 26 мс |
| XFS уже есть, файлов десятки–сотни | XFS reflink (`cp -a --reflink=always`) | 28–45 мс; но offline и пофайловая; быстрее пишет ветка (289 против 188 TPS) |
| Нельзя Btrfs, нужен block-level | LVM thin snapshot | 255–328 мс, FS-agnostic; нужна активация |
| Простой источника ≈0, online | `branchctl --online` (13.2.2) | окно блокировки коммитов 0,2–0,4 с; сервер — сборка ветки `13.2`, не релиз |

**Что это значит для блогпоста.** Главное число: «снапшот базы на 47 ГиБ — 36 мс; ветка готова примерно
за секунду, источник не останавливается: в online-режиме коммиты ждут 0,2–0,4 с». Честно: 13.2.2 — сборка
ветки `13.2` (не релиз), online мерили на 1 и 10 ГиБ данных; 100 ГиБ — размер образа, данных максимум
47 ГиБ; один SATA SSD; n=3; машина была под нагрузкой (load 3–20). Старое «150 мс lock-holding window» —
из демо на 2 ГиБ-образе, это не наши числа.

**Что улучшить в коде/харнессе.** `write_slowdown_pct` — не использовать; исправление ENOENT-гонки в
`is_alive` (§11.21.4, проверено: 0/260 против 11/260) предложить в drrtuy/mdb-branching (ничего не отправлялось); там же — держать блокировку лаборатории только на снапшот и
запись реестра, а сервер ветки поднимать вне её (сейчас 16 веток идут по одному, §11.21.5); XFS-мете не хватает
`datadir_src`; `run_lvm_thin_branch.sh` не пишет summary/meta; `check_env.sh` не видит cargo в
`~/.cargo/bin`; гейт 75 % от образа считает размер датадира контейнера даже при `--datadir-src`; summary
`branchctl` показывает p25–p75 под видом min–max — переименовать; перед первым снапшотом в харнессе
нужен `sync` (или честно мерить «первый снапшот» отдельной метрикой); харнессу добавлены `--stall-modes`
(окна под нагрузкой control/offline/online), `btrfs_dirty_snapshot.sh` (опыт про грязные данные) и
`build_mariadb_13_2.sh` (сборка 13.2.2).

**Чего не знаем:** больше 16 живых веток одновременно (E.4 №3); формы дерева (fanout, bushy) — мерили
только цепочку; холодный кэш; носитель (NVMe vs SATA); долгий рост места; online на данных 50–100 ГиБ;
offline-стоп с большим buffer pool; k одновременных удалений. Ветку от ветки, одновременное создание и
целостность online-ветки измерили 16.12 (§11.21).

### 11.18 Точка 1 ГиБ (15.12)

Roman на созвоне 12.12 просил 1, 10 и 100 ГБ; точки 1 ГиБ не было. Фикстура: `build_scaled_fixture.sh
--target-gib 1 --table-size 52000` → датадир **1 090 241 649 Б (1,02 ГиБ), 223 файла**: `branch_big.sbtest1..8` по
~410 тыс. строк (последнее удвоение дало 1,03 ГиБ, сборка ~1 мин). Те же методики, что §11.8–11.15,
по 3 прогона; Btrfs/XFS — `--datadir-src`, `branchctl` — своя sysbench-фикстура 8 × 570 тыс. строк
(`fill_bytes_estimate` 1,02 ГиБ), образ 10 ГиБ.

Серии шли дважды: первая — при load ≈ 20 (aws-ready гонял docker-стенд), вторая (`*-quiet`) — при load 3–7
после того, как нагрузка спала. Таблица — quiet-серия, в скобках первая серия:

| метрика (медиана, 3 прогона) | Btrfs raw (образ 20 ГиБ) | XFS reflink (образ 20 ГиБ) | LVM thin (образ 10 ГиБ) | `branchctl` offline (Btrfs, образ 10 ГиБ) |
|---|---:|---:|---:|---:|
| снапшот / копия, мс | 24 [18–6718] (19 [18–6861]; 26 [20–983]¹) | 28 [28–29] (30 [29–30]; 46 [43–50]¹) | 255 [253–272] (328) | `snapshot` целиком 1502 [1502–2504] (1202 [1202–3406]) |
| из них простой источника, мс | — | — | — | 1302 [1202–2303] (1002) |
| `branch create`, мс | — | — | — | 2303 [1703–2403] (1803) |
| старт ветки до `SELECT 1`, мс | 404 [211–788] | 334 [288–387] | 290 [289–546] | `start` 751 [667–1164]; `stop` 244 |
| TPS ветки | 188,2 | 290,3 | — | 33,5 (baseline 23,0) |
| +место после 20k строк | 16,5 МиБ | 16,6 МиБ | 4–15 МиБ | ветка 12 МиБ, +75 МиБ после sysbench |
| деградация p50 | 1,000 | 1,000 | — | — |

¹ Образ 6 ГиБ (первая попытка; датадир 3,9 ГБ в контейнере не проходил гейт 75 % на 4 ГиБ).

Первый снапшот Btrfs в **каждой** из трёх серий — выброс: 983 / 6861 / 6718 мс, остальные 18–26 мс. Это та же
причина, что у 12,9 с на 100 ГиБ (§11.20): `main` только что получил данные и не был сброшен.

**Ряд по объёму данных теперь 1,02 → 3,63 → 12,0 → 23,7 → 47,0 ГиБ** (таблица в §11.15): Btrfs 18–26 → 23 → 24 → 30 → 36 мс,
XFS 28 → 28 → 30 → 31 → 45 мс; `branchctl` offline не зависит от объёма (1,2–1,8 с). 1 ГиБ не отличается от
3,63 ГиБ: плоская часть закона.

Артефакты: `bench/branching/artifacts/{raw,xfs}-ssd-data1g{,-quiet,-img20g}/`, `local/artifacts/branching/{bct-btrfs-data1g,bct-btrfs-data1g-quiet,thin-data1g,thin-data1g-quiet}/`.

### 11.19 Online-режим `branchctl` на MariaDB 13.2.2 (15.12)

**Откуда 13.2.2.** В `AGENTS.md` у Романа — MariaDB 13.2.2. Публичного релиза нет, но `VERSION` ветки `13.2`
репозитория `MariaDB/server` содержит `MYSQL_VERSION_PATCH=2` с 2026-11-21 (коммит «bump the VERSION»,
сразу после слияния тега 13.2.1). То есть «13.2.2» — это сборка разработки той ветки. Собрана на homelab
в `ubuntu:24.04` (`build_mariadb_13_2.sh`), коммит `c8286a53` (2026-12-10), `Release`, без columnstore/duckdb/
rocksdb/mroonga/spider/connect/tokudb/s3 и без wsrep; `mariadbd --version` = `13.2.2-MariaDB`.
Версию `branchctl` менять не пришлось: `branchctl --online` принял эту сборку и условия README
(`innodb_flush_log_at_trx_commit=1`, binlog выключен, плагинов нет — конфиг `branchctl` по умолчанию).
Каталоги сборки удалены, префикс лежал в `/mnt/branch-ssd/mariadb-13.2.2` и удалён после серии.

**Постановка.** В `run_branch_bench.sh` добавлен `--stall-modes control,offline,online`. На одном лабе
(образ Btrfs, `branchctl init`) по каждому из 3 прогонов — окна 20 с: 4 пробных сессии (процедура в
цикле `INSERT … SYSDATE(6)` + `SLEEP(0,002)`, коммит на строку; максимальный разрыв между соседними
вставками одной сессии = простой коммитов) + `sysbench oltp_write_only`, 2 потока, 10 tx/с; на 8-й секунде
в окне запускается команда (`snapshot` или `branch create`, offline / online / ничего — control).
`stall_max_gap_ms` — максимум по четырём сессиям; `lock_wait_ms`/`lock_held_ms` — поля, которые
печатает сам `branchctl --online`. Весь запуск — 3 прогона × 6 окон × 2 размера. Пилот без ограничения
`--rate` (sysbench 4 потока) показал control-разрыв 0,9–1,3 с — слишком шумно; поэтому 10 tx/с.

Данные: 1,02 ГиБ (8 × 570 тыс., образ 4 ГиБ) и **9,96 ГиБ** (8 × 5,6 млн, `fill_bytes_estimate` 10,69 ГБ, образ 20 ГиБ,
заливка 33 мин). Пул mariadbd — 64 МиБ (конфиг `branchctl`).

**Результаты, медианы [min–max], мс:**

| операция | данные | mode | команда целиком | `lock_held` | `lock_wait` | макс. разрыв коммитов |
|---|---|---|---:|---:|---:|---:|
| snapshot | 1,02 ГиБ | control | 1 | — | — | 218 [215–785] |
| | | offline | 5370 [5262–5443] | — | — | 5228 [5164–5431] |
| | | **online** | **469** [331–610] | **296** [179–400] | 53 [52–75] | **462** [265–571] |
| snapshot | 9,96 ГиБ | control | 1 | — | — | 333 [239–1146] |
| | | offline | 6012 [4059–7205] | — | — | 5878 [3962–7055] |
| | | **online** | **455** [337–554] | **268** [194–379] | 67 [46–72] | **410** [313–554] |
| branch create | 1,02 ГиБ | control | 1 | — | — | 138 [137–202] |
| | | offline | 6309 [6050–6631] | — | — | 5218 [4991–5398] |
| | | **online** | **1431** [1362–1767] | **276** [270–350] | 59 [54–73] | **439** [434–474] |
| branch create | 9,96 ГиБ | control | 1 | — | — | 248 [153–283] |
| | | offline | 7341 [7328–7558] | — | — | 6215 [6193–6312] |
| | | **online** | **1850** [1663–2058] | **395** [393–428] | 68 [59–72] | **569** [566–596] |

Что видно.

1. **Остановки записи в online нет, но окно есть:** коммиты ждут `lock_held` = 0,18–0,43 с; макс. разрыв
   0,27–0,60 с = окно + шум control (0,14–0,33 с). Offline — полная остановка источника 4,0–7,2 с (на простое
   `branchctl snapshot` 1,2–1,8 с: под нагрузкой стоп сбрасывает пул и redo, а 32 МиБ redo заставляют checkpoint).
   Online короче offline в ~11–14 раз по макс. разрыву; по длине команды — в 11–13 раз для `snapshot` и ~4 раза для `branch create` (там добавляются клон и старт).
2. **Окно не зависит от объёма данных** (1 → 10 ГиБ: 296 → 268 мс; 276 → 395 мс для branch). Внутри окна — Btrfs-снапшот
   и `btrfs filesystem sync`: именно `sync` (а не `BACKUP STAGE`, ~0,5 мс на простом сервере) делает окно сотнями мс.
3. **`branch create --online` 1,4–2,1 с** — захват 0,3–0,4 с + клон subvolume + старт mariadbd 0,5–1,5 с; источник
   не останавливается.
4. **Ветка из online-снимка стартует** (`Recovering after a crash using tc.log`, откат восстановленных транзакций
   `Rolled back recovered transaction`): crash-consistent образ — как в README; целостность данных на ветке
   не проверялась (нужен отдельный тест).
5. **BACKUP STAGE reference** (`backup-stage`, сразу после заливки): 55 мс (1 ГиБ) и 156 мс (10 ГиБ) против 0,5 мс
   на простом 13.2.1 — окно `BLOCK_COMMIT` ждёт сброса после заливки.

**Оговорки.** 13.2.2 — сборка разработки, не релиз: цифры «механизм на новой ветке сервера», не «продукт».
Серии шли при load ≈ 12–20 (aws-ready), контрольные окна показывают шум 0,14–1,1 с, поэтому макс. разрыв
надёжен только как «≥ окна»; точнее — `lock_held_ms` из самого `branchctl`. 10 ГиБ-серия шла с первым локальным
патчем `is_alive` (15.12: `NotFound` → «не жив»; §11.20; он меняет только ветку «процесс уже завершается», 16.12 заменён
на вариант с `PF_EXITING`, §11.21.4); 1 ГиБ — с исходным бинарником.
n=3, один SATA SSD, Btrfs-образ на ext4.

Артефакты: `local/artifacts/branching/{online-btrfs-1g,online-btrfs-10g}/` (`metrics.csv`, `run-N/{snapshot,branch}-{control,offline,online}.{err,out}`,
`sysbench-*.txt`, `diagnostics/state.json` — там `lock_wait_ms`/`lock_held_ms` по каждому снапшоту).

### 11.20 Причины выбросов и повторный разбор (15.12)

**Первый снапшот Btrfs ждёт сброса грязных данных.** Опыт `btrfs_dirty_snapshot.sh` (loop-образ 12 ГиБ на SSD):
`cp -a` датадира 1,02 ГиБ в subvolume, затем снапшот — без `sync` и после `btrfs filesystem sync`, по 3 раза:

| режим | грязных страниц до снапшота | `btrfs subvolume snapshot` |
|---|---:|---:|
| без `sync` | 1,18 / 1,07 / 2,27 ГБ | **2212 / 3203 / 4232 мс** |
| после `sync` | 0,001 / 1,17 / 0,004 ГБ | **12 / 16 / 10 мс** |

(1,17 ГБ во второй строке — шум `Dirty:` от соседних процессов.) Это ≈2–4 с на ГиБ несброшенных данных и объясняет все выбросы:
12,9 с (100 ГиБ-образ, 3,63 ГиБ только что скопированного датадира), 0,98 / 6,9 / 6,7 с в сериях 1 ГиБ. Повторы в
том же лабе (run 2–3) уже сброшены и дают 18–26 мс. `branchctl` offline этого не показывает так резко, потому что
стоп mariadbd сам сбрасывает страницы, но первый `snapshot` всё равно 2,2–3,4 с против 1,4–1,8 с.

**`ENOENT` в `branchctl`.** Ошибка без контекста («No such file or directory (os error 2)»), в этой сессии 4–5 раз:
`branch create`/`stop` под нагрузкой (sysbench + пробы на `main`), ни разу на простое (120/120 offline-снапшотов).
Под `strace -f` не воспроизвелась (замедляет). По коду `src/server.rs`: `is_alive` вызывает `check()`,
который читает `/proc/<pid>/status`, `readlink /proc/<pid>/exe`, `cmdline`; затем перечитывает `proc_stat`
и, если процесс ещё не зомби/не исчез, возвращает ошибку `check()`. У завершающегося mariadbd `mm` снимается
раньше, чем процесс становится зомби, — в этом окне `exe`/`cmdline` дают `ENOENT`, а `proc_stat` ещё жив, и
ошибка уходит наверх (из `stop` поллингом раз в 100 мс; из offline-`snapshot`, `branch create`). Последствие:
экземпляр остаётся с записанным PID, `stop` отвечает «already exited unexpectedly», `unmount` не проходит
(`stop instance … before unmounting`). Первый патч 15.12 (при `NotFound` вернуть `Ok(false)`) заменён 16.12:
механизм подтверждён прямым опытом, исправление теперь считает выходящий процесс живым по флагу ядра
`PF_EXITING`, и под нагрузкой оно дало 0 падений на 260 циклов против 11 на 260 у `master` (§11.21.4).

**Размер образа XFS.** На образе 6 ГиБ (1,02 ГиБ данных) копия 43–50 мс и TPS 268–273; на образе 20 ГиБ — 28–30 мс и TPS 283–298.
Причина не найдена; серия объёма данных шла на образах ≥20 ГиБ.

**Прочее из перечитанного.**
- Дисперсия raw-плеч мала: TPS ветки в пределах ±2 % на данных ≤24 ГиБ; `main_probe_p50_ratio` 0,9996–1,0004 везде, кроме
  47 ГиБ (0,73–1,45) и small5k (0,987 в одном прогоне).
- `space_*` не зависит от объёма данных: +16,5 МиБ на 20k строк при 1,02 и 47 ГиБ.
- В бракованных `preclock-*` и в `bct summary.md` скобки не те (см. §11.17).
- Данные CDC/GPU (docs/bench.md §1.4a, §5, §6.10–6.12; duckdb-gpu-bench) на выводы этого раздела не влияют; единственное
  общее — **машина шумная** (load 3–20): в обеих сериях разброс на тихой машине 3–8 %, на загруженной 21–28 %.

### 11.21 Что добавили 16.12: полная копия, удаление, глубина, параллельность, целостность (E.4 №1, 2, 4, 6, 7)

Закрываем дешёвые пункты E.4, к которым придерётся скептик. Всё на том же SATA SSD (`/mnt/branch-ssd`, ext4), в
loop-образах Btrfs/XFS или LVM thin, n = 3 на каждой точке. Повторить точки с большим разбросом не успели:
копию 24 ГиБ (94–233 с) не переснять — фикстуру уже удвоили на месте до 47 ГиБ. Каждая серия шла под
`flock /mnt/branch-ssd/.measure.lock`, чтобы не пересекаться с GPU-сессией на том же диске. Кэши не
сбрасывали: «холодный» источник — это `fdatasync` + `posix_fadvise(DONTNEED)` по каждому файлу. Скрипты —
`bench/branching/{copy_baseline,delete_reclaim,depth_chain,concurrent_raw,bctl_series}.sh`, общий код —
`lib/e4.sh`, весь прогон — `run_e4_all.sh`, таблицы — `summarize_e4.py`; сырые CSV и логи —
`bench/branching/artifacts-2026-12-16-e4.tar.gz`.

Оговорки по методу:

- Фикстуры лежат в `/var/tmp/branch-fixture` (NVMe), а не в домашнем каталоге: пользователь `mysql` не входит в
  `/home/aleksei` (права 750). Фикстура 1,02 ГиБ (8 × 410 тыс. строк, 224 файла) и 12,0 ГиБ (223 файла),
  удвоенная до 24 и 47 ГиБ тем же `build_scaled_fixture.sh`, что и в §11.13–11.15.
- MariaDB для `branchctl`, online-режима и mariabackup — 13.2.2, собранная заново из ветки `13.2` (коммит
  `9479e9d9`, в §11.19 был `c8286a53`) скриптом `build_mariadb_13_2.sh`, теперь с `WITH_MARIABACKUP=ON`.
  Остальные плечи — системный mariadbd.
- Системный `cp` здесь — uutils 0.12; чтобы копия была настоящей, а не reflink, везде `cp -a --reflink=never`.
- Урок по `flock`: без `-o` дескриптор блокировки наследуют дочерние процессы, в том числе mariadbd, который
  `branchctl init` оставляет работать. Так наш сервер ~15 мин держал общую блокировку SSD уже после конца
  шага (GPU-сессия ждала). Теперь везде `flock -o`.

#### 11.21.1 Полная копия против снапшота (E.4 №1)

**Постановка** (`copy_baseline.sh`). Btrfs-образ на SSD. Три способа получить вторую базу из тех же данных:

- `cp -a` с NVMe на SSD (как «скопировать базу на соседний диск»), затем `btrfs filesystem sync` — время
  считаем до того, как данные на диске;
- `cp -a` внутри того же SSD (источник и копия на одном диске: читаем и пишем одновременно);
- `mariadb-backup --backup` с работающего источника (13.2.2, пул 512 МиБ, данные на NVMe) на SSD + sync,
  затем `--prepare`;
- для сравнения — `btrfs subvolume snapshot -r` той же копии.

Перед каждым прогоном источник «остужен» (см. выше). После копии — старт mariadbd на ней до `SELECT 1`.

| данные | `cp -a` NVMe → SSD + sync, с | с/ГБ | `cp -a` SSD → SSD + sync, с | mariabackup NVMe → SSD + sync, с | `--prepare`, мс | Btrfs-снапшот, мс | копия / снапшот |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1,02 ГиБ (1,09 ГБ) | 2,2 [2,1–4,2] | 2,1 | 2,6 [2,5–4,3] | 2,6 [2,6–2,6] | 45 | 19 [12–22] | ×120 |
| 12,0 ГиБ (12,9 ГБ) | 51 [48–55] | 4,0 | 111 [91–113] | 45 [44–52] | 63 | 19 [17–23] | ×2700 |
| 23,6 ГиБ (25,4 ГБ) | 145 [94–233] | 5,7 | 171 [163–172] | 111 [102–121] | 130 | 16 [15–17] | ×9000 |
| 46,9 ГиБ (50,3 ГБ) | 185 [182–190] | 3,7 | — | 193 [192–201] | 113 | 24 [20–30] | ×7700 |

(Медианы 3 прогонов, в скобках min–max. «с/ГБ» — для `cp -a` NVMe → SSD, ГБ десятичные. На 47 ГиБ копию внутри SSD
не делали: две копии по 48 ГиБ не влезают в отведённые нам 60 ГБ. Старт mariadbd на готовой копии до `SELECT 1` —
0,5–1,0 с на любом объёме, как и у ветки.)

**Что это значит.**

1. **Копия растёт с данными, снапшот — нет.** Копия 1 → 47 ГиБ: 2,2 → 185 с (×83 при ×46 данных); снапшот
   тех же данных: 16–24 мс на любом объёме. На 24–47 ГиБ ветка дешевле копии в 8–9 тысяч раз.
2. **Скорость копии — 2–6 с на ГБ**, упирается в запись SATA SSD (180–260 МиБ/с с NVMe; внутри одного SSD,
   когда диск и читает, и пишет, на 12–24 ГиБ — 110–140 МиБ/с, 7–9 с/ГБ, как ≈9 с/ГБ в TDD-статье). На 24 ГиБ
   разброс большой: прогоны шли 233, 145 и 94 с, причину не нашли; на 47 ГиБ снова ровно (182–190 с).
3. **mariabackup идёт со скоростью простой копии** (2,4–4,4 с/ГБ), зато берёт данные с работающего сервера без
   остановки; `--prepare` на спокойном источнике — десятки–сотни мс. Это честная базовая линия «копия без
   простоя» против online-ветки (0,15–0,4 с окна блокировки коммитов, §11.19, §11.21.5).
4. **Копию потом надо и удалить:** `btrfs subvolume delete` возвращается за 20–150 мс, но место освобождается
   через 4–30 с (см. §11.21.2).
5. Для поста: «полная копия 47 ГиБ — три минуты, ветка — 24 мс; база на ветке отвечает через ~1 с в обоих
   случаях». Копия — это и есть «O(данные)», ветка — «O(метаданные)».

#### 11.21.2 Удаление ветки и возврат места (E.4 №2)

**Постановка** (`delete_reclaim.sh`). Образ 30 ГиБ на SSD с фикстурой 12,0 ГиБ (`main`). Ветка: Btrfs — `subvolume
snapshot`, XFS — `cp -a --reflink=always`, LVM thin — `lvcreate -s` + активация + монтирование. Чтобы удалению было
что освобождать, в ветке переписываем таблицы `ALTER TABLE … FORCE` (новая копия файла, своя, не общая с `main`):
0, 1 или все 8 таблиц (≈0 / 1,5 / 11,6 ГиБ своего места). Ветку чисто останавливаем, сбрасываем ФС и удаляем:
Btrfs — `btrfs subvolume delete`, XFS — `rm -rf`, thin — `lvremove`. Меряем три момента от начала удаления:
вернулся вызов; место видно свободным во **внутренней** ФС (`df` раз в 50 мс; для thin — `data_percent` пула);
Btrfs-чистильщик закончил (`btrfs subvolume sync`). Внешний образ на ext4 при этом не сжимается — это не
меряем. 3 прогона на точку.

| ФС | переписано | своё место ветки | вызов удаления, мс | место свободно через, мс | чистильщик закончил, мс |
|---|---|---:|---:|---:|---:|
| Btrfs | 0 таблиц | 0 | 2 | — (нечего) | 31 018 [16 016–31 018] |
| | 1 таблица | 1,52 ГиБ | 32 [30–39] | **31 493** [31 173–32 254] | 31 501 |
| | 8 таблиц | 11,6 ГиБ | 13 [8–14] | **31 950** [31 216–60 246] | 31 958 |
| XFS | 0 | 0 | 8 [6–10] | — | 43 |
| | 1 | 1,52 ГиБ | 11 [8–12] | **18** [14–18] | 41 |
| | 8 | 11,5 ГиБ | 11 [10–17] | **18** [16–25] | 66 |
| LVM thin | 0 | 0 | 121 [117–133] | — | — |
| | 1 | 1,65 ГиБ | 130 [110–146] | **219** [202–251] | — |
| | 8 | 11,8 ГиБ | 187 [177–204] | **268** [263–307] | — |

Для thin «место свободно» — это опрос `lvs` (≈80 мс на вызов), так что 0,2–0,3 с — в основном цена опроса.

**Что это значит.**

1. **Удалить ветку — мгновенно на всех трёх** (единицы–десятки мс, thin ≈0,1–0,2 с): вызов не зависит от
   того, сколько ветка успела написать.
2. **Но Btrfs отдаёт место не сразу, а со следующим коммитом транзакции** (по умолчанию Btrfs коммитит раз в
   30 с), **независимо от объёма** (1,5 и 11,6 ГиБ — одинаково). Здесь всякий раз ~31 с (один раз 60 с), потому
   что перед удалением мы делали `sync`, а он запускает 30-секундный отсчёт заново; в общем случае задержка —
   от 0 до ~30 с, смотря когда был последний коммит (удаления копий в §11.21.1 — 1–30 с). До этого `df`
   показывает старое занятое место. XFS и thin возвращают место сразу (десятки мс). Для агента, который
   создаёт и удаляет ветки быстрее, чем раз в 30 с на почти полном диске, это значит: свободное место «отстаёт»
   на полминуты, и при нехватке места новую ветку надо ждать (`btrfs subvolume sync`) или удалять с
   `--commit-after`. Ровно это и предупреждает документация Btrfs: очистка подтома асинхронна.
3. В первой серии (полная копия, §11.21.1) то же видно и на удалении полностью своих копий 1–12 ГиБ:
   `subvolume sync` 3–30 с, шагом 1 с (команда опрашивает раз в секунду).
4. Сама «стоимость» удаления не растёт с размером ветки: XFS 18 мс что для 1,5, что для 11,5 ГиБ; Btrfs чистит
   экстенты в фоне. Узкое место — не удаление, а запись в ветку: переписать 1,5 ГиБ (`ALTER … FORCE`) стоило
   42 с на Btrfs, 82 с на XFS, 102 с на thin (ext4); все 8 таблиц — 10,5 / 11,6 / 15,2 мин.

Чего не меряли: k одновременных удалений; удаление на почти заполненной ФС; освобождение во внешнем образе
(для этого нужен `discard`/`fstrim`, у нас образы не сжимаются).

#### 11.21.3 Ветка от ветки: глубина 1, 2, 8, 32 (E.4 №6)

**Постановка** (`depth_chain.sh`, механизм без `branchctl`; плюс `bctl_series.sh chain` — то же через `branchctl`).
Фикстура 1,02 ГиБ (8 × 410 тыс. строк) в образе 8 ГиБ. Уровень 0 — копия фикстуры. Уровень `d` создаётся из
уровня `d−1` (родитель уже чисто остановлен): Btrfs — `subvolume snapshot`, XFS — `cp -a --reflink=always`,
LVM thin — `lvcreate -s` от thin-LV родителя + активация + монтирование. На каждом уровне: старт mariadbd
(пул 64 МиБ), запись маркера уровня в `chain.t` и `UPDATE … SET k = k + 1` по 10 000 строк одной из таблиц
(по кругу), полный проход по `sbtest1`, 3 с `oltp_point_select`, стоп. Проверки: маркеры 0..d все на месте и
лишних нет (каждый уровень); суммы `k` всех 8 таблиц равны базе + 10 000 × число уровней, которые эту таблицу
меняли, и `CHECK TABLE` всех таблиц (на глубине 1, 2, 8, 32); в конце — корень цепочки не видит ни одного
изменения потомков. По 3 цепочки на ФС.

| ФС | глубина | создать уровень, мс | старт до `SELECT 1`, мс | полный проход `sbtest1`, мс | point select, мс | занято, МиБ |
|---|---:|---:|---:|---:|---:|---:|
| Btrfs | 1 | 14 [11–28] | 452 | 134 | 0,04 | 1077 |
| | 2 | 13 [13–17] | 656 | 175 | 0,04 | 1094 |
| | 8 | 14 [13–14] | 318 | 213 | 0,04 | 1193 |
| | 32 | **16** [15–16] | 460 | 238 | 0,04 | 1560 |
| XFS reflink | 1 | 30 [30–97] | 763 | 172 | 0,04 | 1245 |
| | 2 | 38 [37–56] | 547 | 145 | 0,04 | 1262 |
| | 8 | 76 [74–105] | 454 | 195 | 0,04 | 1362 |
| | 32 | **112** [109–207] | 906 | 243 | 0,04 | 1767 |
| LVM thin | 1 | 331 [327–1275] | 434 | 243 | 0,04 | 1146 |
| | 2 | 339 [327–414] | 886 | 303 | 0,04 | 1210 |
| | 8 | 418 [277–605] | 410 | 264 | 0,04 | 1321 |
| | 32 | **336** [325–463] | 641 | 238 | 0,04 | 1765 |

(медианы 3 цепочек, в скобках min–max; «занято» — внутренняя ФС или пул thin, вместе с базой 1,02 ГиБ.)

**Функционально ничего не ломается:** 9 цепочек по 32 уровня, все проверки прошли на всех трёх ФС (маркеры
на каждом уровне, суммы и `CHECK TABLE` на 1/2/8/32), корень изолирован. RSS mariadbd на любой глубине
одинаков (175–186 МиБ).

**Как растёт цена:**

1. **Btrfs — не растёт:** снапшот 13–22 мс на любой глубине; место — +~15 МиБ на уровень (ровно то, что
   уровень записал).
2. **XFS reflink — растёт с глубиной:** 30 → 38 → 76 → 112 мс (×3,7 к глубине 32; к 16-й уже 105 мс, дальше
   почти плато). Вероятная причина — число экстентов: каждая запись в ветке дробит общие экстенты, а
   reflink-копия платит за каждый экстент каждого файла. Экстенты мы не считали — это гипотеза.
3. **LVM thin — не растёт:** 0,33–0,42 с на любой глубине (почти всё — активация и `udevadm settle`, §11.10).
4. Чтение: point select 0,04 мс на любой глубине у всех; полный проход по таблице на глубине 32 на Btrfs и XFS
   на 40–80 % дольше, чем на глубине 1 (0,13 → 0,24 с; разброс большой), на thin — без изменений. Похоже на
   фрагментацию CoW-записью, но точнее не меряли.
5. Старт ветки (0,3–0,9 с) от глубины не зависит — это шум старта mariadbd.

**Через `branchctl`** (Btrfs, 13.2.2, 3 цепочки, `branch create --from <предыдущая ветка>`, offline):
3 цепочки по 32 уровня, все 96 вызовов прошли, все проверки тоже (маркеры на каждом уровне, суммы и
`CHECK TABLE` на 1/2/8/32). `branch create --from` с работающим родителем идёт offline: остановить родителя,
снапшот, поднять родителя, поднять ветку.

| глубина | `branch create`, мс | из них стоп + снапшот + рестарт родителя, мс | RSS ветки, МиБ |
|---:|---:|---:|---:|
| 1 | 1693 [1566–1774] | 1101 [1048–1133] | 176 |
| 2 | 1589 [1185–2086] | 733 [691–848] | 188 |
| 8 | 2855 [1989–3236] | 2139 [1173–2377] | 183 |
| 16 | 2971 [1703–3743] | 2272 [884–2892] | 187 |
| 32 | 2842 [2313–3287] | 1637 [1489–2322] | 175 |

Снапшот внутри от глубины не зависит (13–22 мс, таблица выше); рост с ~1,6 до ~2,8 с к глубине 8 и дальше
плато — это стоп и старт серверов (каждый уровень пишет одинаково, так что дело не в объёме грязных
данных; причину роста не разбирали, разброс большой). Место — ≈42 МиБ на уровень против ≈15 МиБ без `branchctl`; почему больше, не разбирали
(вероятно, служебные файлы InnoDB, которые сервер переписывает при каждом рестарте родителя).

#### 11.21.4 Гонка `is_alive` в `branchctl`: причина, исправление, проверка

**Что происходило.** Под записью `branchctl stop`, offline-`snapshot` и `branch create` изредка падали с
`branchctl: No such file or directory (os error 2)`; экземпляр оставался с записанным PID, и дальше нужен был
ручной `start`.

**Почему.** Когда mariadbd завершается, ядро сначала отбирает у процесса память (`mm`), а зомби он становится
позже. В этом окне `readlink /proc/PID/exe` отвечает `ENOENT`, а `cmdline` читается пустым. `is_alive`
проверял именно эти файлы, получал ошибку и отдавал её наверх: процесс ещё жив (не зомби), значит, «ошибка
проверки». Прямой опыт (`exitwin.py`, процесс с 1 ГиБ памяти выходит, пять повторов): в каждом выходе 17–30
чтений подряд видят `exe` = `ENOENT` при состоянии `R` и выставленном флаге ядра `PF_EXITING`. (Одно
чтение в опыте увидело `ENOENT` без флага — опыт читает `stat` до `exe`, и процесс начал выходить между
ними. В `is_alive` порядок обратный: сначала проверка, потом `stat`, а `PF_EXITING` назад не снимается.)

**Исправление** (локальная ветка `local-is-alive-race` в `mdb-branching-localfix`, коммит `17e92f9`,
никуда не отправлено; дифф — `bench/branching/mdb-branching-is-alive-race.patch`). Если проверка
`exe`/`cmdline` не прошла, но PID и время старта совпадают, а в `/proc/PID/stat` стоит `PF_EXITING`, — процесс
считается **живым**. Вызывающий код (`stop` опрашивает раз в 100 мс) просто ждёт, пока он станет зомби или
исчезнет. Личность процесса по-прежнему держится на паре PID + время старта, поэтому чужой процесс так не
пропустить.

**Чем это лучше прошлого патча** (15.12, при `NotFound` возвращать `Ok(false)`): тот объявлял сервер
мёртвым, пока он ещё выходит и держит файлы. `stop` возвращался раньше, а сразу следующий `start` мог
наткнуться на ещё живой процесс («runtime already references live PID») или на занятые файлы InnoDB.
К тому же пустой `cmdline` давал не `NotFound`, а «unrelated arguments», и прошлый патч его не ловил.
Серия 10 ГиБ в §11.19 шла с прошлым патчем.

**Проверка** (`BCTL_LAB=/var/tmp/e4bc BCTL_BIN=<бинарь> bctl_series.sh stress --cycles <50–60> --tag <метка>`,
после `init` в той же лаборатории). Лаборатория 13.2.2 на NVMe, 1,24 ГБ данных, нагрузка — 8 сессий, которые без пауз пишут
транзакции (переподключаются после рестарта). Цикл — offline `branchctl snapshot` (стоп → снапшот →
старт). Блоки по 50–60 циклов, исходный и исправленный бинарь по очереди:

| бинарь | циклов | падений `ENOENT` |
|---|---:|---:|
| `master` (`c0eb83a`) | 260 | **11** (2 / 3 / 2 / 2 / 2 по блокам; 4,2 %) |
| исправленный (`17e92f9`) | 260 | **0** |

Других ошибок не было; после каждого падения `start main` поднимал источник. Вероятность получить 0 из
260 при прежних 4,2 % — около 10⁻⁵, то есть исправление работает, а не повезло.

#### 11.21.5 Одновременное создание k веток (E.4 №7)

**`branchctl` параллельно не создаёт.** Лаборатория держит эксклюзивную неблокирующую блокировку
(`try_lock` на файле `lock`). При k одновременных `branch create` в каждой из 15 серий (k = 1, 2, 4, 8, 16, по
3 раза) **ровно один вызов прошёл**, остальные 78 упали за 1–3 мс с
`lab is busy or cannot be locked: lock acquisition failed because the operation would block`. Повторять вызов
агент должен сам — ожидания в инструменте нет.

**Механизм параллельно — работает** (`concurrent_raw.sh`). Из одного снимка базы 1,02 ГиБ одновременно k
заданий: создать ветку (Btrfs-снапшот / reflink-копия / thin-снапшот) и поднять на ней mariadbd (пул 64 МиБ) до
`SELECT 1`. Время до готовности **всех** k (медиана 3 прогонов) и цена одной ветки внутри:

| k | Btrfs: все готовы, мс | Btrfs: снапшот одного, мс | XFS: все готовы, мс | XFS: копия одного, мс | thin: все готовы, мс | thin: снапшот одного, мс | RSS всех, МиБ |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 762 | 28 | 677 | 29 | 900 | 400 | 164 |
| 2 | 875 | 24 | 502 | 30 | 1386 | 471 | 329 |
| 4 | 1039 | 36 | 900 | 34 | 1611 | 663 | 662 |
| 8 | 1577 | 72 [19–232] | 1106 | 50 | 2741 | 1274 | 1321 |
| 16 | **2168** | 208 [18–864] | **1911** | 108 | **4820** | 2532 | 2654 |

Ни одного сбоя (93 ветки на каждую ФС). 16 веток готовы за 2,2 с (Btrfs) / 1,9 с (XFS) — против «до 30 с при
15 одновременных» у DBLab (E.3). Растёт не механизм, а старт 16 серверов сразу (готовность одного — до
1,0–1,5 с медианы). У LVM thin команды `lvm` сериализуются на блокировке группы томов: снапшот одной ветки при
k = 16 — уже 2,5 с, и всё вместе — 4,8 с. Память — ~165 МиБ на ветку при пуле 64 МиБ: 16 веток ≈ 2,6 ГиБ.

**Через `branchctl` очередью** (обёртка `flock` на отдельном файле, k вызовов стартуют разом, ветки остаются
жить до конца серии):

| k | offline: один вызов, мс | offline: все k готовы, мс | online: один вызов, мс | online: все k готовы, мс | RSS всех веток, МиБ |
|---:|---:|---:|---:|---:|---:|
| 1 | 1467 | 1476 | 936 | 945 | 120 |
| 2 | 1414 | 2788 | 1119 | 2142 | 239 |
| 4 | 1636 | 6334 | 835 | 3812 | 477 |
| 8 | 1518 | 13 141 | 922 | 7614 | 953 |
| 16 | 1530 | **25 655** | 932 | **15 260** | 1908 |

(Медианы 3 серий; лаборатория 13.2.2 на SSD, 1,24 ГБ данных, исправленный бинарь.) Ни одного сбоя: 93 вызова в
каждом режиме. Очередь делает ровно то, что обещает: вызовы идут по одному, каждый за 0,9 с (online) или 1,5 с
(offline), и время до готовности всех k растёт линейно — 16 веток ≈ 15 с online и ≈ 26 с offline. Это уже
порядок DBLab (до 30 с при 15 одновременных). Окно блокировки коммитов в online — 127–173 мс (медиана 148),
ожидание блокировки 0 мс в 92 из 93. Память — ≈120 МиБ на ветку `branchctl` (пул 64 МиБ).

**Вывод.** Сам механизм параллелится хорошо: 16 Btrfs-веток готовы за 2,2 с. Узкое место — `branchctl`:
эксклюзивная блокировка лаборатории на весь вызов, включая старт сервера ветки (большая часть из 0,9 с online: окно блокировки коммитов — 0,15 с).
Если держать блокировку только на снапшот и запись реестра, а сервер поднимать вне неё, 16 веток стали бы
ближе к 2–3 с. Это предложение для `branchctl`, мы его не делали.

#### 11.21.6 Целостность ветки из online-снимка (E.4 №4)

**Вопрос.** §11.19 показал только, что ветка из online-снимка стартует. Скептик спросит: а данные в ней те же,
что были в источнике в момент снимка? Сравнить «потом» напрямую нельзя — источник продолжает писать. Поэтому
момент снимка зашит в саму нагрузку.

**Постановка** (`bctl_series.sh integrity`, лаборатория `branchctl` на 13.2.2, собранной заново из ветки `13.2`,
коммит `9479e9d9`; данные 1,24 ГБ: 8 × 570 тыс. строк sysbench).

- Таблицы sysbench во время опыта **не пишутся**: их `CHECKSUM TABLE` на ветке обязан совпасть с источником.
- Нагрузка — 4 сессии без пауз, каждая в цикле делает транзакцию: строка в журнал `ledger.l (w, n, a, b, x)`
  с номером `n` = 1, 2, 3… своей сессии и перевод `x` со счёта `a` на счёт `b` в `ledger.acct` (100 счетов
  по 1000, сумма 100 000). Коммит на каждую транзакцию, `innodb_flush_log_at_trx_commit=1`.
- Через 8 с после старта нагрузки читаем на источнике «до» — максимальный `n` каждой сессии, затем
  `branchctl branch create --online`, сразу после него — «после».

**Что проверяем на ветке:**

1. у каждой сессии записи идут сплошь `1..N`, без дыр (`COUNT = MAX`, `MIN = 1`) — нет потерянных и
   «половинных» коммитов;
2. `до ≤ N ≤ после` для каждой сессии — снимок взят внутри окна команды;
3. сумма счетов = 100 000, и баланс каждого счёта = 1000 + сумма его переводов из журнала ветки —
   журнал и переводы одной транзакции либо оба есть, либо обоих нет;
4. хеш журнала ветки (`SUM(CRC32(...))` по всем строкам) = хешу строк источника с `n ≤ N` своей сессии —
   это и есть «источник в момент снимка»;
5. `CHECKSUM TABLE` восьми таблиц sysbench = источнику; `CHECK TABLE` всех таблиц — `OK`.

Контроль — то же самое offline (источник останавливается, сессии обрываются). Запуск:
`BCTL_LAB=/var/tmp/e4bc bctl_series.sh integrity --mode online|offline --runs 3` (исправленный `branchctl`);
наивный параллельный вызов из §11.21.5 — `bctl_series.sh parallel` в той же лаборатории, очередь —
`bctl_series.sh queued --mode offline|online --tag 2` на SSD.

**Результат: 3 из 3 online и 3 из 3 offline — все пять проверок прошли.**

| режим | прогон | команда, мс | `lock_held`, мс | сессия 1: до / ветка / после | откатано при восстановлении |
|---|---:|---:|---:|---|---:|
| online | 1 | 2495 | 153 | 63 632 / 64 216 / 78 786 | 2 транзакции |
| online | 2 | 2114 | 156 | 238 672 / 238 672 / 250 426 | 2 |
| online | 3 | 1344 | 127 | 418 419 / 419 794 / 427 839 | 2 |
| offline | 1–3 | 2002–3332 | — | ветка = после (сессии оборваны стопом) | — |

Ветка из online-снимка проходит обычное восстановление InnoDB после сбоя («Recovering after a crash using
tc.log») и откатывает транзакции, которые в момент снимка были не закоммичены (по 2 на прогон). После этого её данные **совпадают с закоммиченным состоянием источника на
момент снимка**: ни одной потерянной, лишней или половинной транзакции.

**Оговорки.** Лаборатория для этого опыта стояла на NVMe (`/var/tmp`), а не на SATA SSD: это проверка
правильности, не замер скорости (поэтому `lock_held` 127–156 мс меньше, чем 0,18–0,43 с в §11.19). Пишущих
сессий 4, данные 1,24 ГБ, n = 3. Мы проверяем закоммиченное состояние, а не «падение питания»: снимок
Btrfs атомарен, и это тот же сценарий, что «процесс убили», а не «пропал диск».

#### 11.21.7 Итог для поста

- **Копия против ветки:** копия данных растёт с объёмом (1 ГиБ — 2,2 с, 47 ГиБ — 3 мин, 2–6 с/ГБ на SATA SSD), Btrfs-снапшот — 16–24 мс на любом объёме; mariabackup без остановки источника — те же минуты.
- **Удаление:** ветку удалить можно за миллисекунды, но на Btrfs место вернётся только через время до ~30 с; если
  агент часто создаёт и удаляет ветки на почти полном диске, это надо учесть (`btrfs subvolume sync` или
  `--commit-after`).
- **Ветка от ветки:** до глубины 32 ничего не ломается ни на одном механизме; Btrfs и thin от глубины не
  дорожают, XFS reflink дорожает (30 → 112 мс).
- **Параллельно:** сам CoW выдерживает 16 одновременных веток за ~2 с; `branchctl` сейчас пропускает их по одному
  (16 веток — 15 с online). Это свойство инструмента, а не MariaDB и не ФС.
- **Целостность:** ветка из online-снимка — ровно закоммиченное состояние источника на момент снимка.
- **Гонка `is_alive`** найдена, объяснена и исправлена локально (0/260 против 11/260); upstream не отправляли.

Как повторить: `sudo bash bench/branching/run_e4_all.sh` (нужны `/mnt/branch-ssd`, фикстуры в
`/var/tmp/branch-fixture` из `build_scaled_fixture.sh`, префикс 13.2.2 из `build_mariadb_13_2.sh`, скопированный
в `/mnt/branch-ssd/mariadb-13.2.2`, и исправленный `branchctl`; после замеров всё это удалено;
переменная `ONLY` выбирает шаги), затем `python3 bench/branching/summarize_e4.py bench/branching/artifacts/e4`.

## Приложение A. Шпаргалка команд

```bash
# 1. Btrfs-лаборатория и проверка
sudo "$BIN" --root "$LAB" init --size-mib $(( S * 1024 + 1024 )) \
  --server "$MDB/bin/mariadbd" --install-db "$MDB/bin/mariadb-install-db" \
  --client "$MDB/bin/mariadb" --user mysql
sudo "$BIN" --root "$LAB" status

# 2. XFS-образ
sudo fallocate -l $(( (S + 2) * 1024 * 1024 * 1024 )) "$IMG"
sudo mkfs.xfs -f -L "bb${S}g" "$IMG"
export LOOP=$(sudo losetup --find --show --nooverlap "$IMG")
sudo mount -t xfs -o noatime,nodiratime "$LOOP" "$XROOT/mnt"
sudo xfs_info "$XROOT/mnt" | tr ',' '\n' | grep reflink

# 3. Ветка через branchctl (offline) и её готовность
sudo "$BIN" --root "$LAB" branch create b1 --from main
sudo "$BIN" --root "$LAB" list | jq '.instances.b1'

# 4. Ветка на XFS (offline, руками)
sudo -u mysql -- "$MDB/bin/mariadb-admin" --socket="$XROOT/run/main/server.sock" --user=mysql shutdown
sudo cp -a --reflink=always "$XROOT/mnt/main" "$XROOT/mnt/branches/b1"
mk_cnf b1 "$XROOT/mnt/branches/b1" "$XROOT/run/b1"
sudo "$MDB/bin/mariadbd" --defaults-file="$XROOT/run/b1/server.cnf" --user=mysql &

# 5. Место
sudo btrfs filesystem usage -b "$LAB/fs" | sed -n '1,12p'
sudo btrfs filesystem du -s "$LAB/fs/instances/bg1"
df -B1 "$XROOT/mnt"

# 6. Уборка
sudo "$BIN" --root "$LAB" unmount && sudo rm -rf "$BR/${S}g/btrfs"
sudo umount "$XROOT/mnt" && sudo losetup -d "$LOOP" && sudo rm -f "$IMG"
```

## Приложение B. Как это ложится на `bench/branching`

Харнесс для этой задачи **уже написан** и лежит в `bench/branching/` (README, `check_env.sh`,
`prepare_fs.sh`, `run_branch_bench.sh`, `measure.py`, `summarize.py`, `dry_run.sh`,
`lib/common.sh`, `tests/smoke.sh`). План не предлагает второй харнесс — он описывает, что этот
харнесс должен мерить и где у него дыры. Соответствие:

| Метрика плана | Что уже есть в харнессе | Чего не хватает |
|---|---|---|
| **M1** снапшот | фаза `snapshot`: `snapshot_cmd_ms` (wall clock вокруг `branchctl snapshot`) | отдельного «только `btrfs subvolume snapshot`» и «snapshot + `sync`» нет; добавить двумя метриками в ту же фазу |
| **M2** готовность ветки | фазы `branch` (`branch_cmd_ms`) и `startup` (`branch_stop_ms`, `branch_start_ms`) | нет разложения «клон → ready» и нет handshake-поллинга (сейчас опрос сокета раз в 100 мс); добавить `measure.py watch`/`ready` |
| **M3** прирост места | фазы `after-snapshot`, `after-branch`, `after-write`, `space_*` из `btrfs filesystem du -s --raw` | нет фиксированного объёма записей (1 ГиБ) и контрольной ветки без записей; сейчас пишет sysbench `--write-seconds`, это не нормируется на ГиБ |
| **M4** деградация | фаза `write`: `write_branch_tps` против `write_baseline_tps` → `write_slowdown_pct` | это «ветка медленнее источника», а не «источник просел в момент снапшота»; второго вопроса (p95 в окне снапшота под нагрузкой) нет |
| **M5** простой | `snapshot_downtime_ms`, `branch_downtime_ms` (опрос сокета) | ок, плюс нужен `offline-under-load` вариант |
| BACKUP STAGE | фаза `backup-stage` в `measure.py` (`*_start_ms`, `*_block_commit_ms`, `*_end_ms`, `backup_stage_supported`) | ок — это ровно §5.10, вне пяти метрик |

**Главная дыра — XFS.** В харнессе `--fs xfs` означает «внешняя ФС образа» (`prepare_fs.sh:48`),
внутри всё равно Btrfs, и `reflink` в `run_branch_bench.sh` не встречается вообще (15.12 XFS-reflink вынесен в отдельный `run_xfs_branch.sh`, §11.7–11.8). То есть ячейка
`xfs` сейчас отвечает на вопрос «как влияет ext4-vs-XFS под образом», а не «сколько стоит
XFS-ветка через `cp --reflink`». Это разные метрики, и подменять одну другой нельзя (§3.3).

Что добавить в харнесс, чтобы закрыть бриф:

1. `--branch-method btrfs|reflink` для `run_branch_bench.sh`: при `reflink` датадир живёт прямо
   в XFS-образе (`mnt/<fs>-<size>g/xfs/main`), клон — `cp -a --reflink=always`, старт — `mariadbd`
   с тем же `server.cnf`, что генерирует `branchctl` (§5.4, §5.7);
2. `measure.py ready` — AF_UNIX handshake + `SELECT 1` (§5.5), вместо опроса раз в 100 мс;
3. `measure.py snapshot-raw` — два таймера: `btrfs subvolume snapshot` и `+ btrfs filesystem sync`;
4. `measure.py space-delta` — контрольная ветка без записей + ветка с фиксированными 1 ГиБ записей (§5.8);
5. `measure.py stall` — sysbench-окно вокруг снапшота (p95/p99/max) для второго вопроса M4 (§5.9).

Требования к коду остаются прежние (ревью харнесса): `set -euo pipefail`,
идемпотентность, `flock`, никаких захардкоженных путей, все параметры — в `meta.env`,
ни одного шага, который молча продолжает после ошибки.

## Приложение C. Что помечено «проверить»

> 14.12, журнал разведки. Большая часть ниже проверена в §11.8–11.15; оставлено как история.

Список собран, чтобы ничего не потерялось до старта: это места, где план опирается на разведку,
а не на проверенный факт.

| # | Что проверить | Где в плане | Как проверить |
|---|---|---|---|
| 1 | какие пакеты MariaDB стоят на хосте (или их нет) | §4.4 | `which mariadbd mariadb-install-db`, `dpkg -l \| grep -i mariadb` |
| 2 | тарбол 13.2.1 запускается на Ubuntu 26.10 (`ldd`) | §4.4 | `ldd /opt/mariadb-13.2.1/bin/mariadbd` |
| 3 | тарбол содержит `mariadb-install-db` и клиент | §4.4 | `ls /opt/mariadb-13.2.1/bin` |
| 4 | пользователь `mysql` существует и подходит | §4.4, §8.2 | `id mysql` |
| 5 | профили Btrfs по умолчанию (metadata DUP) | §3.1 | `btrfs filesystem df <mnt>` |
| 6 | `xfs_info` показывает `reflink=1` | §5.3 | `xfs_info` |
| 7 | движок `sequence` (`seq_1_to_N`) доступен | §5.4 | `SELECT COUNT(*) FROM seq_1_to_10` |
| 8 | `RANDOM_BYTES` есть и принимает 1024 | §5.4 | `SELECT LENGTH(RANDOM_BYTES(1024))` |
| 9 | `filefrag -v` показывает флаг shared | §3.2, §5.8 | `filefrag -v` на разделяемом файле |
| 10 | `drop_caches`/PSI присутствуют | §5.1, §6.5 | `ls /proc/pressure`, `ls /proc/sys/vm/drop_caches` |
| 11 | свободное место и LVM (для 100 ГБ) | §2.2, §8.1 | `df -hB1`, `vgs`, `lvs -o +data_percent` |
| 12 | на хосте нет системного `mariadbd` (порт/сокет) | §5.1 | `systemctl is-active mariadb`, `ss -ltnp` |
| 13 | `sysbench` на хосте той же версии, что в стенде | §8.3 | `sysbench --version` |
| 14 | `cargo`/`rustc` ≥ 1.89 и `cc` есть | §4.3, §8.4 | `cargo --version`, `cc --version` |
| 15 | доступ к приватному репозиторию с homelab | §4.3 | `git ls-remote https://github.com/drrtuy/mdb-branching.git` |
| 16 | формат `iostat -xdm`/`mpstat` на этой версии sysstat | §5.12 | один пробный запуск на 5 с |

## Приложение D. Источники

**Инструмент** (приватный репозиторий, `master` @ `c0eb83a8`):

* `README.md` — команды, требования, ограничения, «Measurements … planned, not completed».
* `AGENTS.md` — контракт рантайма: root, loop, `/proc`, pidfd, MariaDB 13.2.2 для online (в нашем стенде — сборка ветки `13.2`).
* `BLOG_POST.md` — дизайн, 15 мс / 150 мс / 1,725 с из маленькой демонстрации, планы на 20/100 ГБ.
* `src/main.rs` — команды и проверки (`:216` версия для online, `:206` offline-строка, `:247` online-строка, `:361` лимит пути).
* `src/storage.rs` — `posix_fallocate` (`:97`), `mkfs.btrfs` (`:135`), loop (`:154`), mount (`:201`), snapshot+sync (`:224`).
* `src/server.rs` — `server.cnf` (`:143`), basedir (`:204`), старт (`:228`), `wait_ready` (`:527`).

**MariaDB:**

* BACKUP STAGE: <https://mariadb.com/docs/server/reference/sql-statements/administrative-sql-statements/backup-commands/backup-stage.md> — стадии, `BLOCK_COMMIT` блокирует коммиты, `END` освобождает.
* Storage Snapshots + BACKUP STAGE: <https://mariadb.com/docs/server/reference/sql-statements/administrative-sql-statements/backup-commands/storage-snapshots-and-backup-stage-commands.md> — последовательность для снапшотов.
* Релизы 13.2: <https://downloads.mariadb.org/rest-api/mariadb/13.2/> — `13.2.0` Preview (2026-09-23), `13.2.1` RC (2026-11-23), 13.2.2 нет как релиза; это версия ветки `13.2` (`VERSION` в `MariaDB/server`, `git clone --branch 13.2`).
* Тарбол: <https://archive.mariadb.org/mariadb-13.2.1/bintar-linux-systemd-x86_64/> — `mariadb-13.2.1-linux-systemd-x86_64.tar.gz`.
* `RANDOM_BYTES`: <https://mariadb.com/docs/server/reference/sql-functions/secondary-functions/encryption-hashing-and-compression-functions/random_bytes.md> — с 10.10.0, длина 1–1024.

**Файловые системы:**

* `btrfs-subvolume(8)`: <https://btrfs.readthedocs.io/en/stable/btrfs-subvolume.html> — снапшот как сабвольюм с общими extents.
* `btrfs-filesystem(8)`: <https://btrfs.readthedocs.io/en/stable/btrfs-filesystem.html> — `sync`, `usage`, `du` (exclusive/set-shared).
* `mkfs.xfs(8)`: <https://man7.org/linux/man-pages/man8/mkfs.xfs.8.html> — reflink включён по умолчанию.
* `cp(1)`: <https://man7.org/linux/man-pages/man1/cp.1.html> — `--reflink=always` падает, если CoW нет.

**Репозиторий `cdc-bench-infra`:**

* [bench.md](bench.md), §1.6 — паспорт прогона; §1.7 — «один прогон — не результат».
* [bench.md](bench.md), §6.3.2–6.3.5 — шум, парный дизайн, дисквалификация (использовано как шаблон §6).
* [bench.md](bench.md), §5.5 и §5.6 — разброс 5,5× на идентичных прогонах до починки харнесса
  и CV 8,6 % после неё; принятый дизайн — **парный** (A/B/A/B, минимум 5 пар, медиана разностей), а не «3–5 повторов одного прогона».
* [stand.md](stand.md), §1.1.4 — требования к хосту и то, что контекста `homelab` может не быть.
* `local/compose.yaml`, `local/images/mariadb/Dockerfile` — MariaDB 13.2.1 из `archive.mariadb.org`.


## Приложение E. Похожие системы и исследования (15.12)

Обзор литературы и практики, чтобы поставить наши числа (§11.16–11.20) в контекст. Исследование 15.12.2026,
только чтение. Статьи BranchBenchV2, Chronos и Branched-Database TDD прочитаны целиком; остальное — по отчётам
помощников, которые читали первоисточники, и отмечено «вендор» (заявление самого продукта, независимо не проверено)
или «сниппет» (видели только аннотацию). Что не удалось получить, перечислено в E.6.

### E.1 Карта подходов и числа

Слои ветвления (таксономия BranchBench/BranchBenchV2): том/ФС (Btrfs, XFS reflink, LVM thin, ZFS), страницы+лог
(Neon), движок (Dolt, prolly-деревья), метаданные таблиц (MatrixOne, SeekDB), запросный слой (Chronos, OrpheusDB).
`branchctl` — самый нижний слой: ветка = снапшот каталога данных + отдельный процесс mariadbd.

| Источник | Слой | Что сообщает |
|---|---|---|
| **BranchBench**, Columbia, arXiv [2604.17180](https://arxiv.org/abs/2604.17180), апрель 2026 (код: [db-fork](https://github.com/ElaineAng/db-fork)) | Neon, Dolt/Doltgres, Tiger, Xata, PG18, savepoints | Пять нагрузок: разработка ПО, воспроизведение сбоев, подготовка данных, MCTS, симуляции; схема CH-benCHmark, данные крошечные. Быстрый branch → чтения медленнее в 5–4000×; быстрые чтения → создание/переключение дороже в 25–1500×. Neon: не более 20 живых веток, в MCTS 25–348 шагов из 100–1000; Dolt: 170/1000 шагов MCTS, плато на 4 параллельных ветках; Xata и Tiger отсеяны по задержке создания. PG18 `file_copy` непригоден: источнику нужен ноль соединений. Метрики: время сценария, накладные расходы ветвления, место и скорость его возврата, задержка по операциям |
| **BranchBenchV2**, Columbia, arXiv [2612.09305](https://arxiv.org/abs/2612.09305), 6.12.2026 | 7 систем, 6 сценариев | Среди них PG18 `file_copy` на XFS-reflink — то есть наш класс решений. Метрики: корректность по эталону, время, worker-секунды отдельно на ветвление и на данные, место после прогона / после GC / после удаления. Коммит `file_copy` — клон каталога, фиксированные 180 КБ. Слияние 100 строк раздувает место ×36 (первое чтение страницы пишет hint-bit и копирует общие блоки — это свойство PostgreSQL, для InnoDB не проверено). Удаление ветки освобождает место, но до ×60 медленнее при росте числа коммитов. Chronos: создание ветки 30→80 мс при 1→128 веток. MatrixOne сериализует удаления: пачка из 16 — 37–68 с. Вывод: быстрое создание не предсказывает время сценария целиком. Нативные diff/merge только у Dolt/Doltgres; без них все шесть сценариев проходит один Dolt, с эмулированным merge — ещё Neon, MatrixOne и `file_copy` (merge на `file_copy` замедляется ×4 при росте базы ×8) |
| **Chronos**, MIT, arXiv [2609.14889](https://arxiv.org/abs/2609.14889), сентябрь 2026 | запросный слой поверх PG/SQLite/DuckDB/Qdrant | Ближайший аналог нашего подхода — их базовая линия **PG-clone-Btrfs** (база на ветку, снапшот Btrfs). Chronos создаёт ветки почти на три порядка быстрее и в 16,7× быстрее на MCTS, но Btrfs-клон проходит все пять workflow и «может сравняться или обогнать» его на запросах, потому что сохраняет родной путь чтения. Neon — не более 25 веток. Тест ФС: 16 файлов по 128 МиБ + запись 4 КиБ, ветка 0,86 мс (в 50× быстрее Btrfs). Топологии: spine, fanout, bushy, 1–128 веток |
| **Branched-Database TDD**, Berkeley/Databricks, arXiv [2612.12223](https://arxiv.org/abs/2612.12223), декабрь 2026 | Neon, Aurora, копия | Ветка считается созданной, когда обслуживает запрос. Neon 0,38–0,42 с при 20 МБ–256 ГБ; Aurora clone 353–461 с, не зависит от размера (поднимается compute); копирующая ветка (`CREATE DATABASE … TEMPLATE`) 8,5 → 2275 с, около 9 с/ГБ; фикстура с нуля 31 → 7265 с. Данные тестовой ветки выбрасываются, схема уходит вперёд миграциями |
| **Git4Data**, MatrixOrigin/Purdue, arXiv [2609.02106](https://arxiv.org/abs/2609.02106), сентябрь 2026 (вендор-статья) | метаданные таблиц | `DATA BRANCH CREATE/DIFF/MERGE` в SQL. TPC-H SF100: клон 0,20 с и 314 КБ против 114,6 с и 34 ГБ при копировании; diff 0,19–3,27 с, merge 0,35–16,1 с против 316–471 с на SQL. На BranchBench быстрее DoltDB в 8–18× по их таблице (software_dev 122–139 с против 1926–1939 с; MCTS 36–40 с против 410 с). Клон PG18 называют «effectively offline» |
| **PostgreSQL 18** `file_copy_method=clone` | ФС (reflink) | Клон 6 ГБ — **212 мс** против 67 с у WAL_LOG ([boringsql.com, 22.12.2025](https://boringsql.com/posts/instant-database-clones/)) |
| **Postgres.ai DBLab** ([doc](https://postgres.ai/docs/database-lab), вендор) | ZFS / LVM thin | 1 ТиБ ≈ 10 с; 10 ТиБ < 2 с для одного пользователя и до 30 с при 15 одновременных. [Issue 737](https://gitlab.com/postgres-ai/database-lab/-/issues/737): время «мгновенного» клона определяется рекурсивным `chown -R` по PGDATA, то есть растёт с числом файлов — тот же эффект, что наш XFS (§11.17, п. 3) |
| **Xata** ([блог](https://xata.io/blog/a-thousand-postgres-branches-for-1), вендор) | ZFS zvol + NVMe-oF | «Около 3 с независимо от размера»; ветка на 5 минут ≈ 0,001 $. Ближайший по духу аналог `branchctl` в мире Postgres |
| **MySQL Clone plugin** ([doc](https://dev.mysql.com/doc/refman/8.4/en/clone-plugin.html)) | физическая копия | O(данные), не CoW: 122 ГБ за 7 мин 47 с, против xtrabackup 24 мин и mysqldump 95 мин ([Mydbops](https://www.mydbops.com/blog/mysql-clone-plugin-speed-test), 2019, вендор-блог). Только InnoDB |
| Другие (только сниппеты) | — | [Agent-first data systems 2509.00997](https://arxiv.org/abs/2509.00997), [OrpheusDB](https://arxiv.org/abs/1703.02475), [Decibel](https://www.vldb.org/pvldb/vol9/p624-maddox.pdf), [GitLake 2607.08319](https://arxiv.org/abs/2607.08319) — контекст версионирования данных, в выводы не взяты |

Где мы стоим. Наш CoW-снапшот (Btrfs 18–36 мс, §11.16) того же порядка, что клоны уровня ФС у DBLab и PG18, и на
порядки быстрее копирующих веток (≈9 с/ГБ по TDD-статье; Clone plugin). Старт второй mariadbd (0,2–1,8 с) — аналог
«ветка обслуживает запрос» из BranchBenchV2/TDD; именно его надо сравнивать с задержкой создания у Neon (≈0,4 с).
Цифры, которых в прочитанном у вендоров нет: окно блокировки коммитов (у нас 0,18–0,43 с online, §11.19) и место на
ветку (≈12 МиБ). Вендоры редко публикуют p50/p99 с n, чтение сразу после ветки, время удаления и проверку
консистентности. Пробел литературы: в этих статьях ни одной работы про MariaDB/InnoDB на CoW — все ветки Postgres.

### E.2 Как ветки используют сегодня

Все масштабы ниже — заявления вендоров. Вариантов «веток в день» и типичной жизни ветки вендоры не публикуют;
честная формулировка для поста: порядок тысяч веток в неделю у отдельных клиентов.

- **Агенты создают базы.** Databricks про Neon: «более 80 % баз, созданных на Neon, создали агенты» ([пресс-релиз, 14.05.2025](https://www.databricks.com/company/newsroom/press-releases/databricks-agrees-acquire-neon-help-developers-deliver-ai-systems)). Это базы, не ветки, и данные 2025 года. Клиенты ([Neon](https://neon.com/use-cases/ai-agents)): Retool > 300 тыс. баз, Specific > 10 тыс., Zite — тысячи новых в день.
- **Ветка на агента и на PR.** Databricks ([Lakebase, 8.10.2026](https://www.databricks.com/blog/lakebase-and-agentic-sdlc-branching-databases-coding-agents)): git worktree + хук Claude Code, который создаёт ветку БД на агента — подача один в один как у Романа. В CI: ветка на открытие PR, миграции, удаление на закрытии ([Neon GitHub Action](https://neon.com/docs/guides/branching-github-actions), Supabase, Lakebase). Xata: у клиента Runner «тысячи веток в неделю», у Enginy ветка на каждую CI-сборку.
- **Время жизни и очистка.** [Neon](https://neon.com/docs/guides/branch-expiration): TTL до 30 дней, по умолчанию в консоли 1 день, примеры: CI 2–4 ч, фичи 1–7 дней. Supabase удаляет preview-ветку при закрытии PR. У каждого вендора есть TTL или авто-удаление.
- **Лимиты числа веток.** Neon: 10 (Free), 25 (Scale) включено, на agent-плане до 1000 ([цены](https://neon.com/pricing)). TiDB Cloud: 5 на организацию, создание «в пределах нескольких минут» ([doc](https://docs.pingcap.com/tidbcloud/branch-overview)). Aurora: 15 CoW-клонов на источник, дальше полная копия ([doc](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/Aurora.Managing.Clone.html)). Дорого растёт число веток и compute, не размер.
- **Данные и приватность.** Neon: статическая анонимизация при создании (beta) ([doc](https://neon.com/docs/workflows/data-anonymization)); Xata — ветки с анонимизированными прод-данными; Supabase и PlanetScale по умолчанию — ветки без данных (миграции + сид / только схема).
- **Не только ветки.** Neon сам [советует](https://neon.com/docs/ai/ai-database-versioning) для версионирования у app-builder'ов снапшот с откатом на месте.
- **MariaDB.** Публичного CoW-ветвления данных не нашли (не доказательство отсутствия). MCP-инструмент [sandbox-instances](https://mariadb.com/docs/tools/community/mariadb-ai-plugins/features/sandbox-instances.md) поднимает чистый mariadbd без копии данных; в [пресс-релизе от 4.11.2026](https://mariadb.com/newsroom/press-releases/mariadb-launches-into-the-agentic-era-with-an-agent-ready-platform-and-a-bold-new-brand/) ветвления нет. Документированный путь снимка — `BACKUP STAGE START → BLOCK_COMMIT → снапшот → END` ([doc](https://mariadb.com/docs/server/reference/sql-statements/administrative-sql-statements/backup-commands/storage-snapshots-and-backup-stage-commands.md)); ровно его использует наш `--online`.

### E.3 Что у нас уже измерено и чего не хватает

Сверка с §11.16–11.20 (после слияния). Уже закрыто, повторять не нужно: точка 1 ГиБ (§11.18); online-режим на 13.2.2
и окно блокировки 0,18–0,43 с против 4,0–7,2 с простоя offline (§11.19); первый снапшот после заливки ∝ грязным
данным (§11.20); ∝ число файлов на XFS и время удаления (§11.17, п. 3); TPS ветки Btrfs 188 против XFS 289; место на
ветку; деградация источника.

Не измерено (и чего ждёт публикация, к которой мы хотим быть сравнимы):

| Ось | Кто меряет | У нас |
|---|---|---|
| Полная копия как базовая линия (`cp -a`, mariabackup) на тех же данных | TDD-статья (≈9 с/ГБ), Mydbops | есть, 1–47 ГиБ (§11.21.1) |
| Удаление ветки и возврат места; Btrfs чистит подтом [асинхронно](https://btrfs.readthedocs.io/en/latest/Subvolumes.html) | BranchBenchV2 (время и место после удаления) | есть для Btrfs, XFS, LVM thin (§11.21.2); k одновременных удалений — нет |
| Много живых веток (1→128), память и порты на ветку | BranchBenchV2, Chronos (топологии) | нет; `branchctl` поднимает mariadbd с пулом 64 МиБ на ветку (§11.17) |
| Ветка от ветки, глубина, формы дерева | BranchBench, Chronos | глубина 1–32 есть (§11.21.3); формы дерева — нет |
| Чтение/запись на ветке сразу после создания, фрагментация CoW после записей | BranchBenchV2, TDD (+13 % на первом касании) | `write_slowdown_pct` непригоден; нет аналога |
| Конкурентное создание k веток | DBLab (до 30 с при 15 одновременных) | k = 1…16 есть (§11.21.5); гонка `ENOENT` исправлена локально (§11.21.4) |
| Целостность ветки из online-снимка (`CHECKSUM TABLE` против источника) | вопрос скептика | сверено, 3/3 online и 3/3 offline (§11.21.6) |
| p50/p95/p99, n ≥ 30 | BranchBenchV2 берёт медиану 10 прогонов | n = 3 |
| Холодный кэш, NVMe против SATA, offline-стоп с большим пулом | — | §11.17 «чего не знаем» |
| Сквозной сценарий (MCTS, 1000 коротких веток) | BranchBench, Chronos | нет |
| Время diff между ветками | системы с merge | нет |

Что нужно, чтобы наши числа были сопоставимы: (1) называть их так, как называют другие — снапшот (18–36 мс),
«ветка обслуживает запрос» (старт до `SELECT 1`, 0,2–1,8 с) и сквозное `branch create` (1,4–2,5 с);
(2) говорить прямо: источник не простаивает только в online-режиме, а окно блокировки (сотни мс)
включает `btrfs filesystem sync`; (3) заявлять объём данных (до 47 ГиБ), а не размер образа (100 ГиБ);
(4) показывать рядом полную копию как O(данные) и снапшот как O(метаданные);
(5) всегда указывать n, носитель и load (§11.19, оговорки).

Чего пользователи ждут от ветки: создание за секунды (Neon ≈ 0,4 с, Xata ≈ 3 с, DBLab 10 с–30 с); изоляция «ветка на агента»;
TTL и авто-очистка; анонимизация данных; ветка на PR. Merge данных в этом списке нет (E.5).

### E.4 Предложения (до 10, по убыванию пользы; уже измеренное выброшено)

| № | Что | Зачем | Трудоёмкость |
|---|---|---|---|
| 1 | **Базовая линия «полная копия»**: `cp -a` и mariabackup на 1/10/47 ГиБ рядом со снапшотом | Самое наглядное число для поста: O(данные) против O(метаданные); сопоставимо с ≈9 с/ГБ из TDD-статьи | S |
| 2 | **Удаление ветки и возврат места**: `btrfs subvolume delete` + `btrfs subvolume sync`, `lvremove`, `rm -r` на XFS; время вызова и время до освобождения места; k одновременных удалений | Асинхронная очистка Btrfs может испортить «ветка за секунду»; BranchBenchV2 меряет это отдельной осью | S |
| 3 | **N живых веток (1→128)**: задержка создания от N, RSS каждого mariadbd, порты, минимальный пул | Реальный потолок числа веток для агентов; у вендоров лимиты 5–25 (1000 на спец-плане). Ветка у нас — живой процесс, не scale-to-zero | M |
| 4 | **Целостность online-ветки**: online-снимок под записью → старт ветки → `CHECKSUM TABLE`/сверка с источником на момент снимка; повтор для offline | Закрывает вопрос скептика к §11.19, п. 4: пока доказано только «стартует» | M |
| 5 | **Чтение/запись сразу после создания и после N записей**: sysbench на ветке против источника на Btrfs, XFS-reflink, thin; дополнительно `nodatacow`; фрагментация после серии веток | Заменяет негодный `write_slowdown_pct`. Первичных исследований InnoDB на Btrfs/ZFS/reflink мы не нашли — это открытый риск; [Percona](https://www.percona.com/blog/mysql-zfs-performance-update/) нашла ZFS сопоставимой с ext4 для MySQL TPC-C | M |
| 6 | **Ветка от ветки и формы дерева**: глубина 1, 2, 8, 32; spine, fanout, bushy | Есть у BranchBench и Chronos; для агентов (MCTS) — основной сценарий | S–M |
| 7 | **Конкурентное создание k веток (k = 1…16)** вместе с починкой гонки `is_alive` (§11.20) | Агенты будут ветвить параллельно; DBLab показывает деградацию до 30 с | S |
| 8 | **Статистика**: n ≥ 30 на ключевые числа, p50/p95/p99 | Скептики; BranchBenchV2 даёт медиану 10 прогонов | S |
| 9 | **TTL/авто-удаление и хук маскирования** в `branchctl` (маскирование стоит O(строк)); выставить предел числа веток | То, что ждут от ветки (E.2): TTL у всех вендоров, анонимизация у Neon и Xata | M |
| 10 | **Сквозной сценарий в духе BranchBench** (1000 плоских коротких веток; MCTS): время сценария и место | Единственный способ встать в таблицу статей напрямую; Dolt говорит по MySQL-протоколу, адаптер для MariaDB реалистичен, но код [db-fork](https://github.com/ElaineAng/db-fork) заточен под другие системы и мы его не смотрели | L |

Отдельно (в десятку не входит): экспорт построчного diff между ветками (E.5), трудоёмкость L.

**Статус на 16.12:** закрыты №1, 2, 4, 7 и №6 в части глубины (цепочка до 32; формы дерева spine/fanout/bushy
не мерили) — §11.21. Из №2 не сделаны k одновременных удалений. Остальные пункты открыты.

### E.5 Материал для вопроса Романа «нужен ли merge»

**Что делают продукты** (по документации):

| Продукт | Слияние |
|---|---|
| Neon, Databricks Lakebase | Нет. Только [reset from parent](https://neon.com/docs/guides/reset-from-parent) (полная перезапись) и restore; Lakebase отсылает к миграциям ([doc](https://docs.databricks.com/aws/en/oltp/projects/branches)). Для Neon история — «ненаправленный граф с единственным путём между двумя точками» (инженер Neon, HN) |
| Xata | Нет: «Branches do not merge or synchronize schema changes with each other» ([doc](https://xata.io/docs/core-concepts/branching)) |
| Supabase | Только миграции: ветка пересобирается из них, merge применяет их к проду ([doc](https://supabase.com/docs/guides/deployment/branching)) |
| PlanetScale | Только схема, через [deploy request](https://planetscale.com/docs/vitess/schema-changes/deploy-requests.md) |
| Turso | Ветка — отдельная БД, перенос вручную миграциями ([doc](https://docs.turso.tech/features/branching.md)) |
| Dolt | Трёхсторонний merge данных по ячейкам ([конфликты](https://docs.dolthub.com/concepts/dolt/git/conflicts)) |
| MatrixOne (Git4Data) | Трёхсторонний merge по строкам, таблица за таблицей, нужен PK; открытые вопросы: эволюция схемы и нарушения ограничений после чистого merge |
| Iceberg, Snowflake, RDS blue/green | «Повышение», не слияние: fast-forward ветки аудита ([Iceberg](https://iceberg.apache.org/docs/latest/branching/)), `SWAP WITH` ([Snowflake](https://docs.snowflake.com/en/sql-reference/sql/alter-table)), переключение зелёного окружения ([RDS](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/blue-green-deployments-overview.html)) |

**Что говорят люди.**

- За merge. CEO Dolt (вендор): ветки Neon — «hard forks», вернуть назад нельзя ([HN, 20.04.2026](https://news.ycombinator.com/item?id=47838669)). Git4Data (вендор): «ни одну ветку нельзя просто повысить», подмена таблицы молча потеряет параллельные записи. Пользовательские запросы: хотят diff, merge и revert, чтобы обойтись без миграций ([HN 2022](https://news.ycombinator.com/item?id=31755405), сниппет); хотят тонкие клоны плюс синхронизацию для переключения на ветку ([HN 2021](https://news.ycombinator.com/item?id=29247119)).
- Против или «слишком сложно». «Merge — это очень сложно, непонятно, стоит ли усилий; чтобы получить одно состояние на двух ветках, придётся прогнать те же запросы» ([HN 2024](https://news.ycombinator.com/item?id=39630724)); инженер Neon: «мы ничего не рекламируем про слияние историй» ([HN 2024](https://news.ycombinator.com/item?id=40045048)). TDD-статья: данные тестовой ветки выбрасываются, схема идёт вперёд миграциями, «данные вообще не сливаются».
- Сам Dolt: большинство пользователей сталкиваются с конфликтами «очень редко», а самый частый автоматический паттерн — «Bail»: откатить, перебазироваться на свежий main и повторить ([DoltHub, 27.05.2026](https://www.dolthub.com/blog/2026-05-27-conflicts-in-the-wild/)).
- Измеренной потребности нет ни в одной работе: BranchBench считает merge возможностью, которой нет у большинства, Git4Data доказывает пользу, но не показывает наблюдаемого использования. В публичных issue-трекерах Neon, Supabase и Xata просьб о merge данных не нашли (слабое свидетельство).

**Дешёвые альтернативы полному merge** (в порядке стоимости):

1. Diff схемы ветки и main + миграция на main (Supabase, PlanetScale делают именно так).
2. Повтор SQL ветки на main; для MariaDB источником может быть диапазон binlog/GTID ветки (моя идея, источника нет).
3. Экспорт построчного diff (PK, до/после) без автоматического разрешения конфликтов.
4. Promote-by-swap: ветка становится основной; работает, только пока main заморожен или реплицируется в ветку.
5. Обновление ветки от родителя (reset/rebase) вместо merge main → ветка.

**Вопросы читателям.** Что вы делаете с результатом ветки: (а) выбрасываете; (б) повторяете как миграцию или SQL на main;
(в) нужен построчный merge данных; (г) нужно «повысить» ветку до main? На скольких ветках вы хотели бы запускать
агентов одновременно, и устраивает ли вас цена «ветка = живой процесс» (≈ пул InnoDB + память на ветку)?

### E.6 Оговорки исследования

- Числа вендоров (Neon 80 %, Xata, DBLab, Tiger, Aurora, TiDB) заявлены самими вендорами и независимо не проверены; число «80 %» считает базы, не ветки.
- Эффект hint-bit из BranchBenchV2 — свойство PostgreSQL; есть ли аналог у InnoDB на reflink/Btrfs, неизвестно — его надо мерить (предложение 5).
- Данные Tiger о времени создания форка противоречивы («секунды» против «минут»).
- Первичных исследований InnoDB на Btrfs/ZFS/XFS-reflink (nodatacow, фрагментация, write amplification) не найдено; старые замеры LVM-снапшотов ([Percona 2009](https://www.percona.com/blog/disaster-lvm-performance-in-snapshot-mode/): 159 → 25 io/s) относятся к обычному LVM, не к thin.
- Не получено (источники не открылись или не нашлись): документация Galera SST, lakeFS, Nessie, DuckLake, Tiger fork, клоны Snowflake/BigQuery, песочницы E2B/Daytona/Fly/Modal, лимиты веток у Supabase, Delphix/Redgate.
- «Не нашли» не означает «нет»: в частности, у MariaDB может существовать ветвление данных, которое мы не увидели.

### E.7 Главные ссылки

Статьи: [BranchBench](https://arxiv.org/abs/2604.17180), [BranchBenchV2](https://arxiv.org/abs/2612.09305), [Chronos](https://arxiv.org/abs/2609.14889), [Git4Data](https://arxiv.org/abs/2609.02106), [Branched-Database TDD](https://arxiv.org/abs/2612.12223).
Продукты: [Neon pricing](https://neon.com/pricing), [Lakebase](https://docs.databricks.com/aws/en/oltp/projects/branches), [Xata](https://xata.io/blog/a-thousand-postgres-branches-for-1), [PlanetScale](https://planetscale.com/docs/vitess/schema-changes/branching), [Supabase](https://supabase.com/docs/guides/deployment/branching), [Tiger Data](https://www.tigerdata.com/blog/fast-zero-copy-database-forks), [DBLab](https://postgres.ai/docs/database-lab).
MySQL/MariaDB и хранилище: [MySQL Clone](https://dev.mysql.com/doc/refman/8.4/en/clone-plugin.html), [MariaDB BACKUP STAGE](https://mariadb.com/docs/server/reference/sql-statements/administrative-sql-statements/backup-commands/storage-snapshots-and-backup-stage-commands.md), [Btrfs subvolumes](https://btrfs.readthedocs.io/en/latest/Subvolumes.html), [LVM thin](https://www.kernel.org/doc/html/latest/admin-guide/device-mapper/thin-provisioning.html).
Обсуждения: [HN 47838669](https://news.ycombinator.com/item?id=47838669), [39630724](https://news.ycombinator.com/item?id=39630724), [40045048](https://news.ycombinator.com/item?id=40045048), [29247119](https://news.ycombinator.com/item?id=29247119), [31755405](https://news.ycombinator.com/item?id=31755405).


## Приложение F. Стенд и окружение (15.12)

Всё, что ниже, — про замеры 15.12 на выделенном SSD. Прогоны 14.12 (raw-3g, raw-10g, xfs-4g)
сняты на общем томе (см. ниже) и несравнимы с SSD-серией по абсолютным TPS.

**Хост.** `homelab`, Ubuntu 26.10, ядро `7.3.0-15-generic` x86_64. AMD Ryzen 7 5800X3D
(8 ядер / 16 потоков), 62 GiB RAM (DDR4). Один хост, соседние контейнеры и сессии — шум.
Load average во время серии гулял (видели 16–18 на 16 потоках), тихих окон не выделяли.

**Корневой том (НЕ для замеров).** NVMe KINGSTON SFYRSK1000G (931.5 GiB), LVM `vgdata` →
`/dev/mapper/vgdata-data`, ext4, 916 GiB, занято ~94 % (свободно ~56 GiB). Сюда же `/var/tmp` —
на нём прошли первые прогоны 14.12 (raw-3g, raw-10g, xfs-4g). Этот том шумный — для 15.12
не использовался.

**Выделенный SSD (все прогоны 15.12).** Samsung SSD 840 EVO 250GB, SATA 6.0 Gb/s (SATA 3.1),
прошивка `EXT0CB6Q`, серийник `S1DBNSAF427912K`, 250 059 350 016 байт (232.9 GiB),
512B логический/физический сектор, TRIM есть. GPT → один раздел `/dev/sda1` 232.9 GiB
(type 8300, name `branch-ssd`); ext4, создан 15.12.2026 07:06 UTC, `mkfs.ext4 -m 0 -L branch-ssd`
(4K block, 256B inode, reserved 0); монтирование `/mnt/branch-ssd`, опции `noatime,nodiratime`,
fstab по UUID `200ba3bc-6605-4665-9a05-de11fbdce43f`. Очередь mq-deadline; discard_max_bytes 2.1G;
read_ahead 128K. До этого на диске были старые RAID-метаданные (md124–md127) — сняты:
`mdadm --stop`, `--zero-superblock`, `wipefs -a`, `sgdisk --zap-all`, новый GPT.

**Версии.** btrfs-progs 7.1, mkfs.xfs 6.19.0 (reflink/crc по умолчанию), LVM 2.03.31, MariaDB
13.2.1 (host + контейнер), sysbench 1.0.20, Python 3.14.8, Rust 1.100.1 / branchctl 0.1.0
(drrtuy/mdb-branching @ c0eb83a8 + наши 2 фикса харнесса).

**Где что лежит на SSD.** `/mnt/branch-ssd/raw` — root для `run_raw_branch.sh` (Btrfs),
`/mnt/branch-ssd/xfs` — для `run_xfs_branch.sh`, `/mnt/branch-ssd/bct` — для `run_branch_bench.sh`
(branchctl), `/mnt/branch-ssd/thin` — LVM thin (loop→PV→VG `vgbr`→thin pool→LV),
`/mnt/branch-ssd/fix` — уехавшая масштабированная фикстура (47 ГиБ; после серии удалена).
Все loop-образы создавались на этом SSD (`--root /mnt/branch-ssd/...`); сам образ — Btrfs или XFS,
внутри него датадир. LVM thin: loop 24 ГиБ → PV → VG → thin pool 20 ГиБ → LV `main` 10 ГиБ → ext4.

**Фикстуры (что именно копировали).**

- 14.12: датадир `cdc-bench-replica` 1,24 ГиБ, 223 файла (raw-3g, raw-10g, xfs-4g).
- 15.12 (образы 10/20/100 ГиБ): тот же датадир, но уже 3,63 ГиБ / 223 файла (CDC дописал).
- 15.12 (данные): `branch_big.sbtest1..8` (sysbench oltp_read_write, 100k → удвоение INSERT…SELECT):
  12,0 ГиБ → 23,7 ГиБ → 47,0 ГиБ; 223 файла; плюс 5000 мелких таблиц `branch_small.t1..t5000`
  (10 224 файла, 13,30 ГБ) — отдельная точка §11.12.
- branchctl: своя лаборатория (`branchctl init --size-mib`), fill sysbench 8×1M (1,78 ГиБ).
- LVM thin: датадир cdc-bench-replica 3,63 ГиБ / 223 файла (15.12).

**Куда делись данные.** `/mnt/branch-ssd/fix` (47 ГиБ фикстуры) удалён после серии; сырьё для
повтора — `bench/branching` скрипты + эта секция. Все артефакты (метрики, summary, мета, логи)
лежат в `bench/branching/artifacts/` и `local/artifacts/branching/` (скопированы и на Mac-чекаут).

## Приложение G. Индекс артефактов бранчинга (снимок 15.12.2026)

Полки: `bench/branching/artifacts/<label>/` — 31 label; `local/artifacts/branching/<label>/` — 13 label (снимок 15.12 дополнен точкой 1 ГиБ и online, §11.18–11.19; новые label — в `bench/branching/artifacts-2026-12-15b.tar.gz`).
**Архив в git:** `bench/branching/artifacts-2026-12-15.tar.gz` (505 КБ, sha256 `42d112d9…b7b89`) — те же 927 файлов; распаковать из корня репо: `tar -xzf bench/branching/artifacts-2026-12-15.tar.gz`.
Всего 927 файлов, ~3,5 МБ; каталоги в `.gitignore`, но скопированы и на Mac-чекаут (полная копия).
Ключ — **имя каталога**. У `preclock-*` внутри `meta.json`/`metrics.csv` стоит label финальной серии
(`raw-ssd-…`/`xfs-ssd-…`) — при агрегации брать имя каталога. В каждом label — `metrics.csv`
(сырые прогонные значения: `timestamp,label,run,phase,metric,value,unit,fs,size_gib,note`), `summary.md`
(медиана/min/max/n), `meta.json`/`meta.env` (ФС, размер образа, `datadir_bytes`, версии, дата, commit),
`run.log`; у raw/xfs — `run-N/` (server.cnf, sysbench, probe-csv, mysqld.err), у bct — snapshot/
branch JSON, diagnostics, sysbench-логи.

| label | что это | § | ключевые числа (медианы) |
|---|---|---|---|
| `raw-3g-r3` | raw Btrfs; образ 3 ГиБ; датадир 1,24 ГиБ | §11.2–11.5 | snap 17 [16–18]; ready 1082; TPS 790; p50 1,001 |
| `raw-10g` | raw Btrfs; образ 10 ГиБ; 2 прогона | §11.6 | snap 17 [15–19]; ready 651; TPS 808 |
| `xfs-4g` | XFS reflink; образ 4 ГиБ; 1 прогон | §11.7 | copy 37; ready 407; TPS 210; 230 файлов |
| `raw-ssd-10g` | raw Btrfs на SSD; образ 10 ГиБ; данные 3,63 ГиБ | §11.8 | snap 30 [17–31]; ready 465; TPS 188,4 |
| `raw-ssd-20g` | raw Btrfs на SSD; образ 20 ГиБ | §11.8 | snap 23 [18–37]; ready 527; TPS 184,8 |
| `raw-ssd-100g` | raw Btrfs на SSD; образ 100 ГиБ | §11.8 | snap 19 [19–12939]*; ready 322; TPS 188,4 |
| `raw-ssd-100g-b` | raw Btrfs; образ 100 ГиБ, повтор | §11.8 | snap 30 [26–38]; ready 283; TPS 187,5 |
| `xfs-ssd-10g` | XFS reflink на SSD; образ 10 ГиБ | §11.8 | copy 28 [28–29]; ready 681; TPS 290,9; delete 41 |
| `xfs-ssd-20g` | XFS reflink на SSD; образ 20 ГиБ | §11.8 | copy 28 [28–29]; ready 458; TPS 288,5; delete 40 |
| `xfs-ssd-100g` | XFS reflink на SSD; образ 100 ГиБ | §11.8 | copy 28 [27–30]; ready 526; TPS 288,5; delete 41 |
| `bct-btrfs-10g` | branchctl/btrfs; образ 10 ГиБ; sysbench 8×1M | §11.9 | snap_cmd 1803; branch_cmd 2506; start 584; TPS 34,0; slow −37,4 % |
| `bct-btrfs-20g` | branchctl/btrfs; образ 20 ГиБ | §11.9 | snap_cmd 1602; branch_cmd 2003; start 585; TPS 35,0; slow −32,7 % |
| `bct-btrfs-100g` | branchctl/btrfs; образ 100 ГиБ | §11.9 | snap_cmd 1502; branch_cmd 2504; start 543; TPS 33,1; slow −40,8 % |
| `thin-10g` | LVM thin snapshot; образ 10 ГиБ | §11.10 | snap 265 (lvcreate 126 + акт. 158); ready 548; pool 4,1/10,2/6,1 MiB |
| `raw-ssd-data12g` | raw Btrfs; данные 12,0 ГиБ / 223 файла; образ 20 ГиБ | §11.11 | snap 24 [19–25]; ready 437; TPS 188,8 |
| `xfs-ssd-data12g` | XFS reflink; данные 12,0 ГиБ / 223 файла; образ 20 ГиБ | §11.11 | copy 30 [29–30]; ready 362; TPS 268,9 |
| `raw-ssd-small5k` | raw Btrfs; 10 224 файла (5000 мелких таблиц); образ 20 ГиБ | §11.12 | snap 26; ready 289; TPS 183,6 |
| `xfs-ssd-small5k` | XFS reflink; 10 231 файл в копии; образ 20 ГиБ | §11.12 | copy 1146; ready 380; TPS 296,3; delete 353 |
| `raw-ssd-data24g` | raw Btrfs; данные 23,7 ГиБ / 223 файла; образ 36 ГиБ | §11.13 | snap 30 [29–32]; ready 233; TPS 188,8; p50 1,000 |
| `xfs-ssd-data24g` | XFS reflink; данные 23,7 ГиБ / 223 файла; образ 36 ГиБ | §11.13 | copy 31 [29–40]; ready 493; TPS 287,5; p50 0,999 |
| `bct-btrfs-10g-warm` | branchctl/btrfs 10 ГиБ; baseline-warmup 30 с | §11.14 | baseline 28,96; branch 32,27; slow −11,4 % |
| `bct-btrfs-10g-warm120` | branchctl/btrfs 10 ГиБ; baseline-warmup 120 с | §11.14 | baseline 29,60; branch 35,95; slow −21,5 % |
| `raw-ssd-data48g` | raw Btrfs; данные 47,0 ГиБ / 223 файла; образ 68 ГиБ | §11.15 | snap 36 [33–43]; ready 622; TPS 166,4; p50 1,001 [0,729–1,450] |
| `xfs-ssd-data48g` | XFS reflink; данные 47,0 ГиБ / 223 файла; образ 68 ГиБ | §11.15 | copy 45 [43–71]; ready 1832; TPS 259,7; p50 1,005 [0,994–1,225] |
| `raw-ssd-data1g` | raw Btrfs; данные 1,02 ГиБ / 223 файла; образ 6 ГиБ | §11.18 | snap 26 [20–983]; ready 430; TPS 177,9 |
| `xfs-ssd-data1g` | XFS reflink; данные 1,02 ГиБ; образ 6 ГиБ | §11.18 | copy 46 [43–50]; ready 516; TPS 268,9 |
| `raw-ssd-data1g-img20g` | raw Btrfs; 1,02 ГиБ; образ 20 ГиБ | §11.18 | snap 19 [18–6861]; ready 405; TPS 185,7 |
| `xfs-ssd-data1g-img20g` | XFS reflink; 1,02 ГиБ; образ 20 ГиБ | §11.18 | copy 30 [29–30]; ready 361; TPS 288,9 |
| `raw-ssd-data1g-quiet` | raw Btrfs; 1,02 ГиБ; образ 20 ГиБ; load 3–7 | §11.18 | snap 24 [18–6718]; ready 404; TPS 188,2 |
| `xfs-ssd-data1g-quiet` | XFS reflink; 1,02 ГиБ; образ 20 ГиБ; load 3–7 | §11.18 | copy 28 [28–29]; ready 334; TPS 290,3 |
| `thin-data1g` | LVM thin; 1,02 ГиБ; образ 10 ГиБ | §11.18 | snap 328 [258–578]; ready 547 |
| `thin-data1g-quiet` | LVM thin; 1,02 ГиБ; load 3–7 | §11.18 | snap 255 (lvcreate 120 + акт. 150); ready 290 |
| `bct-btrfs-data1g` | branchctl/btrfs offline; sysbench 8×570k (1,02 ГиБ); образ 10 ГиБ; load ≈20 | §11.18 | snap_cmd 1202 (run 1: 3406); branch_cmd 1803; start 578; TPS 30,1 |
| `bct-btrfs-data1g-quiet` | то же, load 3–7 | §11.18 | snap_cmd 1502 (run 1: 2504); branch_cmd 2303; start 751; TPS 33,5 |
| `online-btrfs-1g` | branchctl offline/online/control под нагрузкой; 13.2.2; данные 1,02 ГиБ | §11.19 | online lock_held 296; gap 462 против offline 5228 |
| `online-btrfs-10g` | то же; данные 9,96 ГиБ; локальный патч `is_alive` | §11.19 | online lock_held 268; gap 410 против offline 5878 |

**16.12 (§11.21):** `bench/branching/artifacts/e4/` — `copy-{1g,12g,24g,47g}/copy.csv`, `delete-{btrfs,xfs,thin}/`,
`chain-{btrfs,xfs,thin}/`, `conc-{btrfs,xfs,thin}/jobs.csv`, `bctl-ssd/` (цепочки и очередь `branchctl`),
`bctl-nvme/` (гонка `is_alive`, целостность online-ветки, наивный параллельный вызов), логи шагов `*.log`.
`noisy-copy-1g/`, `failed-copy-47g/`, `bctl-ssd/failed-queued/` — неудачные прогоны, в таблицы не входят.
Архив: `bench/branching/artifacts-2026-12-16-e4.tar.gz` (228 КБ, 1648 файлов, sha256 `024bf1a6…553fa`);
сводка: `python3 bench/branching/summarize_e4.py bench/branching/artifacts/e4`.
| `raw-3g` | raw Btrfs, 1 прогон — пилот | — | snap 15; ready 916; TPS 677 |
| `bct-btrfs-10g-pilot` | branchctl/btrfs 10 ГиБ, 1 прогон — пилот | — | snap_cmd 2303; branch_cmd 1903; TPS 34,89; slow −45,8 % |

\* `raw-ssd-100g` snapshot: run 1 = 12 939 мс, run 2/3 = 19/19; медиана 19 (сноска §11.8).

**Пометки качества.**

- **`preclock-*` (6 label) — брак, не цитировать:** первая SSD-серия до фикса таймера (`date` uutils
  шёл назад). В 4 из 6 есть отрицательные длительности: `preclock-raw-ssd-100g` image_mkfs_ms −732;
  `preclock-xfs-ssd-10g` copy_flush_ms −676; `preclock-xfs-ssd-20g` rows_flush_ms −856, rows_insert_ms −422;
  `preclock-xfs-ssd-100g` copy_cmd_ms −685, write_flush_ms −775. `meta.status=ok` у них тоже стоит —
  не полагаться на статус.
- **Пилоты (1 прогон):** `raw-3g`, `bct-btrfs-10g-pilot` — в таблицы §11 не входят.
- **Неполный `thin-10g`:** только `metrics.csv` + `run.log`; нет meta/summary/per-run логов. Числа
  §11.10 по CSV воспроизводятся; параметры — только из текста §11.10.
- **Три отрицательных тайминга в ранних 14.12-прогонах** (тот же баг таймера): `raw-10g` main_stop_ms −238;
  `raw-3g-r3` image_create_ms −732; `xfs-4g` rows_insert_ms −254. Заголовочные числа не ломает.
- У XFS-label масштабной серии в `meta.json` нет `datadir_src` (у raw есть) — общность фикстуры видна
  по одинаковому `datadir_bytes` (3,63 / 12,0 / 23,7 / 47,0 ГиБ; 223 файла; small5k — 10 224).
- `datadir_files` (223) ≠ XFS `copy_files` (230, на small5k 10 231). Не путать.
- 0-байтные `server-console.log`, `main-probe.stop`, `lab-init.err`, `sampler.stop` — ожидаемые маркеры.
- `bct summary.md` содержит 6 derived-метрик (`write_slowdown_pct`, `snapshot_downtime_pct`, …), которых
  нет в `metrics.csv`; для пересчёта — CSV + `summarize.py`.

**Чего в артефактах нет:** `thin-10g` meta/summary; `datadir_src` у XFS; manifest/checksum/README
в самих каталогах (этот индекс — в docs). `preclock-*` и `thin-10g` — известные дефекты, не мусор.
