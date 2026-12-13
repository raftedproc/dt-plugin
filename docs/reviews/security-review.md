# Security review: cdc-bench-infra и локальный стенд

Дата: 2026-12-14. Ветка: `main` (7 коммитов; на момент разбора рабочее дерево было чистым).
Объект: репозиторий `cdc-bench-infra` и homelab-стенд (MariaDB 13.2.1 + DuckDB + CDC в docker).

Правила, по которым шёл разбор: ничего не запускать на homelab, не коммитить, чужие каталоги не трогать.
Все находки получены чтением файлов и одним локальным экспериментом в `/tmp` (см. S4). На стенде ничего не
запускалось, образы не собирались, `docker` не вызывался.

Предыдущие обзоры (`2026-12-13-pre-bench-review.md`, `bench-harness-review.md`) уже описывали часть проблем
с другой точки зрения: где находка повторяет известную, это сказано явно и указано, что она **не исправлена**.

---

## 1. Сводка

Проверено шесть областей: секреты (логи ansible, argv, env, git, build-контекст, артефакты), права на файлы и
ключи, сеть, SQL-доступы, CI и зависимости. Найдено 22 проблемы: 2 high, 8 medium, 8 low, 4 info.

**Чинить первым (в этом порядке):**

1. **S1** — по умолчанию на AWS TLS собран из публичных тестовых сертификатов MariaDB. Это не шифрование и не
   аутентификация: ключ известен всем, кто скачал пакет `mariadb-test`. При этом вся конструкция `REQUIRE SSL`
   для `duckdb_cdc` и тексты в документации создают впечатление, что канал защищён.
2. **S9** — на реплике `loader` имеет `ALL ON *.*` с тем же паролем, что `app` и `bench`, TLS у реплики нет
   вообще, а порт 13307 опубликован на всех интерфейсах. Один утёкший пароль даёт полный DBA на реплике.
3. **S10** — `bench` на источнике имеет `SELECT ON *.*` (читает `mysql.global_priv` со всеми хешами) плюс
   `BINLOG ADMIN` (`PURGE BINARY LOGS` рвёт позицию CDC) и `RELOAD` (глобальный `FLUSH TABLES WITH READ LOCK`).
4. **S4** — `scripts/check-secrets.sh` не видит `password=<...>` в нижнем регистре (то есть основную форму  <!-- secret-scan: allow: synthetic example in a review report -->
   файлов, которые сам же проект рендерит в `*.cnf`), а когда находит — печатает секрет в лог целиком. Гейт,
   который должен ловить утечки, сам является каналом утечки в GitHub Actions.

### Сводная таблица

Пути сокращены: `common/...`, `mariadb/...`, `bench/...`, `proxysql/...`, `cdc_plugin/...` — это
`ansible/roles/<role>/...`; `ci.yml` — `.github/workflows/ci.yml`; остальные пути — от корня репозитория.

| ID | Severity | Где | Суть |
|---|---|---|---|
| S1 | **high** | `ansible/group_vars/all.yml:76`, `common/tasks/tls.yml:35-61` | TLS по умолчанию = публичные тестовые сертификаты: нет конфиденциальности и нет аутентификации |
| S2 | medium | `ansible/roles/bench/tasks/*.yml`, `proxysql/tasks/verify.yml:34,62`, `local/up.sh:332,345` | пароли БД в argv (`--mysql-password`, `-p`, `-e MYSQL_PWD=...`) → видны в `ps` и в аудите команд |
| S3 | medium | `local/compose.yaml:16-20,35-41,61-63`, нет `local/.dockerignore` | build-контекст уносит `.env`, `secrets.yml`, `runtime/tls/*`, `runtime/proxysql/*` на демон (и по сети при `--context`) |
| S4 | medium | `scripts/check-secrets.sh:132,144-146` | сканер не видит `password=` в нижнем регистре и печатает найденный секрет целиком в лог |  <!-- secret-scan: allow: synthetic example in a review report -->
| S5 | low | `scripts/check-secrets.sh:12-13`, `ci.yml:30` | история git не сканируется, в CI `fetch-depth: 1` → секрет, добавленный и удалённый в одном PR, невидим |
| S6 | low | `deploy/cdc2_lib.sh:1-9`, `deploy/cdcart_deploy.sh:118` | реальные AWS IP, операторский путь в `/tmp` и литеральный `-padmin` в отслеживаемых файлах |
| S7 | low | `mariadb/templates/users.sql.j2` (не используется ни одной задачей) | мёртвый дубль ACL: второй, нигде не используемый список грантов |
| S8 | info | `bench/tasks/setup.yml:41`, `.gitignore:25-28`, закоммиченные `.pyc` | гигиена: `no_log: false`, `results/` не игнорируется, бинарный кэш в индексе |
| S9 | **high** | `local/config/replica-init.sql.tmpl:2-4`, `mariadb/defaults/main.yml:92-95`, `97-replica-base.cnf.j2` | `loader` = `ALL ON *.*` на реплике без TLS, пароль общий с `app`/`bench` |
| S10 | medium | `mariadb/templates/users.sql.j2:9-10`, `local/config/source-init.sql.tmpl:4-5` | `bench`: `SELECT ON *.*` (хеши паролей), `BINLOG ADMIN`, `RELOAD`, `LOCK TABLES` — всё лишнее |
| S11 | low | `common/tasks/tls.yml:69-78,162-171`, `local/up.sh:248-254` | CA-ключ живёт на источнике, создаётся с дефолтным umask; один сертификат на оба контейнера, 3650 дней |
| S12 | medium | `local/compose.yaml:56`, `local/images/mariadb/entrypoint.sh:10-16` | `*.so` из `local/artifacts` копируется в каталог плагинов на каждом старте = исполняемый код из каталога репозитория |
| S13 | low | `common/tasks/tls.yml:52-58,162-171` + `99-cdc-source.cnf.j2:26-28` | ключ `0600 root:root`, а mariadbd работает под `mysql` → SSL не поднимется (уже A2), но «чинить» через 644 нельзя |
| S14 | medium | `local/compose.yaml:26,51,80,81` | все четыре порта (включая admin ProxySQL) на `0.0.0.0`, а `local/README.md:7-8` обещает `127.0.0.1` (повтор L4, не исправлено) |
| S15 | low | `local/config/proxysql.cnf.tmpl:6` | admin слушает `0.0.0.0:6032`, тогда как ansible-роль уже слушает `127.0.0.1` (повтор L14) |
| S16 | info | `97-replica-base.cnf.j2`, `proxysql/defaults/main.yml:17` | у реплики и у ProxySQL нет TLS: трафик `app`/`loader`/`monitor` идёт в открытом виде |
| S17 | medium | `ci.yml:38-47`, `scripts/check-repo.sh:12-13,134-136` | гейт может быть полностью зелёным, не выполнив ни одной содержательной проверки; ansible-синтаксис в CI не проверяется |
| S18 | medium | `ci.yml:28,34,44-47` | сторонние actions по плавающим тегам, `pip install pyyaml` без версии при декларации «no network calls» |
| S19 | low | `proxysql/defaults/main.yml:9`, `cdc_plugin/defaults/main.yml:11`, `common/tasks/repo.yml:13-20`, `local/images/mariadb/Dockerfile:21-23` | `.deb` и ключ репозитория ставятся без проверки контрольной суммы/отпечатка |
| S20 | low | `ansible/requirements.yml:5-14`, `terraform/.gitignore:9-11` | диапазоны `>=1.5.0` без верхней границы и lock-файла; `.terraform.lock.hcl` намеренно не коммитится |
| S21 | info | `local/up.sh:442` | выводит «admin/admin», хотя пароль случайный 32-hex → провоцирует поставить слабый |
| S22 | info | `ansible/roles/bench/files/drain_node.py:73-80` | `sh -c` со склейкой пути и приём произвольных строк в root-конфиг MariaDB |

