# Включение CDC на MariaDB-реплике с DuckDB

Инструкция для текущей реализации отдельных engine/CDC версии `2.0.2`. Оба descriptors имеют maturity STABLE; это не отменяет перечисленных ниже ограничений и не означает полную release/SDK-приёмку. CDC не является штатным MariaDB replication applier.

## 1. Что должно быть установлено

На target нужны два отдельных пакета: DuckDB engine (`ha_duckdb.so`) и CDC (`duckdb_cdc.so`), строго одной версии и под соответствующую версию MariaDB plugin SDK/server. Текущая общая версия — `2.0.2` из `VERSIONS`. Native DEB/RPM dependencies требуют точную engine-пару; для TGZ проверяйте установленный `duckdb-cdc-pair.txt` и соответствие server/SDK вручную.

Engine не содержит CDC descriptor и не зависит от Connector/C. `build.sh` по умолчанию независимо собирает оба проекта (`--cdc OFF` или `DUCKDB_CDC=OFF` — только engine). Прямой engine build не собирает CDC; root `-DDUCKDB_CDC=OFF` отключает только дополнительную CDC-упаковку через CPack. Отдельная сборка CDC: `cmake -S cdc -B build-cdc` и `cmake --build build-cdc -j 4`, без DuckDB backend dependencies.

Штатный пакетный `duckdb.cnf` поимённо загружает движок и SQL-функции, но не CDC; `run_in_duckdb()` остаётся OFF. Файл не задаёт `plugin-maturity` и не ослабляет server policy. Engine и CDC объявлены `stable`; operator config ниже явно использует policy `stable`. CDC-пакет устанавливает только неактивный `duckdb-cdc.cnf.example`: установка обоих пакетов не включает daemon или runtime. Для загрузки требуется отдельный защищённый operator config ниже.

Для этого CDC не нужны `CHANGE MASTER` и `START SLAVE`. Нельзя одновременно запускать штатный replication applier и CDC на запись в одни и те же целевые таблицы.

Ниже используются условные значения:

| Параметр | Пример |
|---|---|
| Source hostname | `oltp-primary.example.net` |
| Source TCP port | `3306` |
| Адрес target, видимый source | `192.0.2.20` |
| Реплицируемая база | `app` |
| CDC stream | `app-main` |
| Уникальный replication server ID reader-а | `112405` |

Замените адреса, имена, пути и все placeholders своими значениями.

## 2. Подготовить OLTP source

Source должен предоставлять MariaDB binlog с параметрами:

```ini
[mariadbd]
server-id=101
log-bin=source-bin
binlog-format=ROW
binlog-row-image=FULL
binlog-checksum=CRC32
```

Применять изменения source следует его обычной административной процедурой. Убедитесь, что пишущие сессии также используют требуемый формат: изменение global defaults не перенастраивает автоматически все существующие сессии.

Для проверки:

```sql
SELECT @@global.log_bin, @@global.server_id,
       @@global.binlog_format, @@global.binlog_row_image,
       @@global.binlog_checksum;
```

На source должен быть настроен TLS. Имя `oltp-primary.example.net` должно соответствовать серверному сертификату; CA должен быть доверенным для target. Отключать проверку сертификата не нужно: reader требует TLS, проверку сертификата и установленный TLS cipher.

Создайте отдельную учётную запись, ограничив её реальным адресом target:

```sql
CREATE USER 'duckdb_cdc'@'192.0.2.20'
  IDENTIFIED VIA mysql_native_password
  USING PASSWORD('REPLACE_WITH_STRONG_PASSWORD')
  REQUIRE SSL;

GRANT REPLICATION SLAVE ON *.*
  TO 'duckdb_cdc'@'192.0.2.20';
```

В текущем reader разрешён именно `mysql_native_password`. Это права для чтения binlog, не для отдельной выгрузки snapshot. Не сохраняйте реальный пароль в общедоступных скриптах, shell history или репозитории.

Retention binlog должен покрывать время bootstrap и возможный простой/отставание CDC. Async reader не подтверждает source, что binlog уже можно удалять. Не выполняйте purge необходимых файлов или RESET MASTER при действующем stream.

## 3. Подготовить начальный snapshot — обязательно до включения

