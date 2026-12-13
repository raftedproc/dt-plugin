# Ревью Ansible-слоя (`ansible/`)

- Дата: 2026-12-14
- Репозиторий: `cdc-bench-infra`, ветка `main`, HEAD `28503be`
- Область: `ansible/` целиком — `ansible.cfg`, `requirements.yml`, `group_vars/`, `host_vars` (отсутствуют), `inventories/`, `inventory/from_terraform.py`, `playbooks/*.yml`, `roles/*` (defaults, tasks, templates, handlers, meta, files, README).
- Режим: статические проверки плюс локальные прогоны `ansible-core 2.20.5` на `localhost`, `terraform console`, репродукция генератора инвентаря с подставным `terraform`. Хосты (homelab, AWS) **не запускались**, на них ничего не менялось, код ролей не правился.
- Отношение к прошлому ревью: `docs/reviews/2026-12-13-pre-bench-review.md` (раздел 2, A1–A18) смотрел снимок до `89da005`. Здесь — независимое ревью текущего дерева (`28503be`): что уже известно, помечено ссылкой на A-номер, что снято — отдельным разделом, остальное — новые находки.

## Как проверялось

| Проверка | Команда | Результат |
|---|---|---|
| Синтаксис всех плейбуков | `ansible-playbook -i inventories/test/hosts.yml playbooks/{site,engine,cdc,bench,teardown,local}.yml --syntax-check` (ANSIBLE_CONFIG=ansible/ansible.cfg) | 6/6 OK — **и при этом R1/R2/R3 не видны** |
| ansible-lint, профиль production | `cd ansible && uvx --from ansible-lint ansible-lint` | `Passed: 0 failure(s), 0 warning(s) in 98 files` |
| Семантика handlers | плей1 с ролью, у которой handler `mariadb restart`; плей2 (`cdc_plugin`-подобный) нотифицирует его | плей2 падает: `The requested handler 'mariadb restart' was not found` (R1) |
| Jinja-цепочки в ролях | прогон `set_fact` с `regex_search(..., '\1')` → `default([], true)` → `list` → `first` на пустой строке и на совпадении | оба варианта работают; A1 из прошлого ревью **исправлен** в `89da005` |
| Тот же `argv: >-` с выражением-списком | прогон `command: argv: >- {{ ['bash','-c','echo ...'] }}` | работает (Ansible восстанавливает тип списка) — **ложная тревога, в отчёт не попала** |
| `update_cache: true` без `cache_valid_time` | чтение `modules/apt.py` (ansible-core 2.20.5) | `changed` не выставляется, только лишний `apt-get update` — в major не попало |
| Форма `terraform output ansible_hosts_yml` | `terraform console` + `yamlencode(...)` | ключи в кавычках (`"source":`), см. R3 |
| Генератор инвентаря на реальной форме вывода | `from_terraform.py --tf-dir terraform/envs/arm-article --terraform /tmp/faketf` с `ansible_hosts_yml` из `yamlencode` | `exit=1`, `inventory from terraform has no 'source' group` (R3) |
| Секреты в argv | чтение `proxysql/tasks/verify.yml`, `bench/tasks/*.yml` | подтверждено (R16, A8) |

## Сводка

**3 блокера, 14 major, 5 minor.** ID сгруппированы по темам, а не по порядку в тексте: R1, R2, R4, R17 — плейбуки и handlers, R3 — инвентарь, R14 — CDC-роль, R7–R9 — локальный стенд, R10/R16/R18 — ProxySQL, R11–R13/R16 — bench, R5–R6 — teardown, R15 — валидация, R19–R22 — гигиена и доки.

| ID | Severity | Где | Суть |
|---|---|---|---|
| R1 | blocker | `playbooks/site.yml:48-56`, `playbooks/local.yml:91-104` | плей CDC без роли `mariadb` нотифицирует её handler → плей падает на первом же изменении конфига |
| R2 | blocker | `playbooks/site.yml:52-55` | `site.yml` не передаёт позицию binlog и не включает `cdc_plugin_capture_position` → assert снапшота падает на чистом стенде |
| R3 | blocker | `ansible/inventory/from_terraform.py:211-217` | инвентарь AWS из `terraform output` не генерируется: regex ждёт незакавыченные ключи, `yamlencode` их кавычит |
| R4 | major | `playbooks/site.yml:36-38,56` + `roles/cdc_plugin/tasks/enable.yml:54-65` | `site.yml` на каждом прогоне сначала **выключает** CDC; при `site_prepare_data=false` не включает обратно |
| R5 | major | `playbooks/teardown.yml:15-28` | `teardown_remove_data=true` недостижим: два assert требуют взаимоисключающих значений |
| R6 | major | `playbooks/teardown.yml:42-50` | teardown не удаляет `duckdb.cnf` (его пишет роль в режиме `so`) и `97-replica-base.cnf`; удаляет `98-duckdb.cnf`, которого роли не создают |
| R7 | major | `group_vars/client.yml:4` + `roles/bench/defaults/main.yml:33-36` | на локальном стенде клиент ходит в `127.0.0.1:6033`, где ProxySQL нет (он в отдельном контейнере) |
| R8 | major | `roles/collect/defaults/main.yml:5` | единственная роль, у которой локальный `group_vars` не выключил установку пакетов; `apt` с `update_cache` в контейнерах |
| R9 | major | `roles/cdc_plugin/tasks/snapshot.yml:42`, `playbooks/teardown.yml:37` | `become: true` на задаче при `ansible_become: false` в контейнере без `sudo` |
| R10 | major | `roles/proxysql/templates/proxysql.cnf.j2:10-18` vs `apply.sql.j2` | `threads`/`max_connections`/`monitor_history` живут только в cnf, который ProxySQL читает лишь при отсутствии `proxysql.db`; restart-handler создаёт видимость применения |
| R11 | major | `roles/bench/files/drain_node.py:68-71` | скрипт `rmtree`-ит `/var/lib/mysql` и только потом копирует снапшот — прерывание уничтожает datadir реплики |
| R12 | major | `roles/bench/tasks/drain.yml:31-39,82-93`, `drain_node.py:93-94` | ожидание сравнивает накопленный `Duckdb_cdc_received` с числом транзакций текущей заливки; `bench_drain_applied_before` читается и не используется |
| R13 | major | `roles/bench/tasks/paced.yml:10-36,120-135,169-184` | `apply_hold=ON` и `duckdb_max_threads` ставятся без `always:` — падение оставляет реплику с замороженным apply |
| R14 | major | `roles/cdc_plugin/tasks/position.yml:31-38` + `snapshot.yml:2-10` | повторный снапшот (force/без маркера) переиспользует **старую** позицию из z90 → изменения между позицией и заливкой теряются |
| R15 | major | `roles/mariadb/tasks/source.yml:31-42`, `replica.yml:11-22`, `duckdb_engine/tasks/configure.yml:22-33`, `cdc_plugin/tasks/configure.yml:12-23` | валидация конфига идёт от root через `mariadbd --help`: права `mysql` не проверяются, плагинные переменные и `.so` не проверяются вовсе |
| R16 | major | `roles/proxysql/tasks/verify.yml:33-34,61-62`, `bench/tasks/{prepare,run,live,paced,drain}.yml` | пароли в argv (`-p…`, `--mysql-password=…`) — видны в `ps`/proc; `no_log` этого не закрывает (A8 подтверждается) |
| R17 | major | `roles/mariadb/handlers/main.yml:2-19` | при `mariadb_manage_service: false` и пустом `mariadb_container_name` ни один handler не срабатывает молча |
| R18 | minor | `roles/proxysql/tasks/verify.yml:91-94` | текст digest захардкожен отдельно от `proxysql_verify_query` — при переопределении запроса проверка не может пройти |
| R19 | minor | `ansible/inventory/__pycache__/*.pyc`, `roles/bench/files/__pycache__/*.pyc` | байткод закоммичен; `ansible/.gitignore` не покрывает `__pycache__` |
| R20 | minor | `roles/cdc_plugin/templates/z90-duckdb-cdc.cnf.j2:9`, `roles/proxysql/templates/proxysql.cnf.j2:6` | экранирование пароля в my.cnf (`\"`) и `admin_credentials` через `:` — пароль с кавычкой/двоеточием ломает конфиг |
| R21 | minor | `roles/bench/defaults/main.yml:30,32`, `roles/bench/tasks/drain.yml:163-168` | `bench_source_port`/`bench_replica_port` ссылаются на несуществующие `source_port`/`replica_port`; `register: bench_drain_runs` затирает одноимённую переменную роли |
| R22 | minor | `roles/{bench,collect,cdc_plugin,duckdb_engine}/README.md`, `ansible/README.md` | доки разошлись с кодом (типоразмер фикстуры, дефолт `collect_controller_results`, `cdc_plugin_source_password`, «16G», «changed=0») |