---

## 2. Секреты

### S1. high — TLS-материал по умолчанию состоит из публичных тестовых сертификатов

**Где.** `ansible/group_vars/all.yml:76` (`common_tls_mode: mariadb_test`), `ansible/roles/common/defaults/main.yml:70,73-76`,
`ansible/roles/common/tasks/tls.yml:11-61`. Тот же режим закреплён в плане: `docs/CDC_APPLY_SPEED_AWS_PLAN.md:41`
(«TLS-сертификаты из `mariadb-test` (`/usr/share/mariadb/mariadb-test/std_data`)»).

**Что не так.** Роль копирует в `/etc/mysql/tls` файлы `cacert.pem`, `server-cert.pem`, `server-key.pem` из пакета
`mariadb-test`. Это тестовый материал MTR, который лежит в публичном дереве MariaDB (`mysql-test/std_data`),
вместе с ключом CA (`cakey.pem`). Значит:

* `server-key.pem` известен любому, кто поставил `mariadb-test` → пассивный перехват трафика расшифровывается;
  свойство «TLS» у канала source→replica равно нулю;
* ключ CA тоже публичный → любой может выпустить сертификат на `cdc-src`, а CDC-клиент, по собственному
  признанию роли (`common/defaults/main.yml:65-66`: «the CDC client verifies the CA chain, not the hostname»),
  проверяет только цепочку → MITM на потоке binlog, то есть подмена применяемых данных и перехват пароля
  `duckdb_cdc`.

**Доказательство.**

* `ansible/group_vars/all.yml:76` — `common_tls_mode: mariadb_test` (значение по умолчанию для **всех** стендов,
  включая AWS; локальный стенд переопределяет его на `provided` в `group_vars/local.yml:21`);
* `common/tasks/tls.yml:35-42` — копирование `cacert.pem` в `ca.pem`, `:44-61` — `server-cert.pem`/`server-key.pem`,
  источник задан в `common/defaults/main.yml:73-76`;
* `mariadb/templates/99-cdc-source.cnf.j2:26-28` подключает эти файлы как `ssl-cert`/`ssl-key`/`ssl-ca`, то есть
  источник действительно поднимает SSL именно на них;
* `mariadb/tasks/verify.yml:25` требует `have_ssl == 'YES'` — проверяется факт TLS, но не его качество;
* публичность материала: `mysql-test/std_data/cacert.pem` и `mysql-test/std_data/cakey.pem` — файлы публичного
  дерева MariaDB (см. ссылки в конце раздела);
* `docs/local-stand.md:339-341` утверждает, что «CDC-клиент проверяет сертификат источника по этому CA» — на AWS
  это утверждение неверно по существу: проверять нечего, CA известен всем.

**Риск.** Защита CDC-канала на AWS — фикция при формально выполненных проверках роли. Опаснее всего то, что
документация и `REQUIRE SSL` создают ложное чувство защищённости: следующий читатель не будет искать MITM.

**Как исправить.**

1. Поставить `common_tls_mode: generate` (режим уже реализован, `tls.yml:63-183`) или `provided` по умолчанию,
   а `mariadb_test` разрешить только явным `-e` для одноразового стенда.
2. Добавить в `mariadb/tasks/source.yml` assert, который падает при `common_tls_mode == 'mariadb_test'`, если
   `cdc_node_role == 'source'` и стенд не помечен как одноразовый (например, `stand_throwaway: true`).
3. Для `duckdb_cdc` заменить `REQUIRE SSL` на `REQUIRE X509` + `REQUIRE ISSUER`/`SUBJECT` (`users.sql.j2:12-13`,
   `mariadb_accounts` в `defaults/main.yml:89-90`) и включить в клиенте плагина проверку имени, а не только цепочки.
4. Записать в `docs/local-stand.md` и `docs/CDC_APPLY_SPEED_AWS_PLAN.md`, что `mariadb_test` — не защита, а
   удобство, и что для любого стенда с внешним трафиком нужен `generate`.

### S2. medium — пароли БД в argv

**Где.**

* `ansible/roles/bench/tasks/prepare.yml:48,72`, `run.yml:49`, `live.yml:49`, `paced.yml:71`, `drain.yml:58` —
  `--mysql-password={{ bench_password }}` в argv sysbench;  <!-- secret-scan: allow: synthetic example in a review report -->
* `ansible/roles/proxysql/tasks/verify.yml:34,62` — `-p{{ proxysql_app_password }}` в argv `mariadb`;
* `local/up.sh:332,345`, `local/status.sh:199,203`, `local/check-routing.sh:26,31` —
  `compose exec -T -e MYSQL_PWD="$PROXYSQL_ADMIN_PASSWORD"` (значение уходит в argv CLI `docker compose`).

**Что не так.** Пароль виден в `ps aux`, в `/proc/<pid>/cmdline` и в любом аудите, который логирует командные
строки. Файловых прав, которые защищали бы argv, не существует. На AWS у клиента один пользователь, поэтому там это
теоретически; на homelab-машине и на control host (где гоняются локальные скрипты) это реальный локальный канал.

**Доказательство.** В самом репозитории уже есть правильный образец: `bench/lib/common.sh` (функции
`bench_client_sql`, `bench_proxy_sql`, `bench_sysbench_prepare`/`_run`) передаёт пароль только через env
(`MYSQL_PWD="$X" docker exec -e MYSQL_PWD`), и в argv его нет. Значит проблема
не в отсутствии решения, а в том, что половина кода его не использует. Там же, где пароль всё-таки в argv,
`no_log: true` (`prepare.yml:57`, `verify.yml:42`) прячет его только из вывода Ansible — в `ps` он остаётся.