Встроенной initial load внутри CDC daemon нет. Внешний `cdc/bootstrap.py` выполняет согласованный mydumper dump и data-only myloader restore; инструкция и ограничения для sysbench — в [initial snapshot runbook](cdc-sysbench-bootstrap.md). Он не перезапускает server, не включает CDC и не сбрасывает старый stream. Ручной workflow без Python для произвольной поддерживаемой базы/набора таблиц — в [mydumper snapshot runbook](cdc-mydumper-snapshot.md). Bootstrap-процедура должна предоставить:

1. Согласованную исходную схему и строки на target.
2. Пользовательские таблицы target с `ENGINE=DuckDB` и PRIMARY KEY.
3. File/position source, соответствующие именно этому snapshot.

Нельзя после произвольной копии данных взять текущий `SHOW MASTER STATUS` и считать его исходной позицией: между копированием и этой позицией можно потерять изменения либо применить их повторно.

Имена базы/таблиц и определения колонок должны соответствовать поддерживаемому CDC отображению source → DuckDB. Не делайте слепую текстовую замену ENGINE в произвольном source DDL.

На target не должно быть независимых писателей и DDL в реплицируемых таблицах. Это пока эксплуатационный контракт и ограничения прав доступа, а не отдельная engine-level блокировка. Аналитическим пользователям предоставляйте только необходимые права чтения.

## 4. Добавить защищённый конфиг на target

Сохраните штатный пакетный `duckdb.cnf`. Создайте дополнительный файл, читаемый после него, например:

- DEB: `/etc/mysql/mariadb.conf.d/z90-duckdb-cdc.cnf`;
- RPM: `/etc/my.cnf.d/z90-duckdb-cdc.cnf`;
- TGZ: в реально подключённом `etc/my.cnf.d` установленного server prefix.

Проверьте, что выбранный каталог включён в конфигурацию сервера. Файл с паролем должен быть доступен только администратору и службе MariaDB, например root/группе службы с mode `0640`. CA и клиентский private key также должны иметь корректные права доступа.

Шаблон ниже нельзя запускать без замены placeholders. В частности, `SOURCE_SNAPSHOT_POSITION` должен стать целым числом, полученным из bootstrap, а не произвольно выбранной позицией.

```ini
[mariadbd]
plugin-maturity=stable
plugin-load-add=DUCKDB_CDC=duckdb_cdc.so

duckdb-dml-in-batch=ON
duckdb-cdc-enabled=OFF

duckdb-cdc-source-host=oltp-primary.example.net
duckdb-cdc-source-port=3306
duckdb-cdc-source-user=duckdb_cdc
duckdb-cdc-source-password="REPLACE_IN_PROTECTED_CONFIG"
duckdb-cdc-source-tls-ca=/etc/mysql/tls/source-ca.pem

duckdb-cdc-server-id=112405
duckdb-cdc-database=app
duckdb-cdc-stream=app-main

duckdb-cdc-source-file=SOURCE_SNAPSHOT_BINLOG_FILE
duckdb-cdc-source-position=SOURCE_SNAPSHOT_POSITION

duckdb-cdc-spool-directory=/var/lib/mysql/duckdb_cdc
duckdb-cdc-spool-bytes=1073741824
duckdb-cdc-spool-group-timeout-ms=1000
duckdb-cdc-spool-group-bytes=4194304

duckdb-cdc-batch-timeout-ms=1000
duckdb-cdc-batch-bytes=4194304
```

В текущей ветке descriptors engine и CDC помечены `stable`, поэтому для их загрузки не требуется ослаблять policy до `gamma` или `experimental`. Это не заменяет функциональную и release-проверку. `plugin-maturity` — общая server policy, а не исключение только для одного плагина.

Второй раз добавлять named load `DUCKDB=ha_duckdb.so` не нужно: движок уже загружается штатным конфигом. Для CDC используется отдельный named load, а не повторная автозагрузка всех descriptors библиотеки.

`duckdb-cdc-server-id` обязателен и должен отличаться от source server ID и IDs остальных подключённых реплик/CDC readers. Каталог spool должен принадлежать службе MariaDB, иметь закрытые права доступа и достаточно свободного места. Укажите фактический datadir/path своего target; не используйте общий spool для нескольких stream.

Если source требует клиентский сертификат, дополнительно задайте:

```ini
[mariadbd]
duckdb-cdc-source-tls-cert=/etc/mysql/tls/cdc-client-cert.pem
duckdb-cdc-source-tls-key=/etc/mysql/tls/cdc-client-key.pem
```