---

## 1. Плейбуки: порядок, handlers, теги

### R1 (blocker). Плей CDC без роли `mariadb` → «handler not found»

`roles/cdc_plugin` и `roles/duckdb_engine` объявляют свой `handlers/main.yml` пустым (там только комментарий: «The restart handlers live in the mariadb role»), а `notify: mariadb restart` ставят:

- `roles/cdc_plugin/tasks/install.yml:43-50` (копия `duckdb_cdc.so`),
- `roles/cdc_plugin/tasks/configure.yml:2-10` (шаблон `z90-duckdb-cdc.cnf`).

Handler с таким именем определён только в `roles/mariadb/handlers/main.yml:2-7`. Ansible собирает handlers **на плей**, а не на плейбук. В двух плеях роль `cdc_plugin` подключена **без** `mariadb`:

```yaml
# playbooks/site.yml:48-56
- name: Initial snapshot and CDC catch-up
  hosts: replica
  tags: [cdc, bench]
  roles:
    - role: cdc_plugin
      vars:
        cdc_plugin_bootstrap_snapshot: true
        cdc_plugin_enable: true
      when: site_prepare_data | bool
```

```yaml
# playbooks/local.yml:91-104 — то же самое, roles: только cdc_plugin
```

Доказательство (ansible-core 2.20.5, плей1 с ролью-владельцем handler'а, плей2 с `notify`):

```
TASK [change the cdc config] ***************************************************
[ERROR]: The requested handler 'mariadb restart' was not found in either the main
handlers list nor in the listening handlers list
```

Ошибка возникает в момент `notify`, а не в конце прогона, то есть плей обрывается сразу после отрендеренного `z90`. Срабатывает это на **первом** прогоне: на чистом стенде `configure.yml` меняет файл (появляется позиция) и `install.yml` копирует `.so`. На повторном прогоне с неизменным конфигом notify не срабатывает — поэтому «повторный прогон даёт changed=0» ничего об этом не говорит.

Почему это не поймали: `--syntax-check` handlers не резолвит, `ansible-lint` — тоже (это межплеевая семантика). Локальный стенд проверялся в engine-only режиме (`local/artifacts` пуст → плей CDC пропускается по `when`), а `site.yml` на AWS не запускался — обе ветки кода просто не исполнялись.

Как исправить (любой из вариантов, лучше первый):
1. Объявить зависимость в мете: `roles/cdc_plugin/meta/main.yml` → `dependencies: [{role: mariadb}]` (и то же для `duckdb_engine`) — тогда handler всегда в плеe. Либо перенести три handler'а в общий маленький файл и `import_tasks: ../mariadb/handlers/main.yml` из обеих ролей.
2. Не разрывать плей: в `site.yml` вынести снапшот в тот же плей, где уже есть `mariadb`/`duckdb_engine` (роль `cdc_plugin` там уже применена), а в `local.yml` вернуть `mariadb` в плей CDC.
3. Минимум — дать `cdc_plugin` собственный handler `Restart MariaDB (CDC)` с телом `ansible.builtin.service`/`docker_container`, чтобы роль не зависела от чужого плея.

### R2 (blocker). `site.yml` не может снять начальный снапшот

`site.yml` включает bootstrapping (`cdc_plugin_bootstrap_snapshot: true`), но не даёт ни позиции binlog, ни разрешения её снять. В `site.yml:52-55` нет ни `cdc_plugin_source_file`/`_position`, ни `cdc_plugin_capture_position`; дефолты — пустые строки и `false` (`roles/cdc_plugin/defaults/main.yml:32-34`). Дальше `snapshot.yml:12-21`:

```yaml
- name: Require a binlog position for the snapshot
  assert:
    that:
      - cdc_plugin_effective_file | length > 0
      - cdc_plugin_effective_position | length > 0
```

На чистом хосте `z90` ещё нет, переиспользовать нечего (`position.yml:31-38`), `capture` выключен → обе переменные пустые → плей падает с `cdc_plugin_bootstrap_snapshot needs a binlog position`. То же ждёт `enable.yml:27-39`. То есть документированный «полный» прогон `site.yml` (README `ansible/README.md:37-54`) в принципе не доводит стенд до рабочего CDC: либо падает на позиции, либо (если позицию передать руками) — на R1.

Признак, что автор знал про требование: в `playbooks/local.yml:99-101` ровно этих двух строк хватает, а именно `cdc_plugin_capture_position: true` — и её нет в `site.yml`.

Как исправить: в `site.yml` для плейя снапшота добавить `cdc_plugin_capture_position: true` (источник на этом этапе простаивает: фикстура уже залита) **или** вынести позицию в переменные и требовать их при `site_prepare_data=true`. Плюс `assert` на входе плейбука, чтобы ошибка была одна и понятная, а не в середине роли.

### R4 (major). `site.yml` штатно гасит CDC; `site_prepare_data=false` оставляет его погашенным

В первом плеe реплики роль запускается с `cdc_plugin_enable: false` (`site.yml:36-38`). `enable.yml:54-65` в этом случае делает `SET GLOBAL duckdb_cdc_enabled=OFF`. Дальше:

- `site_prepare_data=true` (по умолчанию): плей R1/R2 снова включает CDC → **каждый повторный** прогон `site.yml` даёт минимум два `changed` (OFF в первом плеe, ON в третьем), то есть обещание «повторный прогон changed=0» (`ansible/README.md:104-114`) для `site.yml` неверно;
- `site_prepare_data=false` (документированный режим «только провижининг», `ansible/README.md:100-102`): снапшот-плей пропущен по `when`, **никто CDC не включает** — на уже работающем стенде поток молча останавливается, и в отчёте прогона это видно только как `changed: duckdb_cdc_enabled`.

Проверка: `grep -n cdc_plugin_enable playbooks/site.yml` → только `false` в первом плеe и `true` во втором, который под `when: site_prepare_data`.

Вдобавок теги плея `tags: [mariadb, engine, cdc]` (`site.yml:30`) применяются ко всем задачам плея, поэтому `--tags engine` или `--tags mariadb` на `site.yml` тоже проходят через `cdc_plugin` и гасят поток — это не то, что обещает таблица тегов в README.

Как исправить: не выключать CDC в плеe, который «просто ставит конфиг». Варианты: (1) в первом плеe не вызывать `enable.yml` вовсе — например, отдельным тегом/переменной `cdc_plugin_manage_switch: false`; (2) заменить пару OFF/ON на «выключить только если просили явно» (`cdc_plugin_enable: false` передавать осознанно, а не как дефолт плея); (3) вынести управление потоком из роли в отдельный плей с тегом `cdc-switch`, который не попадает в `--tags engine`.

### R17 (major). Handler, который не сработает молча

`roles/mariadb/handlers/main.yml:2-19`:

```yaml
- name: Restart MariaDB
  ...
  when: mariadb_manage_service | bool
- name: Restart MariaDB container
  ...
  when:
    - not mariadb_manage_service | bool
    - mariadb_container_name | length > 0
```

В локальном стенде `mariadb_manage_service: false` (`group_vars/local.yml:23`), и всё держится на `mariadb_container_name`, который задан **только в инвентаре** (`inventories/local/hosts.yml:23,30`), а не в `group_vars/local.yml`. Если инвентарь заменят на `inventories/test` или добавят новый контейнер без этого host-var, оба handler'а будут skipped: конфиг отрендерится, notify пройдёт, перезапуска не будет и **никакого предупреждения** тоже (второй handler просто skipped). Плюс третий handler «Wait for the MariaDB container to become healthy» тогда тоже не выполнится.

Как исправить: `assert` в начале `mariadb/tasks/main.yml`: «`mariadb_manage_service` false ⇒ `mariadb_container_name` непустой», и/или перенести `mariadb_container_name` в `group_vars/local.yml` (по умолчанию `cdc-bench-{{ inventory_hostname }}`).

### R15 (major). «Валидация конфига» валидирует не то и не от того пользователя

Все четыре роли «проверяют» конфиг одинаково (`mariadb/tasks/source.yml:31-42`, `mariadb/tasks/replica.yml:11-22`, `duckdb_engine/tasks/configure.yml:22-33`, `cdc_plugin/tasks/configure.yml:12-23`):

```yaml
- name: Validate the source configuration
  ansible.builtin.command:
    argv: ["{{ mariadb_server_binary }}", --defaults-file=/etc/mysql/my.cnf, --help]
  register: mariadb_source_config_check
  changed_when: false
  failed_when: (mariadb_source_config_check.rc | default(1) | int) != 0
```

Что это не проверяет:

1. **Права.** Команда запускается от root (глобальный `ansible_become: true`), поэтому файлы, читаемые только root, для неё валидны. Именно так проходит A2: `ssl-key=/etc/mysql/tls/server-key.pem` с `owner: root, group: root, mode: "0600"` (`common/tasks/tls.yml:162-171`) — `--help` от root доволен, а `mariadbd` под `mysql` не поднимется. То же для datadir/socket/tmpdir: любая ошибка прав вылезает не здесь, а как падение handler'а `Restart MariaDB` или 180-секундный таймаут `wait_for` в `source.yml:47-52`.
2. **Плагинные опции.** `--help` не поднимает сервер и не регистрирует переменные плагинов, поэтому `duckdb-*`/`duckdb-cdc-*` в `99-duckdb-tuning.cnf`/`z90-duckdb-cdc.cnf` отвалидировать нельзя (а именно там живут почти все настройки замера). Непонятно и то, как `--help` отреагирует на `duckdb-memory-limit` до загрузки `ha_duckdb.so` — если «unknown variable», валидация даст ложный отказ; если молча, то и настоящий опечаточный параметр пройдёт.
3. **Сам модуль.** Битый `ha_duckdb.so`/`duckdb_cdc.so` (нет `libatomic1`, собран под другую `DUCKDB_PLUGIN_API_VERSION`) валидацией не ловится вообще: `plugin-load-add` исполняется только при старте. Настоящая защита — assert'ы `duckdb_engine/tasks/verify.yml:13-22` и `cdc_plugin/tasks/enable.yml:107-116`, но первый прогон до них доходит уже после рестарта.
4. **Порядок правильный, польза нулевая.** Валидация стоит **после** `template` (который уже нотифицировал restart) и **до** `meta: flush_handlers` — это правильно. Но `failed_when: (rc | default(1) | int) != 0` эквивалентно «rc != 0», то есть `command` делает это и так; строка создаёт впечатление дополнительной проверки. Если хочется реальной проверки — `mariadbd --defaults-file=... --validate-config` (если сборка его поддерживает) либо короткий запуск на отдельном порту с `--skip-networking` под `become_user: mysql`.

Как исправить: (1) запускать проверку с `become_user: mysql` (или хотя бы `stat` ключевых файлов с `runas`-проверкой чтения), чтобы права совпадали с рабочим пользователем; (2) добавить отдельную задачу, которая от имени `mysql` делает `test -r` для `ssl-key`, datadir и socket; (3) для плагинов после рестарта уже есть `SHOW ENGINES`/DUCKDB_CDC — оставить их обязательными и убрать из `verify.yml` `failed_when: false` (`duckdb_engine/tasks/verify.yml:10`), чтобы «запрос не выполнился» нельзя было принять за «ok».

---

## 2. `cdc_plugin`: позиция, снапшот, включение

### R14 (major). Повторный снапшот переиспользует старую позицию

`position.yml:31-38`:

```yaml
- name: Reuse the position already written in the configuration
  set_fact:
    cdc_plugin_effective_file: "{{ cdc_plugin_existing_file }}"
    cdc_plugin_effective_position: "{{ cdc_plugin_existing_position }}"
  when:
    - cdc_plugin_effective_file | length == 0
    - cdc_plugin_existing_file | length > 0
    - cdc_plugin_existing_position | length > 0
```

Это же срабатывает, когда снапшот снимают заново: `cdc_plugin_force_snapshot=true` или удалённый `cdc-snapshot.done` (`snapshot.yml:2-10` → `snapshot.yml:7-8`). Таблицы на реплике при этом `DROP`-аются и заливаются свежими данными источника на момент T1, а CDC потом запускается с позиции T0 < T1. Всё, что изменилось между T0 и T1, уже есть в залитых строках и **будет применено ещё раз** (или потеряно, если ключа в DuckDB-таблице нет и апдейт молча не находит строку). Документация обещает «позиция переиспользуется из существующего z90» как удобство (`roles/cdc_plugin/README.md:23-24`), но условие «переиспользовать» должно зависеть от того, снимаем ли мы снапшот.

Как исправить: в `when` для переиспользования добавить `not (cdc_plugin_bootstrap_snapshot and (cdc_plugin_force_snapshot or not cdc_plugin_snapshot_done_file_exists))`, то есть при свежем снапшоте позицию всегда брать новую (`capture`) либо падать с требованием передать её явно.

### Подтверждается A5/A6 (не переоткрываю)

- A5 (маркер `cdc-snapshot.done` переживает пересоздание фикстуры) — по-прежнему так: маркер один на стенд (`cdc_plugin_snapshot_done_file`), привязки к размеру/метке фикстуры нет (`snapshot.yml:169-176`).
- A6 (несогласованный снапшот) — добавляю к нему факт, который в A6 не назван: `snapshot_load.sh:10-13` делает `mariadb-dump --single-transaction` **на каждую таблицу отдельно**, без `--source-data=2`, поэтому у дампа нет своей позиции binlog: позиция (`SHOW MASTER STATUS` в `position.yml:40-104`) и момент чтения таблиц разъезжаются на всё время заливки (для 8×10M строк это минуты-часы). Лечится либо остановкой писателей на всё время снапшота, либо `--source-data` на один общий дамп и позицией из него.

### A4 подтверждается (состояние принимается любым из RUNNING|ERROR|STOPPED)

`enable.yml:67-81`: `until: ... is search('RUNNING|ERROR|STOPPED')` — успехом считается и `STOPPED`, и `ERROR` (последний ловится следующим assert'ом, но `STOPPED` — нет). Плюс `z90` жёстко содержит `duckdb-cdc-enabled=OFF` (`templates/z90-duckdb-cdc.cnf.j2:5`), поэтому включение живёт только в runtime: после рестарта MariaDB CDC выключен, и это надо делать руками (`docs/local-stand.md:407,502` это фиксирует как норму).

---

## 3. Локальный стенд vs AWS

Сравнивал `group_vars/local.yml` + `inventories/local/hosts.yml` + `local/compose.yaml` + `local/images/mariadb/Dockerfile` против `group_vars/all.yml`/`group_vars/{client,source,replica}.yml`.

### R7 (major). `bench_use_proxysql: true` в контейнере, где ProxySQL нет

- `group_vars/client.yml:4` — `bench_use_proxysql: true` для группы `client` (это AWS-решение: ProxySQL стоит на клиенте).
- `roles/bench/defaults/main.yml:33-36` — при этом флаге `bench_target_host: 127.0.0.1`, `bench_target_port: 6033`.
- `inventories/local/hosts.yml:31-37` кладёт host `client` в группу `client` → флаг действует и локально.
- `local/compose.yaml:60-70` — клиентский контейнер без сервисов; ProxySQL — отдельный контейнер (`compose.yaml:72-90`), в сети `cdc-bench-net` под именем `proxysql`, порт 6033 опубликован на **хост** как 16033.

Итог: `ansible-playbook -i ansible/inventories/local/hosts.yml ansible/playbooks/bench.yml -e bench_action=run|live|paced` шлёт sysbench на `127.0.0.1:6033` внутри контейнера клиента — там никто не слушает. `prepare` работает, потому что идёт в `bench_source_host: source` (`inventories/local/hosts.yml:36`, `group_vars/local.yml:49`) — поэтому «локально prepare прошёл» ничего не говорит о прогонах.

Как исправить: `group_vars/local.yml` → `bench_use_proxysql: false` (и тогда локальные прогоны идут в `source`), либо `proxysql_mysql_port: 6033` + `bench_target_host: proxysql`; лучше — вынести `bench_target_host` в переменную, которую группа задаёт явно.

### R8 (major). Единственная роль, которую не выключили для контейнеров

`group_vars/local.yml:16-42` выключает установку пакетов у `common`, `mariadb`, `duckdb_engine`, `bench` — но не у `collect`:

```yaml
# roles/collect/defaults/main.yml:5
collect_install_packages: true
# roles/collect/tasks/main.yml:2-7
- ansible.builtin.apt:
    name: [sysstat, procps]
    state: present
    update_cache: true
```

В контейнерах `sysstat`/`procps` уже стоят (`local/images/client/Dockerfile:6-10`), то есть пакеты не изменятся, но `update_cache: true` на каждом прогоне делает `apt-get update` — на homelab без выхода в интернет это падение задачи (модуль валит прогон при неудачном обновлении кеша), с выходом — лишние секунды и `changed` в отчёте. У остальных ролей для этого есть флаг, здесь его забыли в `group_vars/local.yml`.

Как исправить: `collect_install_packages: false` в `group_vars/local.yml` (и, для симметрии, `collect_install_packages` уже учитывается в задаче — менять роль не нужно).

### R9 (major). `become: true` на задаче в контейнере без sudo

`group_vars/local.yml:7` — `ansible_become: false`, `ansible_user: root`. При этом:

- `roles/cdc_plugin/tasks/snapshot.yml:34-47` — задача «Read the source DDL for every table» с `delegate_to: source_host` **и** `become: true`;
- `playbooks/teardown.yml:34-40` — «Disable CDC before shutdown» с `become: true`.

Task-level `become` перебивает групповую переменную: в ansible-core 2.20.5 `TaskExecutor._set_become_plugin` (`executor/task_executor.py:994-1008`) включает become-плагин по `cvars['ansible_become']`/task.become без сравнения `remote_user` и `become_user`, то есть Ansible выполнит `sudo` даже когда уже root. В образе `local/images/mariadb/Dockerfile:16-31` ставится `ca-certificates curl gnupg lsb-release openssl procps sysstat python3 python3-apt python3-pymysql tini` — **sudo нет**. Результат для локального CDC-плея: `sudo: command not found` на шаге чтения DDL (то есть R1/R2 можно даже не дойти).

Заодно: на AWS это тоже лишнее — `ansible_become: true` уже глобальный (`group_vars/all.yml:21-22`).

Как исправить: убрать `become: true` из обеих задач (достаточно глобального `ansible_become` на AWS и `root` в контейнерах) либо ставить `become: "{{ ansible_become | default(false) }}"`.

### Остальные расхождения (проверено, ломается меньше)

| Что | AWS | Локально | Последствие |
|---|---|---|---|
| `common_tls_mode` | `mariadb_test` (`group_vars/all.yml:76`) | `provided` (`group_vars/local.yml:21`) | ок: `entrypoint.sh:18-24` копирует `/opt/local-tls/*` в `/etc/mysql/tls` при каждом старте контейнера, assert `common/tasks/tls.yml:200-222` проходит. Риск: правка сертификатов на хосте без рестарта контейнера не подхватится, а `ansible` про это не предупредит |
| `mariadb_cdc_user_host` | private IP реплики (`group_vars/source.yml:7-9`) | `%` | ок |
| `cdc_source_hostname`/`address` | `cdc-src` + `/etc/hosts` (`cdc_plugin/tasks/install.yml:142-150`) | `source`/DNS, `cdc_plugin_manage_etc_hosts: false` | ок |
| `proxysql_*` | роль ставится на клиент | роль не входит в `local.yml`; `proxysql_manage_service: false`, `proxysql_container_name: ""` (`group_vars/local.yml:42`), у роли нет `proxysql_container_name` в defaults | ок, пока `proxysql` не запускают из Ansible; при `site.yml` на локальном инвентаре — R17-класс и `verify.yml` в пустоту |
| `mariadb_source_profile` | `article_arm` (20G pool / 4G log) | `mariadb_source_tuning` задан явно (512M) | на `fast-x86` (`m7i.8xlarge`, 16k IOPS) профиль остаётся `article_arm`: `ansible/inventory/from_terraform.py` не выставляет профиль, `group_vars/all.yml` дефолт один. Замеры «по fast-x86» будут с 20G pool и `io_capacity=2000` вместо 64G/8000 — числа несравнимы с заявленной конфигурацией. Лечится `-e mariadb_source_profile=fast_x86` в команде (или host_var в инвентаре) |
| `local_prepare_data` | — | `local.yml:89,104` | ок |

---

## 4. ProxySQL

### R10 (major). Часть настроек из `proxysql.cnf` не применяется никогда

`roles/proxysql/templates/proxysql.cnf.j2:10-18` задаёт `threads`, `max_connections`, `monitor_history`, `have_ssl`; `configure.yml:2-10` рендерит файл и нотифицирует `proxysql restart` (`handlers/main.yml:2-7`). Но ProxySQL читает `/etc/proxysql.cnf` только когда в `datadir` ещё нет `proxysql.db`; на уже работающем инстансе рестарт поднимает конфигурацию **из БД**, а не из файла. Реально применяется только то, что продублировано в `apply.sql.j2`: `mysql-monitor_username/password` (строки 3-4), `mysql-have_ssl` (5), серверы (9-14), пользователи (16-20), правила (22-27). `mysql-threads`, `monitor_history`, `max_connections` в `apply.sql` отсутствуют (`grep -n threads roles/proxysql/templates/apply.sql.j2` — пусто), поэтому `proxysql_threads: 4` и `proxysql_max_connections: 4000` — мёртвые переменные: первый запуск их применит от пакетного cnf, второй и последующие — нет. Handler при этом «успешно» рестартует сервис, создавая ложное впечатление применения.

Отдельно: файл рендерится `0640 root:root` (`configure.yml:2-8`). Если ProxySQL в пакетном юните работает под пользователем `proxysql` (гипотеза, требует проверки на хосте: `systemctl show proxysql -p User`), то на **первом** старте с пустым datadir демон не прочитает конфиг. Проверять на живом стенде, здесь не проверял.

Как исправить: всё, что должно применяться, добавлять в `apply.sql.j2` (`UPDATE global_variables SET variable_value='{{ proxysql_threads }}' WHERE variable_name='mysql-threads'` и т.п.), а restart-handler оставить только для случая «datadir пуст»; либо запускать ProxySQL с `--initial` при изменении cnf (осознанно, с предупреждением в README). Плюс `group: proxysql` и `0640` на cnf, если демон не root.

### R16 (major, часть 1). Пароли в argv у ProxySQL (A8)

`roles/proxysql/tasks/verify.yml:28-38` и `56-67`:

```yaml
argv:
  - mariadb
  - -h127.0.0.1
  - "-P{{ proxysql_mysql_port }}"
  - "-u{{ proxysql_app_user }}"
  - "-p{{ proxysql_app_password }}"     # ← в командной строке
```

`no_log: true` (строки 42, 71) закрывает вывод модуля, но не `/proc/<pid>/cmdline` и `ps aux`: на клиенте (общий узел с бенчмарком) пароль виден любому пользователю на время вызова, и он же попадает в auditd/history обёрток. Та же картина в `bench/tasks/prepare.yml:48,72`, `run.yml:49`, `live.yml:49`, `paced.yml:71`, `drain.yml:58` — там пароль живёт в argv **минуты** (sysbench крутится 300 с).

Как исправить: для проверок ProxySQL — уже отрендеренный `/root/.cdc-bench-proxysql.cnf` (он есть, `apply.yml:2-9`) или отдельный `/root/.cdc-bench-app.cnf`; для sysbench — `--mysql-credentials-file` не существует, поэтому временный `[client]`-файл + `MYSQL_PWD` не поможет из-за `ps`, остаётся только передавать пароль через файл окружения и `sysbench --mysql-host=… --mysql-ignore-errors=…` без пароля (sysbench умеет читать пароль только из строки) — практичный вариант: обёртка, которая подставляет `--mysql-password` из файла непосредственно перед exec, либо запуск sysbench под отдельным пользователем с закрытым `ps` (`hidepid=2`).

### R18 (minor). Проверка правила завязана на захардкоженный текст digest

`verify.yml:91-94`: `WHERE digest_text LIKE 'SELECT id,k FROM sbtest3 ORDER BY k%'`, хотя запрос задаётся переменной `proxysql_verify_query` (`defaults/main.yml:40`). Если переопределить `proxysql_verify_query` (это документировано), проверка не найдёт digest и упадёт с «did not reach hostgroup 30» — при полностью рабочем правиле. Аналогично `sbtest3` захардкожен в `proxysql_verify_query` при `bench_tables` из переменной.

Как исправить: строить LIKE из `proxysql_verify_query` (или искать по `digest` от `SELECT hostgroup, digest_text FROM stats_mysql_query_digest WHERE count_star > 0 ORDER BY count_star DESC LIMIT 1`, сверяя `digest_text` с `proxysql_verify_query` программно).

---

## 5. bench / collect / drain

### R11 (major). `drain_node.py` уничтожает datadir реплики до копирования снапшота

`roles/bench/files/drain_node.py:68-71`:

```python
run(["systemctl", "stop", args.service])
if os.path.exists(args.datadir):          # /var/lib/mysql
    shutil.rmtree(args.datadir)
shutil.copytree(os.path.join(args.snapshot, "mysql"), args.datadir, symlinks=True)
```

Между `rmtree` и концом `copytree` (десятки ГБ) исходных данных реплики нет. Любой сбой — нет места, ошибка чтения, SIGTERM (у задачи `async` в `drain.yml:164` есть таймаут `bench_drain_timeout + 600`), Ctrl-C — оставляет реплику без datadir и без резервной копии: восстановление только из `--snapshot`, который сам скрипт и должен был подложить. `drain.yml:118-146` добавляет риска: MariaDB останавливается `service`-модулем только при `mariadb_manage_service` (строка 123), а `cp -a /var/lib/mysql` (строки 138-146) не проверяет свободное место и не использует `--reflink=auto`, то есть на btrfs/xfs копия делается полным объёмом.

Как исправить: (1) копировать во временный каталог и делать `os.replace` только после успешного `copytree` (или `rsync --link-dest`/`cp --reflink`); (2) сохранять «предыдущий» datadir как `/var/lib/mysql.drain-backup` и удалять его в `always:` только при успехе; (3) `assert` на свободное место (`shutil.disk_usage`) до `rmtree`; (4) в `drain.yml` добавить `become: true` не нужен, но нужен `mariadb_manage_service` assert для локального стенда (иначе копируется живой datadir).

### R12 (major). Ожидание «догнал» сравнивает накопленный счётчик с числом транзакций одной заливки

`drain.yml:82-93` ждёт `Duckdb_cdc_received >= bench_drain_transactions`, где `bench_drain_transactions` — число транзакций **этой** заливки (из лога sysbench, строки 74-80), а `Duckdb_cdc_received` — накопленный счётчик с момента старта CDC. На первом прогоне стенда числа случайно близки, на втором и третьем накопленное уже десятки миллионов → условие истинно сразу, «reader consumed the backlog» ничего не проверяет. Признак, что автор это понимал: `drain.yml:31-39` читает `DUCKDB_CDC_APPLIED` в `bench_drain_applied_before`, но переменная **нигде не используется** (`grep -n bench_drain_applied_before roles/bench/tasks/drain.yml` → только регистрация). Внутри `drain_node.py:93-94` та же ошибка: `received >= args.target_records` при `--target-records = bench_drain_transactions`.

Как исправить: считать дельту: `received_before` и `received_after`, ждать `received_after - received_before >= floor(transactions * 0.99)`; в `drain_node.py` передавать `--target-delta` и опираться на `applied` (то, что реально применилось), а не на `received`.

### R13 (major). `paced.yml` оставляет CDC замороженным при падении

`paced.yml:10-36` ставит `duckdb_cdc_apply_hold=ON`, `duckdb_cdc_reader_max_tps=0` и `duckdb_max_threads={{ bench_paced_max_threads }}`; снимает всё это только в конце (`paced.yml:169-184`) и только если плей дошёл до конца. Сигнатура: у `drain.yml` есть `always:` (строки 179-213) ровно для этого, у `paced.yml` — нет. Падение в середине (таймаут ожидания сэмплера, ошибка sysbench, Ctrl-C) оставляет реплику с `apply_hold=ON`: apply не идёт, лаг растёт, и следующий эксперимент измеряет уже замороженную систему.

Там же: `when: bench_paced_max_threads | int >= 0` (строка 36) истинно всегда, а дефолт `bench_paced_max_threads: 0` (`group_vars/all.yml:154`) означает, что роль ставит `duckdb_max_threads=0` — «авто»/невалидное значение вместо «не трогать». A9 из прошлого ревью фиксирует, что значение не восстанавливается; добавляю ещё и то, что выставляется 0 по умолчанию.

Как исправить: завернуть весь блок в `block/always` и в `always:` снять `apply_hold`, вернуть `reader_max_tps=0` и восстановить `duckdb_max_threads` из зафиксированного до прогона значения; `when` заменить на `bench_paced_max_threads | int > 0`.

### R16 (major, часть 2). Пароли в argv у sysbench

См. раздел 4. Дополнительно к A8: в `bench/tasks/{run,live,paced,drain}.yml` пароль внутри `shell`-скрипта вместе с `no_log: true` — при падении sysbench оператор получает «задача упала» без stderr (он ушёл в `sysbench.txt`, а сама задача цензурирована `no_log`). Для отладки нужен явный `debug: msg={{ result.stderr }}` на файле, или `no_log` только на `--mysql-password` (невозможно) — поэтому разумнее передавать пароль файлом.

### Мелкое, что стоит знать

- `bench/tasks/publish.yml:1-7` и `collect/tasks/main.yml:54-62`: `community.general.archive` всегда `changed` → прогоны `collect`/`publish` никогда не дают `changed=0` (A13 в целом про это).
- `collect/files/collect_node.sh:34-37`: `sar -n DEV 1 SECS`/`iostat … 1 SECS` получают `SECS` как число отчётов, а не секунд; при интервале 1 это совпадает, при `collect_interval != 1` — нет (`collect_interval` в роль передаётся, строка 34 `collect/tasks/main.yml`, но в скрипте не используется: `start_bg mpstat 1 "$SECS"`).
- `bench/files/insert.lua:11-13`: `INSERT IGNORE` со случайным `id` до 2e9 в таблицу с PK — большинство вставок отбрасывается как дубликаты; для insert-сценария числа TPS будут про «попытки», а не про строки.
- `bench/tasks/drain.yml:163-168`: `register: bench_drain_runs` затирает одноимённую переменную роли (`bench_drain_runs: 3`, `defaults/main.yml:42`) — сейчас безопасно (используется до регистрации), но это мина под будущую правку; R21.
- `bench/tasks/paced.yml:209-215`: `summarize.py` на control-хосте не видит `sysbench.txt` (он остался на клиенте) → в `summary.json` paced-прогона нет секции sysbench; `publish.yml` при этом публикует клиентский каталог без `cdc.raw`. Числа собираются из двух каталогов вручную.

---

## 6. `teardown.yml`

### R5 (major). `teardown_remove_data=true` невозможно подтвердить

`playbooks/teardown.yml:15-28`:

```yaml
- name: Refuse to continue without an explicit confirmation
  assert:
    that:
      - teardown_confirm | default('') == 'yes'
- name: Refuse data removal without the second confirmation
  assert:
    that:
      - teardown_confirm == 'REMOVE_DATA'
  when: teardown_remove_data | default(false) | bool
```

Первый assert выполняется всегда и требует `'yes'`; второй требует `'REMOVE_DATA'`. Одно значение не может быть равно обоим, значит ветка удаления данных недостижима: с `-e teardown_confirm=REMOVE_DATA` падает первый assert, с `'yes'` — второй. Документация (`teardown.yml:8-10`, `ansible/README.md:92`) обещает обратное.

Как исправить: или разрешить оба значения в первом assert (`teardown_confirm in ['yes', 'REMOVE_DATA']`), или проверять второй флаг отдельно (`teardown_confirm_remove_data`), или считать «REMOVE_DATA» надмножеством «yes»:

```yaml
- assert:
    that:
      - teardown_confirm in ['yes', 'REMOVE_DATA']
- assert:
    that:
      - teardown_confirm == 'REMOVE_DATA'
  when: teardown_remove_data | default(false) | bool
```

### R6 (major). Список удаляемых файлов не совпадает с тем, что пишут роли

`teardown.yml:42-50` удаляет `z90-duckdb-cdc.cnf`, `99-duckdb-tuning.cnf`, `98-duckdb.cnf`, `/etc/mysql/tls/source-ca.pem`. Сверка с ролями:

| Файл | Кто пишет | Удаляется? |
|---|---|---|
| `z90-duckdb-cdc.cnf` | `cdc_plugin/tasks/configure.yml:2-10` | да |
| `99-duckdb-tuning.cnf` | `duckdb_engine/tasks/configure.yml:12-20` | да |
| `duckdb.cnf` | `duckdb_engine/tasks/configure.yml:2-10` (режим `so`) | **нет** |
| `97-replica-base.cnf` | `mariadb/tasks/replica.yml:2-9` | **нет** |
| `99-cdc-source.cnf` | `mariadb/tasks/source.yml:22-29` | да |
| `98-duckdb.cnf` | никто (это старый путь `deploy/*.sh`, напр. `deploy/cdcart_deploy.sh:93`) | да — мёртвая строка |

Практический эффект: «остановили стенд», но `duckdb.cnf` с `plugin-load-add=ha_duckdb.so` и `duckdb-*` остался → после любого рестарта MariaDB движок снова загружен (и `99-duckdb-tuning.cnf` при этом удалён — состояние полуразобранное). `duckdb_cdc.so`/`ha_duckdb.so` из `/usr/lib/mysql/plugin` тоже не удаляются, хотя заголовок обещает «удалить конфиги, пакеты и данные оставить».

Как исправить: список строить из переменных ролей (`duckdb_engine_config_dir/duckdb_engine_config_file`, `duckdb_engine_tuning_file`, `cdc_plugin_config_dir/cdc_plugin_config_file`, `mariadb_config_dir` + `97-replica-base.cnf`/`99-cdc-source.cnf`) и в `teardown` явно выставить `mariadb_mode`, чтобы выбрать нужный файл; `98-duckdb.cnf` убрать или оставить с комментарием «legacy deploy».

Мелочь рядом: `teardown.yml:35-40` делает `SET GLOBAL duckdb_cdc_enabled=OFF` с `failed_when: false` — если плагина нет, никто не узнает; а если есть, поток останавливается, но `z90` к этому моменту ещё на месте, и следующий старт вернёт `OFF` (что и нужно) — логика в порядке, просто молчаливая.

---

## 7. Инвентарь AWS

### R3 (blocker). `from_terraform.py` не умеет читать собственный `terraform output ansible_hosts_yml`

Terraform-окружения отдают готовый инвентарь (`terraform/envs/arm-article/outputs.tf:82-85`, то же в `fast-x86`, `one-node`, `build`):

```hcl
output "ansible_hosts_yml" {
  value = yamlencode(local.ansible_inventory)
}
```

`yamlencode` в Terraform **кавычит строки-ключи**. Проверено локально:

```
$ printf 'yamlencode({all = {children = {source = {hosts = {src = {ansible_host = "1.2.3.4"}}}}}})
' | terraform console
"all":
  "children":
    "source":
      "hosts":
        "src":
          "ansible_host": "1.2.3.4"
```

Генератор же ищет группы регуляркой по незакавыченному виду (`ansible/inventory/from_terraform.py:211-217`):

```python
for group in REQUIRED_GROUPS:
    if not re.search(rf"^\s+{group}:\s*$", yaml_text, re.MULTILINE):
        if not args.allow_missing_groups:
            raise SystemExit(f"inventory from terraform has no {group!r} group; ...")
```

Репродукция (подставной `terraform`, отдающий ровно такую форму вывода, — данные не менялись, скрипт настоящий):

```
$ python3 ansible/inventory/from_terraform.py --tf-dir terraform/envs/arm-article --terraform /tmp/faketf --stdout
inventory from terraform has no 'source' group; check the roles in terraform/envs/<env>/terraform.tfvars
exit=1
```

То есть документированный путь «AWS: сгенерировать инвентарь из terraform output» (`ansible/README.md:48-49`, `from_terraform.py:13-16`) не работает, а сообщение отправляет искать проблему в `terraform.tfvars`, где роли в порядке. Обходной путь есть, но он не выглядит обходным: `--allow-missing-groups` документирован как «не падать, если групп не хватает» (`from_terraform.py:53-54`) — с ним файл действительно пишется (проверено), но никто не станет применять флаг с противоположным смыслом к исправному выводу.

Вторая проблема того же места: проверка ищет группу в любом месте YAML и не различает `children.source` и host с именем `source`; при инвентаре, где хост назван как группа, проверка ложно пройдёт.

Как исправить:

```python
import yaml
...
if isinstance(raw_yaml, str) and raw_yaml.strip():
    inventory = yaml.safe_load(raw_yaml) or {}
    missing = [g for g in REQUIRED_GROUPS if g not in (inventory.get("all") or {}).get("children", {})]
    if missing and not args.allow_missing_groups:
        raise SystemExit(...)
    yaml_text = raw_yaml if raw_yaml.endswith("\n") else raw_yaml + "\n"
    source = "ansible_hosts_yml"
```

(`PyYAML` уже используется в тестах и CI — `tests/yaml.sh`, `ci.yml:38-47`, так что зависимость не новая.) Плюс: переписать проверку под кавычки `(?:\"|')?`, если не хочется парсить; и убрать `raise SystemExit` из конструктора — лучше `fail_msg`-подобный вывод с перечнем найденных групп.

---

## 8. ansible-lint: чего он не видит

Линт прошёл (0 failures, 98 файлов), `--syntax-check` — тоже. Всё перечисленное ниже проходит мимо обоих, и это не случайность, а классы:

1. **Межплеевая область handlers.** R1 — семантика компиляции плея, линт видит только синтаксис `notify`.
2. **Взаимоисключающие условия в assert.** R5 — линт не вычисляет выражения (`== 'yes'` и `== 'REMOVE_DATA'` в соседних assert'ах).
3. **Согласованность имён файлов между ролями и teardown.** R6 — линт не сверяет `file: path` с путями, которые рендерят другие роли.
4. **Переменные, приходящие из другой группы/инвентаря.** R7, R8, R9, R17 — линт не знает, что `group_vars/client.yml` применится и к локальному инвентарю, что `collect_install_packages` никто не выключил, что в контейнере нет `sudo`.
5. **Смысл `when`.** `bench_paced_max_threads | int >= 0` (R13) всегда истинно; `no-changed-when` такие вещи не ловит.
6. **Секреты в argv.** R16: правилу `no-log-password` достаточно `no_log: true` на задаче — и оно молчит, хотя пароль ушёл в `ps`.
7. **Дублирование текста между переменной и SQL.** R18 — линт не сопоставляет `defaults/main.yml` и `tasks/verify.yml`.
8. **`register` поверх переменной роли.** R21 (`bench_drain_runs`).
9. **Python/bash в ролях.** `files/drain_node.py`, `files/*.sh`, `inventory/from_terraform.py` — ansible-lint их не читает вообще; R3 и R11 живут именно там.
10. **Коммиты байткода.** R19: `__pycache__/*.pyc` в индексе (`git ls-files ansible | grep pyc` → 3 файла), `ansible/.gitignore` `__pycache__` не покрывает; `scripts/check-repo.sh` про `__pycache__` упоминает (`scripts/check-repo.sh:243`), но не в контексте git-индекса.

Отдельно: **в CI линта нет**. `.github/workflows/ci.yml` (весь файл 79 строк) запускает shellcheck, `scripts/check-secrets.sh` и `scripts/check-repo.sh`; ни `ansible-lint`, ни `tests/ansible.sh` (только `--syntax-check`, `tests/ansible.sh:69-105`) в CI не вызываются, хотя `ansible/README.md:138-150` описывает их как проверку. То есть «линт зелёный» — это ручное действие на машине автора с уже установленными коллекциями.

---

## 9. Что уже было в прошлом ревью (не дублирую, но подтверждаю)

| A-номер | Статус на HEAD `28503be` | Комментарий |
|---|---|---|
| A1 (`regex_search` без совпадения) | **исправлен** в `89da005` | текущая конструкция (`default([], true)` → `list` → `first`) проверена на 2.20.5: возвращает `''` и не падает. Переоткрывать не надо |
| A2 (ключ TLS `0600 root:root` при `user=mysql`) | **подтверждаю, всё ещё так**: `roles/common/tasks/tls.yml:52-58,162-171`, `roles/mariadb/templates/99-cdc-source.cnf.j2:26-28` | на AWS это блокер старта/SSL; подробнее в R15 — валидация этого не видит, потому что идёт от root |
| A4 (`STOPPED` принимается за успех; после рестарта CDC выключен) | подтверждаю, см. раздел 2 | |
| A5, A6 (маркер снапшота; несогласованный снапшот) | подтверждаю, см. R14 и примечание про `--source-data` | |
| A8 (пароли в argv) | подтверждаю и расширяю (R16) | |
| A9 (`duckdb_max_threads` не восстанавливается) | подтверждаю и расширяю (R13) | |
| A11 (`--check` не пропускает `vars_prompt`) | уточняю механизм | см. ниже |
| A13 (`changed_when: true` на прогонах) | подтверждаю | к нему R4 (OFF/ON в `site.yml`) |
| A16 (`host_key_checking = False`), A17 (`cdc_plugin_so_sha256` пуст) | подтверждаю | `ansible/ansible.cfg:5`, `group_vars/all.yml:112` |

Про A11 точнее: в неинтерактивном режиме ansible-core пишет `[WARNING]: Not prompting as we are not in interactive mode` и подставляет `default: ''` — проверено; от `--check` это не зависит. Значит: в терминале `--check` **спросит** 4 пароля (утверждение `ansible/README.md:67-69` неверно), а в CI-окружении `--check` пройдёт с пустыми паролями и пропущенным assert'ом (`_secrets.yml:44`). Для `--check` на подготовленном стенде это терпимо (шаблоны в check-режиме не пишутся), но «неинтерактивная проверка» обеспечивается не режимом, а отсутствием tty.

---

## 10. Документы и мелочи

- **R19.** `git ls-files ansible | grep '\.pyc$'` → `ansible/inventory/__pycache__/from_terraform.cpython-315.pyc`, `ansible/roles/bench/files/__pycache__/{drain_node,summarize}.cpython-315.pyc`. Байткод Python 3.15 закоммичен; `ansible/.gitignore` нужно дополнить `__pycache__/` и `.ansible/` (последний создаёт `ansible-lint` в каталоге проекта — я его удалил после прогона).
- **R20.** `roles/cdc_plugin/templates/z90-duckdb-cdc.cnf.j2:9`: `duckdb-cdc-source-password="{{ cdc_password | replace('"', '\\"') }}"`. В option-файлах MySQL/MariaDB внутри кавычек распознаются только `\\ \n \t \b \r \s`; `\"` — не escape-последовательность, поэтому пароль с кавычкой сломает конфиг (а `#` в пароле без кавычек обрежет значение). Либо запретить такие символы `assert`'ом (проще: `ansible.builtin.assert: cdc_password is match('^[A-Za-z0-9]+$')`, у них и так `openssl rand -hex`), либо не экранировать, а валидировать набор символов при генерации секретов.
- **R20b.** `proxysql.cnf.j2:6`: `admin_credentials="{{ admin }}:{{ password }}"` — двоеточие в пароле не экранируется и развалит строку; `openssl rand -hex` безопасен, ручной `secrets.yml` — нет.
- **R21.** `roles/bench/defaults/main.yml:30,32`: `bench_source_port: "{{ source_port | default(3306) }}"`, `bench_replica_port: "{{ replica_port | default(3306) }}"` — переменных `source_port`/`replica_port` в проекте нет (есть `cdc_source_port`, `bench_source_port` в `group_vars/all.yml:66-69`). Сейчас спасает то, что `group_vars` перекрывает дефолт; если строку из `group_vars` убрать, дефолт молча станет 3306 — это и так 3306, но связь с реальной переменной потеряна. И `drain.yml:163-168` (`register: bench_drain_runs`) затирает одноимённую переменную роли.
- **R22.** Доки разошлись с кодом: `roles/bench/README.md:10` — «8000000» строк, в дефолтах `10000000` (`bench/defaults/main.yml:16`); `roles/collect/README.md:14` — дефолт `artifacts/collect`, в коде `{{ repo_root }}/results` (`collect/defaults/main.yml:11`); `roles/cdc_plugin/README.md:12` — переменная `cdc_plugin_source_password`, которой нет (в шаблоне `cdc_password`); `roles/duckdb_engine/README.md:13-14` — «16G», в дефолтах байты `17179869184`; `ansible/README.md:104-114` — «повторный прогон changed=0» верно для `local.yml` без артефакта и для `engine.yml`, но не для `site.yml` (R4) и не для `bench`/`collect` (A13).
- **Секреты «на диске после прогона»** (в дополнение к A8): `proxysql/tasks/apply.yml:2-19` оставляет `/root/.cdc-bench-proxysql.cnf` и `/var/lib/cdc-bench-proxysql-apply.sql` (0600, но с паролями monitor/app); `bench/tasks/setup.yml:43-59` — `source.cnf`/`replica.cnf` с `bench_password`; `cdc_plugin/tasks/snapshot.yml:81-113` — то же на клиенте. Всё 0600, но никто это не убирает; в отчёте о замерах стоит хотя бы перечислить, что пароли лежат на стенде.
- `roles/mariadb/tasks/install.yml:2-7`: `update_cache: true` без `cache_valid_time` — `apt-get update` на каждом прогоне (в `common/tasks/packages.yml:3-8` для этого есть `cache_valid_time: 3600`). На `changed` не влияет, только время.
- `inventories/test/hosts.yml:10-11` и `hosts.example.yml`: в примере AWS-инвентаря нет `ansible_user` в `all.vars`… на самом деле есть (`hosts.example.yml:9`), а вот `from_nodes()` при отсутствии `--ansible-user` подставляет `ubuntu` (`from_terraform.py:224,227`) — ок. Но `from_nodes` не переносит `role` в группы иначе как по `node['role']`, а в примере `hosts.example.yml` группы заданы руками — расхождения нет.

## 11. Гипотезы, которые требуют живого стенда (не проверял)

1. **ProxySQL: `match_pattern` против digest.** `roles/proxysql/defaults/main.yml:35-36` и `README.md:17-18` утверждают, что правило матчит `digest_text`; в `proxy.cnf`/`apply.sql` используется `match_pattern`, который в ProxySQL применяется к **исходному** тексту запроса (`match_digest` — к нормализованному). Для текущих пробных запросов формы совпадают, поэтому правило работает; но запрос, написанный как `SELECT id, k …` (с пробелом), под правило не попадёт. Проверка: `SELECT hostgroup FROM stats_mysql_query_digest WHERE digest_text LIKE '%sbtest3%'` после такого запроса.
2. **ProxySQL читает ли `/etc/proxysql.cnf` после первого старта** — от этого зависит, мёртвая ли R10 целиком или только по части переменных. Проверка: `systemctl show proxysql -p User`, затем изменить `threads` в cnf, рестарт, `SELECT * FROM global_variables WHERE variable_name='mysql-threads'`.
3. **`mariadbd --help` и плагинные переменные** (R15): проверить, падает ли валидация на `duckdb-*`-опциях, когда плагин ещё не загружен, и ловит ли она отсутствующий `ha_duckdb.so` (ожидание: не ловит — тогда assert «DUCKDB=YES» после рестарта единственная настоящая защита, а он появляется только в `verify.yml`).

---

## 12. Проверено и подтвердилось (сводка для приёмки)

- `ansible-playbook --syntax-check` проходит для всех 6 плейбуков с `inventories/test/hosts.yml` при `ANSIBLE_CONFIG=ansible/ansible.cfg` — воспроизведено; **и это не гарантирует ничего из R1/R2/R3**.
- `ansible-lint` (профиль production, `uvx --from ansible-lint`) — 0 failures / 0 warnings / 98 файлов — воспроизведено.
- `regex_search` с backreference на 2.20.5 работает и на пустой строке (A1 снят, код в дереве уже исправлен).
- `argv: >-` с Jinja-списком Ansible восстанавливает как список (проверено прогоном `command`).
- `default` на отсутствующем ключе в цепочке (`x.State.Health.Status | default(...)`) не падает — поэтому handler «Wait for the MariaDB container to become healthy» (`mariadb/handlers/main.yml:21-35`) безопасен для контейнера без healthcheck (в нашем compose healthcheck есть, `local/compose.yaml:3-8`).
- Handler'ы не наследуются между плеями — воспроизведено (основание R1).
- Форма `terraform output ansible_hosts_yml` — ключи в кавычках — воспроизведено через `terraform console`; генератор на этой форме падает (exit=1) и проходит с `--allow-missing-groups` (основание R3).
- Тексты путей и номеров строк в замечаниях сверены с файлами на HEAD `28503be`; `git status` до начала работы был чист по `ansible/` (мои временные файлы — `/tmp/*`, каталог `.ansible`, созданный lint'ом, удалён).

## 13. Ограничения этого ревью

- Homelab и AWS не запускались: ничего про поведение MariaDB/ProxySQL/плагина в рантайме здесь не утверждается без пометки «гипотеза».
- Не проверял `local/`, `bench/`, `terraform/` вне связи с `ansible/`; замечания по ним есть только там, где это меняет поведение ролей (R7-R9, R3).
- Воспроизведения на `ansible-core` младше 2.20.5 не делал: `min_ansible_version: "2.16"` в метах ролей заявляет поддержку старых версий, а поведение `regex_search`/`argv`/`default` там может отличаться (A1 из прошлого ревью — как раз пример).
- Даты/версии (MariaDB 13.2.1, плагин 2.0.1/2.0.2, ProxySQL 3.0.13) взяты из репозитория и не проверялись по внешним источникам.