**Как исправить.** Перевести все `command`-задачи на `--defaults-extra-file` (шаблон уже есть:
`cdc_plugin/tasks/snapshot.yml:81-96` и `proxysql/tasks/apply.yml:2-19`, файлы `0600`), либо передавать пароль через
`environment:` + `MYSQL_PWD` без значения в argv. В локальных скриптах заменить `-e MYSQL_PWD="$X"` на форму из
`bench/lib/common.sh`.

### S3. medium — build-контекст без `.dockerignore` уносит секреты на демон

**Где.** `local/compose.yaml:16-20` (`source`), `:35-41` (`replica`), `:61-63` (`client`) — `context: .`; файла
`local/.dockerignore` не существует (`ls` по репозиторию не находит ни одного `.dockerignore`); `local/up.sh:14,58-64`
и `docs/local-stand.md` описывают запуск с `--context homelab`.

**Что не так.** В контексте лежат `local/.env` (4 пароля), `local/secrets.yml` (те же пароли),
`local/runtime/tls/{ca-key,server-key}.pem`, `local/runtime/proxysql/{proxysql.cnf,apply.sql}` (admin-пароль),
`local/artifacts/*.so`. В слои они не попадают, но целиком уходят демону при каждом `build`, а при
`--context homelab` — ещё и по сети, и остаются в builder-кэше homelab. Это повтор находки L2 предыдущего обзора:
**не исправлено** (`.dockerignore` так и не появился).

**Доказательство.** `local/` содержит ровно эти файлы (`ls -la local`), `.gitignore` их прячет от git, но
docker-контекст `.gitignore` не читает. `local/README.md:45` приглашает запускать `./local/up.sh --context homelab`.

**Как исправить.** `local/.dockerignore`: `.env`, `secrets.yml`, `runtime/`, `artifacts/`, `*.tgz`,
`images/mariadb/duckdb-pair/`; либо сузить контексты до `images/mariadb` и `images/client` и поправить
`dockerfile:`/`COPY` соответственно.

### S4. medium — сканер секретов не видит основную форму пароля и сам печатает секрет

**Где.** `scripts/check-secrets.sh:132` (шаблон `password_literal`), `:144-146` (`redact`), `:126-135` (таблица
шаблонов). Тот же скрипт запускается в CI (`ci.yml:76`) и в pre-commit (`.pre-commit-config.yaml:21-26`).

**Что не так, две независимые проблемы.**

1. Шаблон `password_literal|critical||[A-Za-z0-9_]*(PASSWORD|PASSWD|PWD|SECRET|TOKEN)=["']?[A-Za-z0-9]` объявлен
   **без флага `-i`** и требует `=` сразу после имени. Строка `password=hunter2secret` (именно так выглядит  <!-- secret-scan: allow: synthetic example in a review report -->
   `[client]`-конфиг, который проект сам рендерит: `ansible/roles/bench/templates/source.cnf.j2:5`,
   `replica.cnf.j2:5`, `proxysql/templates/admin.cnf.j2:6`) не детектируется вообще. Ловится только
   `PASSWORD=` в верхнем регистре, что в реальных конфигах встречается редко.  <!-- secret-scan: allow: synthetic example in a review report -->
2. `redact()` маскирует только серии `[A-Za-z0-9+/]{24,}`, а строку режет по 200 символам. Любой секрет короче
   24 символов попадает в вывод **целиком** — то есть в лог GitHub Actions и в вывод pre-commit.

**Доказательство (воспроизводимо).** Скрипт прогнан на синтетическом git-репозитории в `/tmp` (в репозиторий
ничего не писалось):

```
# client.cnf:  [client] / user=bench / password=hunter2secret  <!-- secret-scan: allow: synthetic example in a review report -->
$ bash scripts/check-secrets.sh --path /tmp/secscan --quiet
CRIT  aws.sh:1   [aws_secret_access_key_value] AWS secret access key value: AWS_SECRET_ACCESS_KEY=abcd1234efgh5678  <!-- secret-scan: allow: synthetic example in a review report -->
CRIT  env_list.sh:1   [password_literal] password literal in code or template: BENCH_PASSWORD=hunter2secret  <!-- secret-scan: allow: synthetic example in a review report -->
CRIT  grant.sql:1   [identified_by_literal] ... IDENTIFIED BY 's3cr3tvalue';  <!-- secret-scan: allow: synthetic example in a review report -->
WARN  vars.yml:1   [yaml_password_literal] ... db_password: hunter2yaml  <!-- secret-scan: allow: synthetic example in a review report -->
== check-secrets: 6 file(s) scanned, 3 critical, 1 warning(s) ==
```

Пробелы между колонками в блоке сжаты, тексты строк и вердикты — как в реальном прогоне. Файла `client.cnf`
в выводе нет — при том что именно такой файл проект и создаёт. И три найденных секрета напечатаны открытым
текстом (значение `abcd1234efgh5678` короче 24 символов).

**Риск.** Гейт пропускает ровно тот формат, который проект использует для хранения паролей (`*.cnf` с
`password=`), и, срабатывая, публикует секрет в логе, который читают все, у кого есть доступ к Actions.  <!-- secret-scan: allow: synthetic example in a review report -->
Это худший вариант: ложное «зелено» плюс канал утечки.

**Как исправить.**

* добавить `-i` и разрешить `:`/пробелы вокруг разделителя: `-i` +
  `[A-Za-z0-9_.-]*(password|passwd|pwd|secret|token|api_key)[[:space:]]*[:=][[:space:]]*["']?[^[:space:]"'$]{6,}`;
* заменить стратегию вывода: печатать `<redacted>` вместо значения (совпадение показывать только как
  `***N chars***`), а в отчёте оставлять `path:line` и имя шаблона;
* добавить регрессионные фикстуры (как в этом разделе) в `tests/secrets.sh` — сейчас он лишь оборачивает тот же
  скрипт (`tests/secrets.sh:39-54`) и повторяет его слепоту;
* отдельно прогнать сканер по `local/runtime/*` и `ansible/secrets.yml` вручную с `--include-ignored`, чтобы
  убедиться, что после исправления он их видит.

### S5. low — история git не сканируется, в CI доступен один коммит

**Где.** `scripts/check-secrets.sh:12-13` (честно сказано: «A clean run does not mean the git history is clean»),
`ci.yml:29-31` (`fetch-depth: 1`).

**Что не так.** Секрет, добавленный и удалённый в одном PR (или в одном коммите с последующей правкой),
не оставляет следов ни в дереве, ни в индексе — только в истории, которую CI не получает. Ущерб не в «позорной»
истории, а в том, что после удаления файла значение остаётся валидным: ротация не происходит.

**Как исправить.** Отдельный шаг с `fetch-depth: 0` и `gitleaks detect`/`trufflehog git file://. --only-verified`;
или pre-push hook. В `README`/`scripts/README.md` добавить правило: удаление секрета без ротации — не исправление.

### S6. low — реальные адреса и литеральный пароль в `deploy/`