Пароль не публикуется как SQL system variable. Параметры подключения, начальные координаты и spool задаются при старте; нельзя заменить их произвольным SET GLOBAL во время работы.

### 4.1. Фильтрация по базам и таблицам

Основной шаблон выше использует legacy-режим одной базы. **При первоначальной настройке stream** для включения фильтрации удалите `duckdb-cdc-database=app` и добавьте `duckdb-cdc-include-tables` в тот же защищённый конфиг target. Остальные параметры подключения задаются как выше; snapshot и его координаты должны соответствовать выбранным таблицам.

Уже действующий legacy stream нельзя перевести в filtered-режим простой заменой этой строки: его checkpoint/spool имеют другой binding, автоматической миграции нет.

Компакция в filtered-режиме недоступна: `duckdb-cdc-vacuum-swap` компактит таблицы базы `duckdb-cdc-database`, которой в этом режиме нет. Если вместе с `include_tables` задать `vacuum-swap`, `vacuum-every` и `checkpoint-wal-bytes` выше нуля, плагин откажется стартовать с сообщением «compacts the tables of duckdb_cdc_database and cannot be used with include_tables»; если `checkpoint-wal-bytes` равен нулю, компакция просто не запускается и плагин пишет предупреждение в error log.

Выберите **один** из следующих вариантов. Это альтернативные настройки одного stream, а не несколько одновременно работающих readers.

#### Все таблицы одной базы

```ini
[mariadbd]
duckdb-cdc-include-tables=app.*
```

Выбираются все таблицы `app`; DML других баз пропускается с продвижением checkpoint. Это отличается от `duckdb-cdc-database=app`: legacy-режим не фильтрует чужие базы, а останавливает применение при их TABLE_MAP events.

#### Все таблицы нескольких баз

```ini
[mariadbd]
duckdb-cdc-include-tables=app.*,crm.*
```

Выбираются все таблицы `app` и `crm`; DML остальных баз не применяется на target. Для обеих выбранных баз нужен согласованный bootstrap с одной исходной file/position.

#### Только перечисленные таблицы

```ini
[mariadbd]
duckdb-cdc-include-tables=app.orders,app.customers,crm.contacts
```

Выбираются только эти три таблицы. Например, DML `app.audit_log` и `crm.history` пропускается, даже если таблицы существуют на target.

#### Смешанный allowlist: отдельные таблицы и целая база

```ini
[mariadbd]
duckdb-cdc-include-tables=app.orders,app.customers,crm.*
```

Для этого варианта:

| Исходная таблица | DML на target |
|---|---|
| `app.orders` | Применяется |
| `app.customers` | Применяется |
| `app.audit_log` | Пропускается |
| `crm.contacts` | Применяется |
| `crm.history` | Применяется |
| `other.orders` | Пропускается |

Имена сохраняются: `app.orders` source применяется к `app.orders` target, без переназначения базы или таблицы. Если одна source transaction меняет `app.orders`, `app.audit_log` и `crm.contacts`, выбранные изменения `app.orders` и `crm.contacts` фиксируются вместе с checkpoint; `app.audit_log` на target не меняется. Если все изменения исключены, продвигается только checkpoint.

**Эта таблица описывает DML, не разрешение молча игнорировать произвольный DDL.** Правила DDL и rename приведены ниже: неподдержанный SQL может остановить stream даже вне allowlist.

#### Общие правила и ограничения

Не задавайте `duckdb-cdc-database` и `duckdb-cdc-include-tables` вместе. Если include_tables отсутствует, сохраняется старый режим одной базы; явное пустое или пробельное значение — ошибка, не отключение фильтра.