**Где.** `deploy/cdc2_lib.sh:1-9` (`A=/home/ubuntu/...`, `SRC=54.167.74.151`, `REP=54.80.35.36`, `CLI=44.201.142.29`,
`SRC_PRIV=172.31.94.89`, `REP_PRIV=172.31.86.166`, `PKG_DIR=/tmp/claude-1000/-home-ubuntu-aurora-gg-orthus-...`),
`deploy/cdcart_deploy.sh:118` (`mysql -h127.0.0.1 -P6032 -uadmin -padmin`).

**Что не так.** В отслеживаемых файлах лежат публичные IP прошлых стендов AWS, приватные адреса VPC и
операторский путь с именем внутреннего проекта. Публичные адреса AWS переиспользуются: через месяц они
принадлежат другому аккаунту, и скрипт, запущенный «как раньше», стучится в чужие машины. Литеральный `-padmin`
фиксирует дефолтный пароль админского интерфейса ProxySQL — тот самый, который в `local/up.sh:442` до сих пор
рекламируется как рабочий (S21).

**Как исправить.** `deploy/` и `measure/` помечены как legacy в `docs/infra-review.md` — правильнее всего удалить
или вынести в отдельный архив, заменив адреса на `$SRC`/`$REP`/`$CLI` из окружения. Пароль — только
`--defaults-extra-file`.

### S7. low — мёртвый дубль списка грантов

**Где.** `ansible/roles/mariadb/templates/users.sql.j2` (27 строк `CREATE USER`/`GRANT`) — файл не используется
ни одной задачей: `grep -rn 'users.sql.j2' ansible/` даёт только сам файл. Фактический ACL создаётся из
`mariadb_accounts` (`mariadb/defaults/main.yml:70-96`) через `ansible.mysql.mysql_user` (`tasks/users.yml:13-29`).

**Что не так.** Два источника истины для привилегий. Кто-то правит шаблон (он выглядит «настоящим» и содержит
комментарий «Contains passwords: root-only, 0600»), не видит эффекта и расширяет реальные гранты в defaults,
чтобы «совпало». Для security-ревью это худший класс расхождения: ACL меняется, а шаблон врёт.

**Как исправить.** Удалить шаблон или сделать его единственным источником (рендерить и применять с
`no_log: true`), но не держать оба.

### S8. info — гигиена: `no_log: false`, `results/` вне `.gitignore`, `.pyc` в индексе

* `ansible/roles/bench/tasks/setup.yml:41` — единственное место, где `no_log` явно выключен (`no_log: false`).
  Сейчас задача копирует только скрипты, секретов в ней нет; но если в список `loop` попадёт `.cnf` или `.env`
  с паролем, он попадёт в лог молча.
* `.gitignore:25-28` — есть `artifacts/` и `runs/`, но нет `results/`, хотя `bench_controller_results`
  (`bench/defaults/main.yml:12`) и `collect_controller_results` (`collect/defaults/main.yml:11`) указывают на
  `<repo>/results`, а `bench/tasks/publish.yml:23-29` и `collect/tasks/main.yml:80-88` распаковывают туда
  архивы с удалённых хостов. В `meta.txt` пишется `target=<host>:<port>` (`run.yml:38`), в собранных файлах —
  имена узлов и сетевые счётчики: коммит такого каталога публикует топологию стенда (повтор замечания A13-A18,
  но с точки зрения утечки).
* В индексе лежат `ansible/inventory/__pycache__/from_terraform.cpython-315.pyc` и
  `ansible/roles/bench/files/__pycache__/{drain_node,summarize}.cpython-315.pyc`. Они не исполняются
  (`bench/tasks/setup.yml:33-40` копирует явный список файлов), но это непрозрачные бинарные артефакты в
  репозитории, чья ценность — возможность ревью. Корневой `.gitignore` `__pycache__/` не содержит.

**Как исправить.** Убрать `no_log: false`; добавить `results/` и `__pycache__/` в корневой `.gitignore`;
`git rm -r --cached` для трёх `.pyc`.

---

## 3. Права и SQL-доступы

### S9. high — `loader` с `ALL ON *.*` на реплике: пароль общий, TLS нет, порт наружу

**Где.** `local/config/replica-init.sql.tmpl:2-4` (`loader`@`%`, `GRANT ALL ON *.*`),
`ansible/roles/mariadb/defaults/main.yml:92-95` (то же), `mariadb/templates/users.sql.j2:16-18` (то же),
`ansible/roles/mariadb/templates/97-replica-base.cnf.j2:1-10` (ни одного `ssl-*`),
`ansible/roles/proxysql/defaults/main.yml:17` (`proxysql_have_ssl: false`), `local/compose.yaml:51` (`13307:3306`).

**Что не так.** На реплике `loader` — фактический DBA (`ALL` включает `FILE`, `PROCESS`, `SUPER`-подобные права
и запись в `mysql.*`), при этом:

* пароль `loader` — это тот же `bench_password`, что у `bench` на источнике и у `app` на обоих узлах
  (`defaults/main.yml:73,82,94`; `replica-init.sql.tmpl:2-6`);
* TLS у реплики не настроен вообще, а ProxySQL ходит в бэкенды с `have_ssl=false` → пароль передаётся открытым
  текстом;
* порт 13307 опубликован на всех интерфейсах (S14), то есть подключиться может вся LAN.

**Риск и цепочка.** Пароль `bench_password` записан минимум в четырёх местах на диске
(`bench_workdir/source.cnf`, `replica.cnf` — `bench/tasks/setup.yml:43-59`; `snapshot/source.cnf`,
`snapshot/replica.cnf` — `cdc_plugin/tasks/snapshot.yml:81-113`; `proxysql.cnf` и `apply.sql` —
`proxysql/templates/*`), а также проходит через argv sysbench (S2). Утечка любого из них даёт:
`DROP`/`ALTER` на реплике, чтение `mysql.*`, и — после исправления A2 (`chown root:mysql`, `0640`) —
`LOAD_FILE('/etc/mysql/tls/server-key.pem')`, потому что `FILE` есть, а mysqld этот файл читает. То есть
привилегия `ALL` на реплике обнуляет смысл приватного ключа, если его когда-нибудь добавят.

**Доказательство.** `SHOW GRANTS` для `loader` выводится из `ALL ON *.*`; в репозитории это буквально три
независимых места (`replica-init.sql.tmpl:3`, `users.sql.j2:18`, `defaults/main.yml:95`), и все три совпадают.
`97-replica-base.cnf.j2` не содержит `ssl-cert/ssl-key/ssl-ca`, в отличие от источника (`99-cdc-source.cnf.j2:26-28`);
`mariadb/tasks/verify.yml` проверяет `have_ssl` **только** для источника (`:15-32`), у реплики такой проверки нет —
то есть отсутствие TLS на реплике не замечается.

**Как исправить.**

1. Разделить учётки: `loader` → `INSERT, UPDATE, DELETE, CREATE, DROP, ALTER, INDEX` на `cdc_bench.*` только;
   `FILE`, `PROCESS`, `SUPER` не выдавать.
2. Разные пароли: `bench_password`, `loader_password`, `app_password` (сейчас один на троих).
3. Включить TLS на реплике (`ssl-cert/ssl-key/ssl-ca` в `97-replica-base.cnf.j2`) и `REQUIRE SSL` для всех
   не-root аккаунтов; `proxysql_have_ssl: true` (`proxysql/defaults/main.yml:17`).
4. Добавить в `verify.yml` проверку `have_ssl == 'YES'` для реплики — сейчас её нет.

### S10. medium — привилегии `bench` на источнике шире, чем нужно, и включают чтение системных таблиц

**Где.** `ansible/roles/mariadb/templates/users.sql.j2:9-10`, `ansible/roles/mariadb/defaults/main.yml:83`,
`local/config/source-init.sql.tmpl:4-5`.

**Что не так.** `bench`@`%` получает `BINLOG ADMIN`, `SELECT ON *.*`, `RELOAD`, `LOCK TABLES`, `BINLOG MONITOR`
поверх `ALL ON cdc_bench.*`. Лишнее:

* `SELECT ON *.*` — чтение **всех** баз, включая `mysql.global_priv` с хешами паролей всех учёток (в том числе
  root); sysbench читает только `cdc_bench`;
* `BINLOG ADMIN` — `PURGE BINARY LOGS`, то есть возможность снести бинарные логи, на которые опирается CDC:
  поток встаёт, позиция теряется, восстановление — переснимок;
* `RELOAD` — `FLUSH TABLES WITH READ LOCK`, глобальный стоп записи на всём сервере во время чужого замера;
* `LOCK TABLES` — не используется ни одним сценарием роли.

**Доказательство.** Позиция binlog снимается **не** этим пользователем, а root по unix-socket:
`cdc_plugin/tasks/position.yml:40-53` (`login_user: root`, `login_unix_socket`). `SHOW MASTER STATUS` для CDC
делает плагин под `duckdb_cdc` с `REPLICATION SLAVE` (`users.sql.j2:14`). Значит `BENCH` не нужен ни один из
четырёх глобальных грантов.

**Как исправить.** Оставить `GRANT ALL ON cdc_bench.*`; если понадобится лаг — `REPLICATION CLIENT` (минимально
достаточный для `SHOW MASTER STATUS`/`SHOW REPLICA STATUS`). Убрать `BINLOG ADMIN`, `RELOAD`, `LOCK TABLES`,
`SELECT ON *.*` из обоих мест (шаблон роли — и синхронно `local/config/source-init.sql.tmpl`, иначе стенды
разъедутся).

### S11. low — CA-ключ живёт на источнике, создаётся до `chmod`, один сертификат на оба контейнера

**Где.** `ansible/roles/common/tasks/tls.yml:69-78` (`openssl genrsa -out ca-key.pem` — файл создаётся с umask
процесса, `chmod 0600` идёт позже, в `:162-171`), `local/up.sh:242-258` (`umask 077` есть, но `-days 3650` и
один сертификат на `source`, `replica`, `cdc-src`, `localhost`, `127.0.0.1` монтируется в **оба** контейнера).

**Что не так.** (а) Между созданием ключа CA и `chmod 0600` есть окно, в котором `/etc/mysql/tls` (0755,
`tls.yml:4-8`) содержит world-readable `ca-key.pem`; (б) ключ CA остаётся на источнике навсегда (3650 дней) и
не нужен ни mariadbd, ни CDC-клиенту — он нужен только для подписи; кто его прочитает, тот выпустит сертификат
на `cdc-src` и встанет в середину канала; (в) реплика предъявляет сертификат с CN `source` — компромисс одного
контейнера даёт возможность выдать себя за другой.

**Как исправить.** `umask 077` в начале блока `generate`; подписывать и **удалять** `ca-key.pem` с хоста после
выпуска (`shred -u`), хранить его только на control host; отдельные сертификаты для source и replica с
правильными CN/SAN; срок 90-365 дней вместо 3650; зафиксировать процедуру ротации в README.

### S12. medium — `*.so` из `local/artifacts` копируется в каталог плагинов при каждом старте

**Где.** `local/compose.yaml:56` (`./artifacts:/opt/cdc-artifacts:ro`),
`local/images/mariadb/entrypoint.sh:10-16` (`for artifact in /opt/cdc-artifacts/*.so; cp -f ... $PLUGIN_DIR`),
`local/up.sh:137-156` (только предупреждение, и только в режиме `--pair`).

**Что не так.** Любой `.so`, положенный в `local/artifacts`, попадает в `/usr/lib/mysql/plugin/` и будет загружен
mariadbd (для `duckdb_cdc.so` это прямо прописано в `plugin-load-add`, `cdc_plugin/templates/z90-duckdb-cdc.cnf.j2:4`).
То есть каталог внутри git-чекаута является точкой доставки исполняемого кода в контейнер БД, который видит
датадир и TLS-материал. Проверка целостности выключена по умолчанию: `cdc_plugin_so_sha256: ""`
(`cdc_plugin/defaults/main.yml:8`), а `up.sh:363-420` сравнивает sha только с локальной сборкой пары.

**Риск.** Не «удалённый взлом», а расширение поверхности: любой процесс/скрипт/CI, который может писать в
рабочее дерево (а `local/artifacts` не в `.gitignore`-исключениях для инструментов, наоборот — это ожидаемое
место для артефактов), получает исполнение кода от root внутри контейнера при следующем `up.sh`.

**Как исправить.** Проверять sha256 перед копированием и **отказываться** стартовать при несовпадении
(`cdc_plugin_so_sha256` уже есть — сделать его обязательным для копии из `artifacts`); печатать список
скопированного в лог старта; в режиме `analytics` не копировать ничего.

### S13. low — ключ TLS `0600 root:root` при mariadbd под `mysql`, и почему нельзя «починить» через 644

**Где.** `ansible/roles/common/tasks/tls.yml:52-58` (тестовый режим, `mode: "0600"`), `:162-171` (сгенерированный),
`mariadb/templates/99-cdc-source.cnf.j2:26-28`.

**Что не так.** Это уже описано как блокер A2 в предыдущем обзоре (`2026-12-13-pre-bench-review.md:98,146-148`):
`mariadbd` работает под `mysql`, не может прочитать `server-key.pem`, `have_ssl` не поднимается, и
`REQUIRE SSL` у `duckdb_cdc` делает учётку неподключаемой. Здесь важно другое: **очевидное исправление
(chmod 644) переводит A2 в S1** — ключ станет читаемым всем, а в режиме `mariadb_test` он и так публичный.
Правильный фикс ровно один: `owner: root, group: mysql, mode: "0640"`, как уже сделано в
`local/images/mariadb/entrypoint.sh:21-23`.