- `app.orders` выбирает одну таблицу, `crm.*` — все таблицы базы. Новые таблицы под `crm.*` также выбираются, но их создание должно пройти поддержанный DDL-путь. Нет regex, exclude, фильтрации колонок/строк или отдельного mapping имён source → target. `*.*`, `app.order_*` и `app.%` не поддерживаются.
- Компоненты правил — некавыченные ASCII `[A-Za-z0-9_$]`, 1..64 байта. Пробелы допускаются вокруг элементов CSV, не внутри имён; `%` и частичные `*` запрещены, `_` — обычный символ.
- До включения загрузите согласованный snapshot всех выбранных таблиц с исходными именами, порядком/типами колонок и PK. Выбранные таблицы snapshot P0 должны быть заранее созданы на target как DuckDB; новые после P0 могут создаваться поддержанным CREATE TABLE. Целевые базы надо подготовить заранее; CREATE DATABASE не реплицируется. Исключённые таблицы могут отсутствовать.
- Source и target должны иметь одинаковый фактический `lower_case_table_names`. Reader проверяет его до первого filtered apply и до воспроизведения pending DDL journal, поэтому source должен быть доступен при запуске/restart даже при наличии локального backlog. Пока journal recovery не завершён, metrics_ready=0 и apply_stage=RECOVERING. Unicode case folding не реализовано; неоднозначное сравнение завершается ошибкой.
- В смешанной транзакции выбранные изменения фиксируются вместе с checkpoint; полностью исключённая транзакция продвигает checkpoint без пользовательских записей. Счётчики applied/lag описывают обработанный source cursor, включая пропущенные изменения, не число записанных строк.
- DDL сначала полностью разбирается существующим whitelist: CREATE/DROP TABLE, TRUNCATE, одиночный RENAME и ALTER ADD/DROP COLUMN. Для selected объектов применяется barrier/journal, для доказанно excluded — только checkpoint без изменения target-каталога. Явный `db.table` важнее default database Query event.
- **Неподдержанный или неоднозначный SQL останавливает поток даже для excluded таблицы**: например MODIFY, CREATE SELECT/LIKE, database-wide DDL, multi-table statements, выражения DEFAULT кроме литералов, FK/UNIQUE/generated и произвольный ALTER. Это не универсальный SQL classifier.
- RENAME через границу фильтра запрещён в обе стороны: incoming rename не заменяет snapshot существующих строк. Оба selected имени допустимы только в одной базе; engine не поддерживает cross-schema rename. Оба excluded имени могут быть в разных базах.
- Pending DDL journal содержит qualified canonical SQL и при recovery снова проверяется по тому же фильтру. Неоднозначный CREATE/ALTER после выполнения, но без durable completion marker, остаётся ERROR; ручное согласование каталогов не заменяется автоматическим replay. CREATE IF NOT EXISTS не исправляет заранее расходящиеся схемы; PK и согласованный bootstrap остаются обязательными.
- Список неизменяем для stream. Перестановка/дубли/точные правила под уже заданным `db.*` допустимы, но смена реального выбранного набора блокирует resume по identity mismatch. Не обходите его удалением metadata/spool или новым stream без согласованного bootstrap.
- Новая область SHA256-привязана к checkpoint/spool; legacy-колонка `source_database` в filtered checkpoint пуста. Автоматической миграции старого однобазового stream нет.
- Фильтрация идёт после durable capture: raw spool содержит и исключённые данные. Она не уменьшает upstream трафик и не является security boundary.

Состояние replica runtime по-прежнему оставьте OFF до завершения bootstrap и проверки настроек.

## 5. Перезапустить target и проверить загрузку

После подготовки конфига запланируйте restart target обычным для этой установки способом. CDC оставлен OFF, чтобы сначала проверить bootstrap и настройки.

```sql
SELECT @@plugin_maturity;

SELECT PLUGIN_NAME, PLUGIN_TYPE, PLUGIN_STATUS, PLUGIN_MATURITY
FROM information_schema.PLUGINS
WHERE PLUGIN_NAME IN ('DUCKDB', 'DUCKDB_CDC');

SELECT @@global.duckdb_cdc_enabled;
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state';
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_error';
```

Ожидается:

- server policy `stable` из приведённого operator config;
- DUCKDB — ACTIVE storage engine с maturity Stable;
- DUCKDB_CDC — ACTIVE daemon с maturity Stable;
- `duckdb_cdc_enabled=0`, state STOPPED, пустой error.

ACTIVE в information_schema.PLUGINS означает загрузку плагина, не работающую репликацию. До первого включения `_duckdb_cdc.checkpoints` может ещё не существовать.

## 6. Включить применение

Только после проверки snapshot и соответствующих ему координат:

```sql
SET GLOBAL duckdb_cdc_enabled=ON;

SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_%';
SELECT * FROM _duckdb_cdc.checkpoints;
```

Проверяйте повторно, а не сразу после SET: инициализация и подключение выполняются асинхронно, checkpoint появляется после инициализации applier-а.