**Как исправить.** Повторить `root:mysql 0640` в роли (и не забыть, что `FILE`-привилегии тогда становятся
опасны — см. S9).

---

## 4. Сеть

### S14. medium — все порты опубликованы на всех интерфейсах, документация обещает loopback

**Где.** `local/compose.yaml:26` (`"13306:3306"`), `:51` (`"13307:3306"`), `:80` (`"16032:6032"`),
`:81` (`"16033:6033"`). `local/README.md:7-8` при этом пишет `127.0.0.1:13306` / `127.0.0.1:13307`.

**Что не так.** В docker короткая форма `"13306:3306"` означает bind на `0.0.0.0`: порты видны всей локальной
сети. Наружу уезжают: MariaDB source (`bench` с `SELECT ON *.*`, S10), MariaDB replica (`loader` = DBA, S9) и,**
самое неприятное,** admin-интерфейс ProxySQL — полный контроль над маршрутизацией, `stats_mysql_query_digest`
(текст всех запросов приложения) и таблица `mysql_users` с паролями. Плюс сам `local/README.md:12` перечисляет
«порты наружу», но не связывает это с риском.

**Доказательство.** `local/README.md:7-8` против `compose.yaml:26,51`; `docs/local-stand.md:38-41` уже признаёт
проблему текстом («в compose порты опубликованы без адреса … на homelab с публичным интерфейсом это надо
закрывать файрволом») — то есть опасность осознана, но не устранена. Это повтор L4 предыдущего обзора:
**не исправлено**.

**Как исправить.** `127.0.0.1:13306:3306` и так далее (контейнеры друг с другом общаются по сети `cdc-bench-net`,
публикация нужна только для отладки с хоста). Если нужен доступ с другой машины — через ssh-туннель, а не
публикацией. Отдельно: закрыть 16032 административным ACL ProxySQL (`admin_variables.mysql_ifaces` уже
ограничивается в ansible-роли, см. S15).

### S15. low — локальный шаблон ProxySQL слушает `0.0.0.0:6032`

**Где.** `local/config/proxysql.cnf.tmpl:6` (`mysql_ifaces="0.0.0.0:6032"`) против
`ansible/roles/proxysql/templates/proxysql.cnf.j2:7` (`127.0.0.1`).

**Что не так.** Внутри bridge-сети admin-интерфейс должен быть доступен только `localhost` контейнера
(так делает роль); локальный стенд расширяет его на всю сеть контейнеров, а через публикацию 16032 (S14) — и
на LAN. Повтор L14, не исправлено.

**Как исправить.** Скопировать значение из роли: `mysql_ifaces="127.0.0.1:6032"`.

### S16. info — у реплики и ProxySQL нет TLS

**Где.** `ansible/roles/mariadb/templates/97-replica-base.cnf.j2:1-10` (нет `ssl-*`),
`ansible/roles/proxysql/defaults/main.yml:17` (`proxysql_have_ssl: false`),
`local/config/proxysql.cnf.tmpl:16` (`have_ssl=false`).

**Что не так.** TLS есть только на источнике. Трафик `app`→ProxySQL→реплика, `monitor`→бэкенды и загрузка
снимка (`loader`) идут открытым текстом: пароли и данные видны любому, кто может слушать трафик. На AWS это
внутри VPC и одного security group, на homelab — внутри bridge-сети (пока S14 не исправлен — и в LAN).
Само по себе не критично, но вместе с S9/S14 складывается в «пароль DBA в открытом виде по сети».

**Как исправить.** Включить TLS на реплике и `have_ssl=true` в ProxySQL (после S1 — на нормальном CA),
`REQUIRE SSL` для не-root аккаунтов.

---

## 5. CI

### S17. medium — гейт может быть зелёным, не выполнив ни одной содержательной проверки

**Где.** `.github/workflows/ci.yml:38-47`, `scripts/check-repo.sh:12-13` («A missing tool is reported as SKIP
and never fails the run»), `:131-136` (нет `ansible-playbook` → SKIP), `:196-201` (нет PyYAML → SKIP),
`ci.yml:60-73` (нет shellcheck → SKIP).

**Что не так.** `ubuntu-latest` не содержит `ansible`, поэтому `check_ansible` в CI **всегда** пропускается —
синтаксис плейбуков и ролей в CI не проверяется никогда, при том что `ansible`-часть и есть основная логика
стенда. Если `pip install pyyaml` не удался (шаг `:38-47` заканчивается `|| echo 'INFO: ...'`) — пропускается и
yaml. Остаются shellcheck (не для всех файлов) и markdown. То есть «зелёный CI» может означать «ничего не
проверено», а комментарий в шапке (`ci.yml:1-2`: «Cheap, offline gate») читается как обещание проверки.

**Доказательство.** Три независимых SKIP-ветки, каждая из которых возвращает `0`: `check-repo.sh:134-136`,
`:198-201`, `ci.yml:68-71`. Ни одна не влияет на `FAILED`/exit code.

**Как исправить.** Ставить `ansible-core` закреплённой версии и коллекции из `requirements.yml`; в CI включить
режим «SKIP = FAIL» (`--strict-skips`), оставив мягкий режим только для локальной разработки; убрать
`|| echo`-фолбэк, чтобы отсутствие PyYAML валило сборку.

### S18. medium — сторонние actions по плавающим тегам и установка из PyPI без версии

**Где.** `ci.yml:28` (`actions/checkout@v4`), `:34` (`hashicorp/setup-terraform@v3`), `:44-47`
(`python3 -m pip install ... pyyaml`, без версии, с `--break-system-packages`).

**Что не так.** Тег — не иммутабельная ссылка: `v4`/`v3` можно перевесить на другой коммит, и тогда код
третьей стороны исполняется с `GITHUB_TOKEN` (пусть и `contents: read`) до шага сканирования секретов
(`:75-76`) — то есть может править файлы в рабочем дереве и влиять на результат проверки. `pip install pyyaml`
без версии ставит то, что отдаст PyPI в момент запуска, и прямо противоречит комментарию `ci.yml:1-2`
(«no network calls except the action downloads themselves»).

**Что хорошо и подтвердилось:** `permissions: contents: read` (`:15-16`), `persist-credentials: false` (`:31`),
`pull_request` вместо `pull_request_target` (`:8`), секретов в workflow нет вообще:
`grep -n 'secrets\.' .github/workflows/ci.yml` даёт пустой вывод. Это стоит сохранить.

**Как исправить.** Пинить actions на commit SHA с комментарием версии; `pyyaml==6.0.2` (или
`pip install --require-hashes -r requirements-ci.txt`); сканирование секретов — первым шагом, до любых установок.

### S5 (повторно)

История git не сканируется, `fetch-depth: 1` — см. раздел 2.

---

## 6. Зависимости и целостность артефактов

### S19. low — `.deb` и ключ репозитория без проверки контрольной суммы/отпечатка

**Где.** `ansible/roles/proxysql/defaults/main.yml:9` (`proxysql_deb_sha256: ""`) → `proxysql/tasks/install.yml:14-26`;
`ansible/roles/cdc_plugin/defaults/main.yml:11` (`cdc_plugin_deb_sha256: ""`) → `cdc_plugin/tasks/install.yml:69-81`;
`ansible/roles/common/tasks/repo.yml:13-20` и `local/images/mariadb/Dockerfile:21-24` (ключ MariaDB скачивается
по HTTPS и импортируется без сверки отпечатка).

**Что не так.** `checksum:` подставляется только если переменная непустая (`install.yml:18`:
`... if proxysql_deb_sha256 | length > 0 else omit`) — по умолчанию проверки нет. `.deb` ставится как root.
Ключ apt ставится «доверяя URL»: компромисс mariadb.org даёт возможность подписать произвольные пакеты,
которые роль поставит на все узлы. Для сравнения: версии самих MariaDB-пакетов закреплены точно
(`group_vars/all.yml:10-11`, `mariadb/tasks/install.yml:20-30`) — это сделано правильно.

**Как исправить.** Вписать sha256 обоих `.deb` в defaults и сделать пустое значение ошибкой в production-плейбуках;
сверять отпечаток ключа MariaDB (`gpg --show-keys --with-fingerprint`) с опубликованным в документации;
для Dockerfile — `ARG` с ожидаемым отпечатком.

### S20. low — нет lock-файлов: диапазоны Ansible-коллекций и провайдера Terraform

**Где.** `ansible/requirements.yml:5-14` (`ansible.posix >=1.5.0`, `community.docker >=3.8.0`,
`community.general >=8.0.0`, `community.mysql >=3.9.0,<6.0.0`, `ansible.mysql >=5.0.0,<6.0.0`);
`terraform/.gitignore:9-11` — `.terraform.lock.hcl` игнорируется намеренно, диапазон провайдера
`~> 5.40` (`terraform/modules/bench-cluster/versions.tf:7`).

**Что не так.** Коллекции без верхних границ: мажорное обновление `community.general` меняет поведение модулей
(`community.general.archive` используется в `bench/tasks/publish.yml:3-7` и `collect/tasks/main.yml:55-59`),
и один и тот же коммит даёт разные результаты у разных людей. Для Terraform отказ от lock-файла означает, что
сборка провайдера не закреплена: `terraform init` на другой машине поставит другой бинарник в пределах
`~>5.40`. Это не уязвимость сама по себе, но это отсутствие воспроизводимости ровно там, где числа замеров
привязаны к версии пакета.

**Как исправить.** Зафиксировать коллекции точными версиями (или `requirements.lock.yml`, который CI ставит
как есть); коммитить `.terraform.lock.hcl` по env (в `terraform/.gitignore:9-10` комментарий объясняет отказ,
но аргумент «четыре копии» слабее, чем потеря pinning).

---

## 7. Прочее

### S21. info — `up.sh` печатает неверный пароль админки

**Где.** `local/up.sh:442`:
`"ProxySQL 3.0.13  127.0.0.1:16033  admin 16032 (admin/admin from local/.env)"`, при том что пароль —
`openssl rand -hex 16` (`up.sh:181`), то есть заведомо не `admin`.

**Риск.** Читатель либо решит, что пароль сломан, либо (хуже) приведёт `.env` к `admin/admin`, чтобы
соответствовать подсказке, — и админский интерфейс ProxySQL, опубликованный на LAN (S14), получит дефолтный пароль.

**Как исправить.** `admin 16032, пароль в local/.env (PROXYSQL_ADMIN_PASSWORD)`; значение не печатать.

### S22. info — `sh -c` и приём произвольных строк в root-конфиг в `drain_node.py`

**Где.** `ansible/roles/bench/files/drain_node.py:80` (`run(["sh", "-c", "cat " + args.datadir + ...])`),
`:73-77` (`cnf_lines.extend(line for line in args.extra_cnf.split(";"))` — пишется в `/etc/mysql/mariadb.conf.d/`)
при запуске от root (`bench/tasks/drain.yml:148-168`, `delegate_to: replica`).

**Что не так.** Путь склеивается в shell-команду без кавычек, а `bench_drain_extra_cnf` (`bench/defaults/main.yml:46`)
попадает в конфиг mysqld построчно. Оба входа приходят из ansible-переменных, то есть это не сетевой вектор, но
это root-примитив: опечатка или подставленное значение (`-e bench_drain_extra_cnf='...;plugin-load-add=/tmp/x.so'`)
даёт загрузку произвольного плагина или выполнение команды.

**Как исправить.** `subprocess.run(["cat", ...])` без `sh -c`; валидировать `--extra-cnf` регуляркой
`^[a-z0-9-]+=[A-Za-z0-9._/-]+$` и падать на несоответствии.

---

## 8. Что проверено и подтвердилось

Это не «всё хорошо», а «здесь проблемы не нашлось» — с указанием, чем проверено.

**Секреты в git.** История чистая: 7 коммитов, `git log --all --diff-filter=A --name-only` по маскам
`*.pem|*.key|*.env|secrets|id_rsa|*.tfstate|*.p12` даёт только `ansible/secrets.example.yml`, `local/.env.example`,
`ansible/playbooks/_secrets.yml` (промпты) и сам сканер — ни одного файла с реальным материалом; блоков
`BEGIN ... PRIVATE KEY` в истории нет (`git log --all -S`). `.env` и `secrets.yml` в рабочем дереве имеют режим
`0600` и оба в `.gitignore` (`local/.gitignore:1-6`, корневой `.gitignore:10-23`).

**Права в рабочем дереве.** `local/` — `755`, но секретные файлы `600`: `local/.env`, `local/secrets.yml`,
`local/runtime/tls/{ca-key,server-key}.pem`, `local/runtime/config/*.cnf`, `local/runtime/init/*.sql`,
`local/runtime/proxysql/*`; каталог `local/runtime` — `700`, `local/runtime/tls` — `700`; публичные
`ca.pem`/`server-cert.pem` — `644`. Для локального стенда это корректная модель (проверено `ls -la`/`stat`).

**Секреты не попадают в контейнеры через compose.** Пароли не фигурируют в `compose.yaml` вообще: в контейнеры
уходят только `MARIADB_VERSION`/`MARIADB_PACKAGE_VERSION`/`DUCKDB_PLUGIN_PACKAGE_VERSION` (`compose.yaml:10-12,42-45`),
а пароли приходят через файлы, смонтированные как `ro`, и через init-SQL, поданный на stdin
(`up.sh:325-327`). Это правильный выбор: в `docker inspect` и в env контейнера паролей нет.