Основные показатели:

| Показатель | Значение |
|---|---|
| `Duckdb_cdc_state`, `Duckdb_cdc_error` | Состояние и причина остановки |
| `Duckdb_cdc_source_connected` | Наличие открытого source connection |
| `Duckdb_cdc_received_file/position` | Durable полученные координаты |
| `Duckdb_cdc_applied_file/position` | Применённые координаты |
| `Duckdb_cdc_pending_records/bytes` | Известная неприменённая очередь |
| `Duckdb_cdc_buffered_records/bytes` | RAM-буфер, ещё не durable spool |
| `Duckdb_cdc_spool_index_bytes`, `Duckdb_cdc_spool_records` | RAM-индекс spool'а: стоимость одной записи индекса на каждую запись очереди, вне бюджета `duckdb_cdc_spool_bytes`. Не убывает, пока сегмент не ротировался, поэтому может быть высоким при малом `Duckdb_cdc_spool_bytes` |
| `Duckdb_cdc_apply_lag_seconds` | Приблизительная задержка по известным событиям |
| `Duckdb_cdc_apply_stage` | Текущая стадия applier-а; `LOCK_WAIT` — применение ждёт блокировку другой сессии (раздел 6.1) |
| `Duckdb_cdc_apply_lock_waits`, `Duckdb_cdc_apply_lock_retries`, `Duckdb_cdc_apply_lock_wait_us` | Число ожиданий блокировки, число неудачных попыток (включая первую) и суммарное время ожидания с запуска сервера |

Lag не гарантирует точную дистанцию до текущего source head; UNKNOWN при отсутствии подключения ожидаем. Равенство received/applied само по себе не доказывает достижение актуального source head.

### 6.1. Ожидание блокировок

Applier ждёт чужие блокировки, пока их не снимут. Штатная MariaDB-реплика повторяет транзакцию после 1205 и 1213 только `slave_transaction_retries` раз (по умолчанию 10) и затем останавливается с ошибкой; у applier-а предела нет. Типичные причины на реплике: бэкап держит `FLUSH TABLES WITH READ LOCK` или `BACKUP STAGE` дольше нескольких секунд, идёт `ALTER` реплицируемой DuckDB-таблицы, администратор выполнил `LOCK TABLES`. Такая блокировка, как и deadlock, не переводит CDC в ERROR (в локальной SQL-сессии applier-а это ошибки 1205 и 1213).

Что происходит:

- applier откатывает открытую транзакцию: batch-и и position не фиксируются частично;
- `Duckdb_cdc_state` остаётся RUNNING, `Duckdb_cdc_apply_stage` показывает `LOCK_WAIT`, счётчики `Duckdb_cdc_apply_lock_*` растут. При долгом ожидании spool заполняется, и state переходит в BACKPRESSURE, пока applier не освободит место;
- те же batch-и повторяются с последнего зафиксированного checkpoint, пока блокировка не снята. Spool хранит их до фиксации, reader продолжает получать binlog: received растёт, applied стоит;
- каждая попытка ждёт блокировку не дольше 2 с (`lock_wait_timeout` сессии applier-а), пауза между попытками растёт от 0,25 до 4 с. Предела числа попыток нет;
- в server log пишется warning при начале ожидания, повторный warning раз в 60 с, пока оно длится, и сообщение `the lock wait ended` после первой успешной фиксации, а если блокировка мешала запуску, после того как applier открыл свои таблицы.

Гарантии не меняются: batch-и и position фиксируются одной транзакцией, повтор после отката не применяет строки дважды, формат spool тот же.

`SET GLOBAL duckdb_cdc_enabled=OFF` и shutdown сервера не ждут снятия блокировки: пауза между попытками прерывается сразу, текущая попытка и ожидание отправленной фиксации длятся не дольше 2 с каждая, затем worker останавливается, а незафиксированные batch-и применяются при следующем запуске. Если блокировка держится уже при включении CDC, state остаётся RECOVERING с `apply_stage=LOCK_WAIT`, пока applier не откроет свои таблицы. Восстановление DDL journal при запуске тоже ждёт блокировку и повторяется по тем же правилам.