**Ansible не печатает секреты.** `playbooks/_secrets.yml:14-30` — `vars_prompt` с `private: true`;
`set_fact` с `no_log: true` (`:46-52`); `assert` с `quiet: true` и текстом без значений (`:32-44`).
Шаблоны и копии с паролями закрыты `no_log: true`: `cdc_plugin/tasks/configure.yml:9`, `position.yml:7,24`,
`snapshot.yml:93,110`, `bench/tasks/setup.yml:50,59`, `proxysql/tasks/apply.yml:9,19,25,36`,
`mariadb/tasks/users.yml:29`. Обязательные переменные проверяются на длину (`_secrets.yml:34-38`).
В `ansible.cfg` нет `log_path`, поэтому файлового лога прогона с секретами не создаётся.

**Terraform: входящий трафик закрыт.** `terraform/modules/bench-cluster/main.tf:47-56` — SSH только из
`var.ssh_cidrs`; `:58-63` — всё только между узлами кластера; `0.0.0.0/0` отклоняется валидацией
(`variables.tf:46-55`).
IMDSv2 обязателен (`main.tf:82-85`). `ssh_cidrs` и `key_name` без дефолтов (`variables.tf:37,27`) — то есть
«открыть всем» нельзя по ошибке. Egress `0.0.0.0/0 -1` (`main.tf:65-70`) — единственное послабление, для
стенда оправдано (пакеты, NTP), но стоит помнить: из узла можно ходить куда угодно.

**CI: нет секретов и нет лишних прав.** `grep -n 'secrets\.' .github/workflows/ci.yml` — пусто;
`permissions: contents: read` (`ci.yml:15-16`); `persist-credentials: false` (`:31`); `pull_request` без
`_target` (`:8`); `concurrency` с `cancel-in-progress` (`:11-13`). Workflow ничего не публикует и не трогает
AWS (в шапке это заявлено, и это правда).

**Инструменты проверки.** `scripts/check-secrets.sh` сканирует и дерево, и индекс (`:279-285`), пишет во
`mktemp -d` с `trap` на удаление (`:107-111`), пропускает бинарники (`-I`), симлинки на каталоги отсекает
тест `-f` (`:251`),
`--path` не даёт случайно просканировать не тот каталог. `scripts/check-repo.sh` — `mktemp` + `trap`,
`terraform fmt -check`, `docker compose config -q`, markdown-баланс. Форма подачи (`SKIP` вместо `FAIL`) —
проблема (S17), но сам код аккуратный.

**Плейсхолдеры вместо значений.** `ansible/secrets.example.yml:8-11`, `local/.env.example:6-9`,
`local/config/*.tmpl` (`__BENCH_PASSWORD__` и т. п.) — везде явные заглушки, ни одного рабочего пароля.

**`local/config/proxysql-apply.sql.tmpl` и `runtime/proxysql/apply.sql`** содержат пароли, но рендерятся с
`chmod 600` (`up.sh:260-267`) и подаются на stdin, а не в argv (`up.sh:344-346`) — кроме `MYSQL_PWD` в argv
самого `docker compose exec` (это S2).

---

## 9. Как воспроизвести ключевые проверки

```bash
# 1. S4: сканер и его слепота (ничего не пишет в репозиторий)
rm -rf /tmp/secscan && mkdir -p /tmp/secscan && cd /tmp/secscan && git init -q .
printf '[client]\nuser=bench\npassword=hunter2secret\n' > client.cnf  <!-- secret-scan: allow: synthetic example in a review report -->
printf 'AWS_SECRET_ACCESS_KEY=abcd1234efgh5678\n' > aws.sh  <!-- secret-scan: allow: synthetic example in a review report -->
git add -A && git commit -qm t
bash <repo>/scripts/check-secrets.sh --path /tmp/secscan --quiet
# client.cnf не будет найден; aws.sh будет напечатан вместе со значением
```

```bash
# 2. S10 / S9: что именно выдано
grep -n 'GRANT' ansible/roles/mariadb/templates/users.sql.j2
grep -n 'GRANT' local/config/source-init.sql.tmpl local/config/replica-init.sql.tmpl
grep -n 'priv:' ansible/roles/mariadb/defaults/main.yml

# 3. S14: что опубликовано и на каком адресе
grep -nE '^\s+- "[0-9]+:' local/compose.yaml
grep -n '127.0.0.1' local/README.md

# 4. S1: откуда берутся сертификаты
grep -n 'common_tls' ansible/group_vars/all.yml ansible/roles/common/defaults/main.yml
grep -n 'std_data\|mariadb_test' docs/CDC_APPLY_SPEED_AWS_PLAN.md ansible/roles/common/tasks/tls.yml

# 5. S17/S18: из чего состоит CI
grep -n 'SKIP\|skipped' scripts/check-repo.sh
grep -n 'uses:\|pip install' .github/workflows/ci.yml
```

---

## 10. Ограничения этого обзора

* На homelab ничего не запускалось (запрет задания). Выводы о сети и правах сделаны по файлам конфигурации,
  а не по `ss -ltnp`/`SHOW GRANTS` на живом стенде: расхождение возможно, если стенд поднят со старым
  `runtime/` (он генерируется `up.sh`, а не ansible).
* Образы не собирались и `docker` не вызывался, поэтому реальное содержимое `/etc/mysql/tls` в контейнере и
  фактический `have_ssl` не проверены.
* Наличие/имена файлов в пакете `mariadb-test` (`/usr/share/mariadb/mariadb-test/std_data`) взяты из
  `common/defaults/main.yml:73-76` и `docs/CDC_APPLY_SPEED_AWS_PLAN.md:41`; пакет 13.2.1 на этой машине не
  установлен. Проверить на узле: `ls /usr/share/mariadb/mariadb-test/std_data | head` и
  `openssl x509 -in .../server-cert.pem -noout -subject`. Публичность тестового материала от версии не зависит.
* Kubernetes/облачные IAM-политики, AWS-ключи и состояние `~/.aws` не проверялись — вне репозитория.
* Проверялись только файлы в `main`; PR-ветки и `git stash` не смотрелись.
* Номера строк — по состоянию на момент разбора. `bench/lib/common.sh` в это время правил другой агент
  (в рабочем дереве он изменён), поэтому там я ссылаюсь на имена функций, а не на строки.

---

## Ссылки

* `mysql-test/std_data/cacert.pem` и `cakey.pem` в публичном дереве MariaDB:
  <https://github.com/oOKnops/mariadb-server/blob/main/mysql-test/std_data/cacert.pem>,
  <https://github.com/FebArch/mariadb-server/blob/main/mysql-test/std_data/cakey.pem>
* MariaDB: включение TLS (`ssl_cert`/`ssl_key`/`ssl_ca`):
  <https://mariadb.com/docs/server/security/encryption/data-in-transit-encryption/data-in-transit-encryption-enabling-tls-on-mariadb-server>
* MariaDB: `REQUIRE X509`/`ISSUER`/`SUBJECT` для учётных записей:
  <https://mariadb.com/kb/en/account-management-sql-commands/>