С native decode (включён по умолчанию) строки попадают в DuckDB-таблицу в обход табличных блокировок MariaDB. Поэтому `LOCK TABLES` на саму реплицируемую таблицу обычно не останавливает применение строк. Блокировку MariaDB всё же берут события, которые applier применяет через `BINLOG` SQL, и первое обращение к таблице после запуска или DDL; они ждут её как обычно. Всегда останавливают `FLUSH TABLES WITH READ LOCK`, `BACKUP STAGE BLOCK_COMMIT` и блокировки таблиц `_duckdb_cdc`.

Чтение не останавливает применение. Аналитические SELECT по реплицируемым таблицам, в том числе долгие агрегаты и join-ы нескольких таблиц и открытая транзакция `START TRANSACTION WITH CONSISTENT SNAPSHOT`, видят свой snapshot, а applier продолжает писать: DuckDB-таблицы не берут табличных блокировок, а shared-блокировка метаданных у чтения совместима с записью. Исключение — реплицируемый DDL. `ALTER`, `RENAME`, `TRUNCATE` и `DROP` берут эксклюзивную блокировку метаданных и ждут, пока открытая транзакция, читавшая эту таблицу, не завершится. Штатная MariaDB-реплика в этом случае тоже ждёт. Применение в это время стоит в `LOCK_WAIT`. Если ожидание затянулось, завершите или прервите такую транзакцию.

Остальные ошибки SQL по-прежнему останавливают CDC в состоянии ERROR.

## 7. Остановка и последующий запуск

```sql
SET GLOBAL duckdb_cdc_enabled=OFF;
SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state';
```

Дождитесь STOPPED: установка OFF не означает мгновенное завершение текущего batch. Не отменяйте worker принудительно ради обычной остановки.

Для возобновления при неизменной конфигурации:

```sql
SET GLOBAL duckdb_cdc_enabled=ON;
```

После restart продолжение идёт по durable checkpoint/spool. Не меняйте исходные bootstrap file/position на текущий source head, не удаляйте spool и не очищайте checkpoint. С OFF в конфиге после restart потребуется снова включить CDC; автоматический ON на старте настраивайте только после успешной проверки bootstrap.

Если state ERROR, сначала изучите error и server log. `apply_stage=LOCK_WAIT` при state RUNNING — не ошибка: applier сам продолжит после снятия блокировки (раздел 6.1). OFF/ON повторяет попытку, но не устраняет потерянный binlog, schema mismatch или неоднозначный DDL intent. Не очищайте journal для обхода ошибки.

Замена/удаление модулей поддерживается только через maintenance с restart MariaDB, не горячий UNINSTALL. Для перехода со старого bundled CDC остановите записи source либо зафиксируйте transaction barrier, дождитесь полного drain до него, нулевых buffered/pending и пустого DDL journal. Сохраните config и checkpoint/source coordinates, остановите server, установите согласованную пару и замените старый named load `DUCKDB_CDC=ha_duckdb.so` на `DUCKDB_CDC=duckdb_cdc.so`. Проверьте старые persistent registrations в `mysql.plugin` штатной maintenance-процедурой, без ручного редактирования файлов таблиц. После restart проверьте продолжение без reset spool/checkpoint и без изменения bootstrap file/position. Пакеты не переписывают credentials/config; переход с backlog/journal не входит в эту процедуру.

## 8. Ограничения MVP

Скорость применения, измеренные узкие места и идеи ускорения: `docs/cdc-apply-speed-changes.md`, раздел Bottlenecks and leads.

- Один source и один ordered applier. Legacy-режим ограничен одной базой и блокирует события вне неё; allowlist поддерживает DML и whitelist DDL выбранных таблиц нескольких баз. Нераспознанное DDL не пропускается по одному имени исключённой таблицы.
- ROW/FULL/CRC32; MINIMAL, NOBLOB и FULL_NODUP не являются поддержанным режимом этого MVP.
- Исходная транзакция ограничена 64 MiB; oversized transaction нельзя обойти увеличением размера apply batch.
- Сжатые/зашифрованные event formats не поддерживаются. Не ослабляйте требования безопасности source без отдельного согласования ради совместимости.
- Ограниченный whitelist DDL; неподдерживаемое или неоднозначное DDL останавливает поток с сохранением backlog.
- Нет автоматического bootstrap/resnapshot, failover и XA.
- Доставка в пакетах и успешные smoke tests не означают production readiness или прохождение полного performance gate.

Подробный статус и ограничения: [план реализации CDC](cdc-daemon-plugin-implementation-plan.md).
