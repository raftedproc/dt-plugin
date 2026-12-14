# Ревью финальных фиксов: `86b5bf5`, `56636f3`, `ecea325`, `c9c4e9a`

Предмет: последние четыре коммита `main` — `86b5bf5` («calibration: 10 A/A drain runs…», в нём же
закрытие R1–R13 из `docs/reviews/ansible-review.md`, правки `local/` и `bench/`, тесты
`from_terraform.py`), `56636f3` (ansible-блокеры + имена/лок/rule 90/фикстура в `bench/`),
`ecea325` (использование rule 90 в `run_proxysql.sh`, фолбэки `summarize.py` по данным, размер
фикстуры, тесты) и `c9c4e9a` (`--set NAME=VALUE`). Отчёт-источник задачи: задание lead,
2026-12-14. База для ссылок — `HEAD` = `c9c4e9a`.

Ревью независимое: код не правился, коммитов нет, живой стенд не поднимался. Всё, что можно
проверить без нагрузки, проверено прогоном локально (см. «Что проверено» в конце). В рабочем
дереве параллельно идёт чужая работа (untracked `ansible/roles/grafana/`), в объём она не входила.

## Вердикты по пунктам задания

| # | Вопрос | Вердикт | Severity |
|---|---|---|---|
| 1 | Ansible: собственные handlers `cdc_plugin`/`duckdb_engine`, двойной рестарт, определение `mariadb` | Механизм верен: при `mariadb` в плеe рестартит только она (проверено), fallback работает; но в `duckdb_engine` health-wait ссылается на чужую registered-переменную и падает при срабатывании. Если оба fallback-роли окажутся в одном плеe без `mariadb` — двойной рестарт (сегодня такого плея нет). | major (латентный) / minor |
| 2 | `site.yml` `capture_position` | **Blocker**: новый pre-task assert видит роль-дефолт `false` (role vars в pre_tasks не видны), поэтому дефолтный `site.yml` падает, хотя сам же плей ставит `cdc_plugin_capture_position: true`. | blocker |
| 3 | `from_terraform.py`: `yaml.safe_load` + fallback, кавычки, вложенные группы | Кавычки (`"source":`) теперь принимаются в обоих путях (проверено). Расхождение путей: с PyYAML вложенные группы отвергаются (ложный «missing»), без PyYAML fallback принимает хост, названный как группа (ложный PASS). На этой машине `python3` без PyYAML, то есть реально работает fallback; PyYAML-тесты скипаются и в CI/`make test` не подключены. | minor / nit |
| 4 | Teardown asserts | Оба assert теперь выполнимы одним значением; но `teardown_confirm=REMOVE_DATA` без `teardown_remove_data=true` молча ничего не удаляет, а сам флаг удаляет только CDC-спул (не данные). | nit |
| 5 | `drain_node.py`: swap datadir | Для исключений Python swap корректен (restore проверен прогоном), но SIGTERM/SIGKILL не обрабатывается — docstring обещает restore по SIGTERM, чего нет; restore оставляет сервис остановленным и `z95-drain.cnf`; `os.rename` ломается, если `/var/lib/mysql` — точка монтирования. | minor / nit |
| 6 | `paced.yml` `always` | Для ошибок задач `always` работает; при Ctrl-C (SIGINT) — **нет** (проверено), а сброса в начале плея нет: `apply_hold=ON` остаётся, следующий эксперимент (и `drain.yml` с ожиданием `pending==0`) ломается. | major |
| 7 | `bench --set`: парсинг, восстановление, meta, `--keep-hold` | Парсинг и применение/восстановление работают; **в `meta.json` ничего не пишется**, хотя `--help`, commit message и `docs/features-local-bench.md` это обещают. С `--keep-hold` восстановление молча отключается. Применяется после `preflight` (ошибка в имени «трогает» стенд раньше времени). | major / minor |
| 8 | Lock ownership (token) | Токен/EPERM/start-time/endpoint работают (smoke PASS), но остаются дыры: release сносит чужой лок, если owner-файл нечитаем/исчез; takeover не атомарен в заявленном смысле (стресс: 1 двойной захват на 300 попыток); текущий docker-context не учитывается в имени лока. | minor / nit |
| 9 | rule 90 | Закрыто корректно: `--check` FAIL при active, preflight снимает остаток до нагрузки, C отказывается стартовать, D проверяет, что правило снято; снимок правил переживает `--force-label`. | — (мелкие nit) |
| 10 | `summarize` fallback | Закрыто корректно: выбор по данным, предупреждения с именами колонок, partial-прогоны в excluded с причиной; тесты на новых фикстурах PASS. | — (nit) |
| 11 | `local/.dockerignore` | Ничего нужного не выкинуто: оба Dockerfile `COPY` только из `images/` (проверено), `runtime/`, `.env`, ключи исключены. Утверждение README «в контексте только `images/`» неверно — `config/`, `*.sh`, `compose.yaml` всё равно уезжают. | nit |
| 12 | `local/reset.sh --context` | Работает: контекст уходит и в `down.sh`, и в `up.sh` (проверено подстановкой заглушек). Но `--context=NAME` понимают не все скрипты (см. nit). | — / nit |
| 13 | Порты `127.0.0.1` | Корректно: публикуются на loopback, `LOCAL_BIND_ADDR` переопределяет; на стенде это ничего не ломает (ansible/bench ходят `docker exec`/docker-сетью). Footer `up.sh` всё равно печатает `127.0.0.1` — косметика. | nit |
| 14 | Идемпотентность `up.sh` | В основном да, но есть дыра: после `compose restart proxysql` (пересоздан бэкенд) runtime SQL **не** применяется, хотя комментарий/README говорят, что он нужен именно после рестарта. | minor |
| 15 | Инвентарь: `client` под `local` | На `HEAD` корректно: `ansible-inventory --graph` = `@all → @local → {source, replica, client}`, переменные клиента на месте (`ansible_connection=community.docker.docker`, `cdc_node_role=client`, `mariadb_mode=none`, `bench_use_proxysql=false`); проверено и прогоном плея на копии дерева. Но коммит `86b5bf5` сам был сломан (host `client` без группы) — починен в `56636f3`. | — / nit (история) |

---

## 1. Ansible: handlers и `site.yml`

### 1.1. `site.yml`: pre-task assert не видит role vars — дефолтный прогон падает

**Severity: blocker.** `ansible/playbooks/site.yml:57-85`, `ansible/roles/cdc_plugin/defaults/main.yml:36-38`.

Плей «Initial snapshot and CDC catch-up» в `pre_tasks` проверяет `cdc_plugin_capture_position`
(строка 68), а сам в `roles:` ставит `cdc_plugin_capture_position: true` (строка 83). Роль-параметры
(`roles: - role: X vars:`) в `pre_tasks` и в задачах плея **не видны** — видны только role defaults,
то есть `false` из `defaults/main.yml:38`. Поэтому выражение

```
(... cdc_plugin_source_file ... и ... position ...) or cdc_plugin_capture_position | default(false) | bool
```

всегда `false` на чистом стенде, и `site.yml` с дефолтным `site_prepare_data: true`
(`ansible/group_vars/all.yml:167`) падает в самом начале снапшот-плея.

Доказательство (playbook с реальными defaults роли и реальным выражением; роль-заглушка с
`defaults` из `cdc_plugin`, `vars: cdc_plugin_capture_position: true`):

```
ansible-playbook ... play3.yml            # как в коммите
fatal: [localhost]: FAILED! => {"assertion": "...", "evaluated_to": false,
  "msg": "site.yml takes the initial snapshot ..."}

ansible-playbook ... play3.yml -e cdc_plugin_capture_position=true   # обход -- проходит
ansible-playbook ... play4.yml            # capture_position в vars плея -- проходит
```

Контрольные прогоны, объясняющие причину: в `pre_tasks` `probe_var` (role default) = `default_value`,
а `rp`/`probe_flag` (role vars) = `UNDEF`/`False`; то есть роль-дефолт виден, роль-параметр — нет.

Оговорка для честности: и до `86b5bf5` этот плей на чистом стенде падал — внутри роли на assert в
`cdc_plugin/tasks/snapshot.yml:12-21`, потому что `capture_position` был `false`. То есть регрессии
от рабочего состояния нет, но и заявленный фикс не достигает цели: добавленный `capture_position: true`
не виден проверке, которая должна была «упасть один раз и понятно».

Следствия: (а) заявленный фикс R2 («site.yml спрашивает позицию, как local.yml») не работает;
(б) `fail_msg` предлагает передать `-e cdc_plugin_capture_position=true` — ровно то, что роль уже
ставит, то есть подсказка вводит в заблуждение; (в) `local.yml` не затронут — там нет pre-task, а
роль-параметр `cdc_plugin_capture_position: true` виден самой роли (`ansible/playbooks/local.yml:99-106`).

**Фикс:** продублировать значение на уровне плея (`vars:` плея видны `pre_tasks`), например

```yaml
- name: Initial snapshot and CDC catch-up
  hosts: replica
  vars:
    cdc_plugin_capture_position: true
```

или ослабить assert до `cdc_plugin_capture_position | default(true) | bool` (плей и так только что
включил захват). Первый вариант проверен прогоном и предпочтительнее: значение одно и то же для
pre-task и роли.

### 1.2. `duckdb_engine`: health-wait handler ссылается на чужую переменную

**Severity: minor (латентный, при срабатывании — падение плея).**
`ansible/roles/duckdb_engine/handlers/main.yml:48-54`.

Handler регистрирует `duckdb_engine_container_state` (строка 51), а `until` читает
`cdc_plugin_container_state` (строки 53-54) — copy-paste из `cdc_plugin`. Ansible падает не на
«условие ложно», а на «переменная не определена»:

```
[ERROR]: Task failed: Error while evaluating conditional:
  'cdc_plugin_container_state' is undefined
```

(проверено probe-плеем с `until` на неопределённую переменную). Сработает это только в
container-режиме без роли `mariadb` в плеe. Сегодня такого плея нет: `engine.yml:11-17` и
`cdc.yml:25-31` содержат `mariadb`, поэтому fallback `duckdb_engine` не запускается вовсе — код
мёртвый и одновременно сломанный. Комментарий в шапке (`:5-8`) утверждает обратное («in engine.yml/
cdc.yml … the mariadb role is not in those plays») — это неверно; fallback реально нужен только
`cdc_plugin` (снапшот-плеи `site.yml`/`local.yml`).

**Фикс:** `until: duckdb_engine_container_state...`; переименовать два контейнерных handler'а
(«for the CDC plugin» → «for the DuckDB engine»); поправить комментарий.

### 1.3. Двойной рестарт, если обе роли в одном плеe без `mariadb`

**Severity: nit (латентный).** `ansible/roles/cdc_plugin/handlers/main.yml:24-58`,
`ansible/roles/duckdb_engine/handlers/main.yml:26-63`.

Оба fallback-набора слушают `mariadb restart` и оба включаются при `'mariadb' not in
ansible_play_role_names`. Проверено probe-плеем: роли engine+cdc без mariadb → оба handler'а
выполнились (два рестарта); с ролью, буквально названной `mariadb`, — только её handler (один
рестарт). Сегодня ни один плей репозитория не содержит duckdb_engine и cdc_plugin без mariadb:
`site.yml:28-44` и `cdc.yml:22-31` содержат mariadb, поэтому заявление в комментариях
(«no such play exists») верно, но держится на честном слове — первый же новый плей (например,
«только cdc+engine на local») даст двойной рестарт.

**Фикс:** оставить владельцем рестарта одну роль (например, `cdc_plugin` fallback включать только
если `'duckdb_engine' not in ansible_play_role_names`), либо вынести fallback в отдельную роль
«mariadb-restart» и подключать её один раз; как минимум — тест/линт на такие плеи.

### 1.4. Что проверено и работает

* При `mariadb` в плеe собственные handler'ы ролей действительно пропускаются (`ansible_play_role_names`
  содержит `mariadb`), сервер рестартится один раз — проверено probe-плеем.
* `cdc_plugin` handler'ы используют правильную переменную и в service-, и в container-ветке;
  `mariadb_manage_service`/`mariadb_container_name` берутся с `default(...)`, так что снапшот-плей
  без роли mariadb работает и на AWS (service), и на локальном стенде (container).
* `cdc_plugin_manage_switch` в `site.yml:44`/`local.yml:76` и `when` в `tasks/main.yml:19-21`
  корректно отключают `SET GLOBAL duckdb_cdc_enabled` при провижининге; `enable.yml` по-прежнему
  единственное место, которое трогает runtime-переключатель (и только в снапшот-плее).

---

## 2. `from_terraform.py`: кавычки, вложенные группы, fallback

**Severity: minor (вложенные группы / расхождение путей), nit (остальное).**
`ansible/inventory/from_terraform.py:198-237`.

Заявленное — работает: `yaml.safe_load` принимает `yamlencode` с кавычками, текстовый fallback
тоже (`^\s+(?:"|')?group(?:"|')?:[ \t]*$`), unit-тесты это закрепляют. Прогон на реальных
данных (12 тестов, 2 скипнуты) — OK.

Но путь с PyYAML и fallback расходятся:

```
### system python3 (PyYAML: False)
quoted flat              -> parsed: False missing: ['replica', 'client']
hosts named like groups  -> parsed: False missing: []            <-- ложный PASS (fallback)
nested groups            -> parsed: False missing: []            <-- fallback принимает
### ansible venv python (PyYAML: True)
quoted flat              -> parsed: True  missing: ['replica', 'client']
hosts named like groups  -> parsed: True  missing: ['replica', 'client']
nested groups            -> parsed: True  missing: ['source','replica','client']  <-- ложный FAIL
```

То есть: (а) `groups_in()` смотрит только `all.children`, поэтому валидный инвентарь с группами,
вложенными на уровень глубже (например, `all.children.aws.children.source`), отвергается — это
ложный отказ, причём текстовый fallback тот же вход принимает; (б) без PyYAML хост, названный как
группа, удовлетворяет текстовой проверке. Для текущей формы terraform-выхода (`terraform/envs/*/outputs.tf:23-46`:
хосты — ключи `module.cluster.nodes`, группы — роли) (б) замаскировано: хост `client` существует
только если роль client есть, то есть группа тоже есть. Но (а) — реальная хрупкость: проверка
стала строже, чем сам Ansible.

**Фикс:** искать группы рекурсивно по разобранному дереву (обход `children` на любую глубину) и
использовать результат разбора как единственный источник истины; fallback оставить только для
нечитаемого YAML.

Дополнительно:
* **nit:** на этой машине `python3` (`/opt/homebrew`) без PyYAML, поэтому «авторитетная»
  проверка не работает, а два PyYAML-теста скипаются. `ansible/README.md:162` предлагает ручной
  `python3 -B -m unittest discover …`; в `make test`/CI эти тесты не подключены (`tests/smoke.sh`
  гоняет только tf/ansible/yaml/compose/secrets, `.github/workflows/ci.yml` — secrets/repo checks).
  Стоит добавить discover в CI и отдельный шаг с PyYAML.
* **nit:** сообщение об ошибке (`main`:261-264) говорит «the output did not parse as an inventory»,
  даже если YAML разобрался, но не в `all.children`; итоговая строка `main`:313
  (`value.get('hosts', {})`) упадёт, если значение группы — не mapping.

---

## 3. Teardown asserts

**Severity: nit.** `ansible/playbooks/teardown.yml:19-37, 61-65`.

Главный баг R5 закрыт: `-e teardown_confirm=REMOVE_DATA -e teardown_remove_data=true` проходит оба
assert'а, `-e teardown_confirm=yes` проходит первый и не требует второго. Замечания:

1. `teardown_confirm=REMOVE_DATA` **без** `teardown_remove_data=true`: первый assert доволен
   (строка 22), второй пропускается (`when` строка 37) — teardown останавливает сервисы и убирает
   конфиги, но ничего не удаляет. Человек, набравший `REMOVE_DATA`, ожидает удаления.
2. Единственный потребитель `teardown_remove_data` — удаление CDC-спула (строки 61-65);
   `/var/lib/mysql`, пользователи и фикстура остаются. Текст `fail_msg` (24-26) «delete the data
   as well» это завышает.

**Фикс:** либо `set_fact: teardown_remove_data: "{{ teardown_confirm == 'REMOVE_DATA' }}"` в
первом плеe (тогда REMOVE_DATA подразумевает флаг), либо отдельный assert/варнинг на «REMOVE_DATA
без remove_data»; в сообщении писать «remove the CDC spool».

---

## 4. `drain_node.py`: swap datadir

**Severity: minor (надёжность при сбоях), nit (остальное).**
`ansible/roles/bench/files/drain_node.py:7-13, 87-150, 252-262`.

Что проверено прогоном (импорт модуля, синтетические datadir/snapshot в `/tmp`, без MariaDB):

```
== case 1: normal swap, backup dropped      datadir=[new.ibd], backup/staging gone
== case 2: failure after install -> restore  datadir=[old.ibd], backup gone
== case 3: died between the two renames      datadir restored from backup, staging ready
== case 4: copy fails (ENOSPC)               datadir intact, staging half-tree left
== signal handlers present: False
```

То есть заявленный R11 для **исключений** работает: старый datadir восстанавливается, staging
убирается следующим запуском, проверка свободного места считает пиковое потребление правильно
(staging копируется рядом, переименования места не требуют). Дыры:

1. **SIGTERM/SIGKILL не обрабатывается.** В файле нет `signal`/`try/finally` вокруг сигналов;
   `except Exception` ловит только исключения Python. Docstring (`:7-13`) обещает «SIGTERM from
   the Ansible timeout -- restores the previous datadir» — это неверно. Если процесс убьют между
   `os.rename(datadir, backup)` (`:128`) и `os.rename(staging, datadir)` (`:132`), datadir исчезнет.
   Восстановление из `stage_datadir` (`:100-104`) выполнится только при следующем вызове
   `drain_node.py`, а `drain.yml:18-29` сначала опрашивает реплику (pending==0) и упадёт раньше —
   то есть автоматического recovery нет, нужен ручной запуск/скрипт.
2. **Restore оставляет сервис остановленным и `z95-drain.cnf` на месте** (`:252-262`: stop, restore,
   `return 1`, start нет). На AWS это чинит `always` в `drain.yml:182-216`, но только пока жив
   контроллер и `mariadb_manage_service=true`; при Ctrl-C остаётся остановленная реплика с
   apply-hold в конфиге (та же болезнь, что в п. 5).
3. **Точка монтирования.** `os.rename` для `/var/lib/mysql` не сработает, если это отдельный EBS,
   смонтированный в datadir (`EBUSY`). Terraform модуль тома создаёт
   (`terraform/modules/bench-cluster/main.tf:115`), роли их не монтируют — сегодня предпосылка
   выполняется, но её стоит задокументировать или предусмотреть fallback (copy staging→datadir
   после переименования backup).
4. **nit:** `stage_datadir` (`:100-103`) удаляет оставшийся backup, если datadir существует. Если
   прошлый запуск умер сразу после установки staging, «новый» datadir может быть нерабочим, а
   последняя хорошая копия будет удалена. Лучше сохранять backup до подтверждённого старта
   (он и так удаляется после `wait_service`, но остаток от *прошлого* запуска — нет).

---

## 5. `paced.yml`: `always`

**Severity: major.** `ansible/roles/bench/tasks/paced.yml:234-271`.

Комментарий (строки 234-237) обещает снятие hold/pacing после «failed or interrupted run
(sampler timeout, a sysbench error, Ctrl-C)». Для ошибки задачи `always` действительно
выполняется, а для Ctrl-C — нет. Проверено на ansible-core 2.20.5:

```
TASK [long pause] *** Pausing for 30 seconds
[ERROR]: User interrupted execution
# always не выполнился (маркера ALWAYS RAN в логе нет)
```

Последствия: после Ctrl-C на реплике остаются `duckdb_cdc_apply_hold=ON` (и, возможно,
`duckdb_cdc_reader_max_tps=<paced>`) из `paced.yml:29-36`. У плея **нет** сброса в начале:
весь `apply_hold` в роли — только в block/always (`paced.yml:21-36, 132-147, 181-196, 238-271`),
в `main.yml` нет pre-task'а. Следующий paced/live замер идёт на замороженном apply, а
`drain.yml:18-29` вообще не дождётся `pending==0` — упадёт на первом же ожидании.

**Фикс:** добавить в начало paced-плея (и `drain.yml`) идемпотентный сброс до `block:`

```yaml
- name: Reset the CDC hold before the experiment
  ansible.mysql.mysql_variables: {variable: "{{ item.name }}", value: "{{ item.value }}", mode: global, ...}
  loop:
    - {name: duckdb_cdc_apply_hold, value: "OFF"}
    - {name: duckdb_cdc_reader_max_tps, value: "0"}
```

`always` оставить как быстрый путь. Это же чинит и следующую проблему: «предыдущий прогон
оставил hold». Ещё nit: `always` восстанавливает жёстко `OFF`/`0`, а не значения, которые были
до эксперимента (они не снимаются), — если оператор держал hold осознанно, он будет снят.

---

## 6. `bench`: `--set`

### 6.1. `--set` не пишется в `meta.json`

**Severity: major.** `bench/run_cdc_apply.sh:96-98, 641-649, 675-691`;
`docs/features-local-bench.md:553`.

Обещания: `--help` («recorded in meta.json»), commit message c9c4e9a («writes set_overrides to
meta.json») и `docs/features-local-bench.md:553` («факт пишется в meta.json как `set_overrides`»).
Кода нет: `BENCH_SET_OVERRIDES` только собирается и экспортируется (строки 679-690), ни одного
`bench_meta_set` с ним нет; `tools/write_meta.py` конвертирует только `meta.env`. Проверка:

```
grep -rn 'BENCH_SET_OVERRIDES' bench/   # только определение/append/export в run_cdc_apply.sh
grep -rn 'set_overrides' bench/        # пусто
```

То есть по артефакту нельзя понять, что прогон шёл с тогглом — ровно то, ради чего это писалось.
Сама `docs/features-local-bench.md:574` при этом числит «переключатель должен попадать в meta.env
и паспорт автоматически» как TODO — документ противоречит сам себе.

**Фикс:** в `run_one` рядом с `cdc_backlog_var` (`run_cdc_apply.sh:600-601`) добавить

```bash
if [ -n "${BENCH_SET_OVERRIDES:-}" ]; then bench_meta_set set_overrides "$BENCH_SET_OVERRIDES"; fi
```

(export тогда не нужен, переменная и так видна в подоболочке).

### 6.2. `--keep-hold` молча отключает восстановление `--set`

**Severity: minor.** `bench/run_cdc_apply.sh:641-649, 99`.

`bench_restore_set_overrides` выходит без работы при `BENCH_KEEP_HOLD=1`. `--set` обещает
«the previous value is restored on exit», но с `--keep-hold` стенд остаётся с тогглом, и нигде
это не записано (см. 6.1). `--keep-hold` вообще не описан в `bench/README.md`, сочетание — тем
более.

**Фикс:** не связывать `--set` с `--keep-hold` (флаг про hold/pacing), или как минимум писать
`set_overrides` и `set_overrides_kept=1` в meta и предупреждать в логе.

### 6.3. `--set` применяется после `preflight`

**Severity: minor.** `bench/run_cdc_apply.sh:673-691`.

`preflight` (строка 673) успевает сделать `ensure_source_fixture` (может выполнить
`sysbench prepare/cleanup`!), `bench_measure_source_fixture`, проверки CDC, и только потом
разбирается `--set` (678-691). Опечатка в имени/значении обнаруживается после того, как стенд уже
потрогали. Валидация дешёвая: `bench_cdc_set` проверяет префикс `duckdb_cdc_` и charset значения —
её можно вызвать до preflight (применение оставить после).

Ещё nit: `--set NAME=` (пустое значение) отбивается как «suspicious value», а имя, у которого
значение пустое, — как «does not expose». Сообщения стоит уточнить.

---

## 7. Lock

### 7.1. `bench_lock_release` всё ещё может снести чужой лок

**Severity: minor.** `bench/lib/common.sh:557-583`.

Защита по PID+токену работает (smoke: «a forced-over lock survives the old owner release»), но
если owner-файл **нечитаем** (`[ -r "$owner" ]` ложно: другой пользователь, umask 077, NFS),
код уходит в `else` и удаляет каталог (`:577-580`) — это тот же баг 1.1 из прошлого ревью, теперь
только для нечитаемого файла. То же — если owner-файла нет вовсе: окно между `mkdir` (`:521`) и
`bench_lock_write_owner` (`:546`) у нового владельца, в которое старый процесс на release удалит
его каталог. Окно микроскопическое, но обе ситуации реальны.

**Фикс:** запоминать inode/ctime каталога при захвате и удалять только при совпадении; при
нечитаемом owner-файле — не удалять, а предупреждать (лучше оставить лок, чем снести чужой).

### 7.2. Захват не атомарен в заявленном смысле

**Severity: minor.** `common.sh:489-500`; README (`bench/README.md:104-105`) утверждает, что два
одновременных `--force` «не могут оба стать владельцами».

`bench_lock_take_over` делает `mv dir stale.$$` + `mkdir dir`. Гонка: A сделал `mv` и `mkdir`;
B в этот момент делает `mv` — и уносит **свежий** каталог A, после чего создаёт свой; оба считают
себя владельцами. Стресс-прогон (300 итераций, два одновременных захвата мёртвого лока):

```
both=1 once=299 neither=0
[not releasing ...: it belongs to another run now (owner pid ...); this run lost the lock to --force]
```

То есть 1 из 300 раз оба процесса «взяли» лок (редко, но последствие — два параллельных прогона по
одному стенду). Плюс сообщение выше показывает, что owner-файл одного перезаписан другим.

**Фикс:** самый простой и переносимый — после `bench_lock_write_owner` подождать ~0.1 с и
перечитать owner; если там не наши PID+токен — выйти 75. Надёжнее — сериализовать захват
`python3 -c 'fcntl.flock(...)'` на файле в `BENCH_LOCK_DIR` (python3 и так требуется).

### 7.3. Имя лока не учитывает текущий docker context

**Severity: nit.** `common.sh:344-364`.

`bench_docker_endpoint` берёт endpoint из `BENCH_DOCKER_CONTEXT`/`DOCKER_HOST`, иначе —
`unix:///var/run/docker.sock`. Но если пользователь сделал `docker context use homelab` и не
передал `--context`/`DOCKER_HOST`, CLI пойдёт в homelab, а имя лока будет как у локального сокета —
два способа адресовать один демон дадут разные лока (остаток бага 1.2). **Фикс:** при пустых
`BENCH_DOCKER_CONTEXT`/`DOCKER_HOST` читать `docker context show`/`inspect`, либо явно требовать
`--context`/`DOCKER_HOST` и проверять это.

### 7.4. Что проверено и работает

`bash bench/tests/smoke.sh` — PASS: второй прогон 75 до контейнеров, перехват мёртвого лока,
токен на release, EPERM жив, переиспользованный PID мёртв, один демон через `--context` и
`DOCKER_HOST` = один лок, разные endpoint'ы = разные лока, `.gate`/`.stale.*` не остаются.
`BENCH_LOCK_DIR` по-прежнему на контроллере — ограничение задокументировано в README.

---

## 8. Rule 90

**Severity: — (закрыто корректно).** `bench/lib/common.sh:1249-1298`, `bench/run_proxysql.sh:237-437,
523-641, 751-790`.

Проверено статически и smoke-тестом:

* `--check` (`run_proxysql.sh:318-327`) показывает FAIL при активном rule 90 и PASS для inactive/absent;
  три состояния классифицируются (`bench_proxy_rule90_state`, тест в smoke PASS);
* `preflight` (`:782-789`) для сценариев b/c/d (и `E_VIA_PROXY`) снимает остаток **до** любой
  нагрузки и пишет `proxy_rule90_leftover` в meta (`:684-690`), а если снять не удалось — `bench_die`;
* сценарий C (`:531-547`) отказывается стартовать при активном rule 90;
* сценарий D после снятия правила проверяет состояние (`:620-626`) и делает прогон partial, если
  правило осталось;
* снимок правил (`proxy_snapshot_rules`, `:335-347`) кладётся ещё и в
  `local/artifacts/bench-state/proxy-rules/` (`common.sh:1272-1289`), путь — в meta;
  восстановление пишет `proxy_rules_restored` (`:352-380`), неудача — partial;
* порядок в `cleanup` правильный: `proxy_restore_rules` (строка 740) **до** `bench_meta_flush`
  (744), поэтому поле реально попадает в `meta.json`.

nit: проверяется только `runtime_mysql_query_rules`; правило 90, сохранённое на диск
(`SAVE ... TO DISK`), после рестарта вернётся и будет снято уже следующим preflight — приемлемо.
`bench_proxy_rules_restore` восстанавливает только колонку `active`, а не добавленные/удалённые
правила (pre-existing).

---

## 9. `summarize.py`: фолбэки по данным, rollup

**Severity: — (закрыто корректно), nit.** `bench/summarize.py:343-420, 465-500, 948-1065`.

* `choose_metric_column` выбирает первого кандидата, у которого есть числовые значения
  (`numeric_count > 0`), и пишет warning с именами обеих колонок; пустая предпочтительная уступает
  заполненной альтернативе, полностью пустая — пропускается с предупреждением. Проверено новыми
  фикстурами `--empty-preferred`/`--empty-backlog` (smoke PASS: `backlog_records`, `source_per_s`
  берутся из fallback с warning; при отсутствии данных метрика исчезает с warning).
* Появились per-window предупреждения («metric has no computable value in this window»), чтобы
  метрика не пропадала из таблицы молча.
* Rollup: partial-прогоны остаются в `excluded` с причиной из `partial_reasons`, в `summary.md` —
  предупреждение и причина у каждого исключённого; `summary.json` несёт `reason`. Smoke PASS.

nit: формулировка «the stage counters are empty» появляется и когда пуста только часть
stage-колонок (`summarize.py:633-635`).

---

## 10. Размер фикстуры (побочный эффект правок)

**Severity: minor.** `bench/lib/common.sh:1005-1041`, `bench/run_cdc_apply.sh:602`,
`bench/README.md:58-65, 129-134`.

`short` (фикстура меньше `--table-size`) — `bench_die` (правильно). `long` (больше) —
`bench_partial` → код 3 и прогон **исключается из rollup**. При этом дефолт харнесса
`TABLE_SIZE=100000` (`run_cdc_apply.sh:34`) не совпадает с фикстурой AWS-роли 10 000 000
(`ansible/group_vars/all.yml:143`), поэтому дефолтный прогон харнесса по AWS-стенду даст только
partial-прогоны, а rollup по метке скажет «Успешных прогонов нет» — хотя числа валидны для
subset-workload. Это ловушка: «long» — не дефект измерения, а другой workload.

**Фикс:** для «long» писать `fixture_consistent=0` + warning и оставлять `status=ok` (или включать
partial в медианы с пометкой — прошлое ревью, 3.3), и/или согласовать дефолт харнесса с
`bench_table_size` стенда и падать с подсказкой до нагрузки.

---

## 11. `local/`

### 11.1. `up.sh`: ProxySQL рестартится, а runtime SQL не применяется

**Severity: minor.** `local/up.sh:358-374, 399-417`; `local/README.md:319-322`.

Комментарий (`:358-360`) и README (`:321-322`) говорят, что runtime SQL нужен, «иначе ProxySQL
после рестарта может оставить старое правило из `/var/lib/proxysql`». Код: при пересоздании
бэкенда делается `compose restart proxysql` (`:372`), но `docker restart` **сохраняет container
ID**, а условие применения — `PROXY_SHA == applied && PROXY_ID == applied` (`:409`). Поэтому сразу
после рестарта печатается «unchanged, not reapplied» — ровно в том случае, ради которого SQL
предусмотрен. На практике смонтированный `proxysql.cnf` содержит servers/users/rules, и рестарт
обычно всё восстанавливает; но полуприменённый прошлый запуск или старый `proxysql.db` теперь
переживёт рестарт.

**Фикс:** после рестарта инвалидировать состояние (`PROXY_APPLIED_SHA=''`/записать `restarted`),
либо применять SQL сразу после каждого рестарта.

### 11.2. `reset.sh --context` — работает

Проверено подстановкой заглушек `down.sh`/`up.sh` в копии `local/`:

```
reset.sh --context homelab --pair
  DOWN --volumes --context homelab
  UP --context homelab --pair
reset.sh --context=homelab --no-build --reset-stats
  DOWN --volumes --context homelab
  UP --context homelab --no-build --reset-stats
reset.sh --context            -> '--context needs a name', rc=2
```

Тома и старт идут на одном демоне — заявленное закрыто.

### 11.3. `.dockerignore` — безопасен, но README завышает

**Severity: nit.** `local/.dockerignore:1-33`; `local/README.md:99`.

Оба Dockerfile'а `COPY` только из `images/` (`local/images/mariadb/Dockerfile:43,73-76`,
`local/images/client/Dockerfile` — без COPY), поэтому исключение `runtime/`, `artifacts/`, `.env`,
ключей, `*.md` ничего не ломает (проверено по содержимому Dockerfile'ов). Но фраза «оставляет в
контексте только то, что нужно Dockerfile'ам (`images/`)» неверна: `config/`, `*.sh`, `compose.yaml`,
`images/client` в контекст всё равно попадают. Если нужен именно «только images/» — `*` + `!images/`.

### 11.4. Порты `127.0.0.1`

**Severity: nit.** `local/compose.yaml:23-27, 51-53, 80-85`.

Публикация на loopback корректна и ничего не ломает: ansible ходит `community.docker.docker`,
bench — `docker exec`/docker-сеть, `up.sh`/`status.sh`/`check-routing.sh` — `compose exec`. На
удалённом `--context` порты теперь не видны с контроллера — это ожидаемое следствие и описано
(`LOCAL_BIND_ADDR`). nit: `up.sh:519-521` всё равно печатает `127.0.0.1:13306/13307/16033`, даже
если `LOCAL_BIND_ADDR=0.0.0.0`.

### 11.5. `run_queries.sh`: каталог метки создаётся раньше `.env`/стенда

**Severity: minor.** `bench/run_queries.sh:184-200`.

После переноса лока вверх каталог метки, `meta.env` и `events.jsonl` создаются (184-189) **до**
`bench_load_env` (191-195). `bench_load_env` падает, если `local/.env` нет/нечитаем или пуст
обязательный пароль, — а каталог метки уже непуст, и повторный запуск с тем же `--label` будет
отказан (`bench_prepare_base_dir`) без `--force-label`. До правки `.env` читался раньше каталога.
То же для упавшей `bench_require_stand` (196-200), но это уже осознанный компромисс «метка — до
стенда»; случай с `.env` — нет.

**Фикс:** до создания каталога проверить `[ -r "$BENCH_ENV_FILE" ]` (не сорся), либо удалять
пустой каталог в cleanup, если ни один прогон не начался.

---

## 12. Инвентарь: `client` под `local`

**Severity: — (на HEAD корректно); nit (история).** `ansible/inventories/local/hosts.yml:31-40`,
`ansible/inventories/local/host_vars/client.yml`.

Проверено `ansible-inventory` на реальном инвентаре:

```
@all: |--@ungrouped: |--@local: |--@source: source |--@replica: replica |--@client: client |--localhost
(warnings: Found both group and host with same name: source/replica/client)
--host client: ansible_host=cdc-bench-client, private_ip=client, bench_source_host=source,
  bench_replica_host=replica, cdc_node_role=client, mariadb_mode=none, bench_use_proxysql=false,
  ansible_connection=community.docker.docker, ansible_become=false
```

То есть группа `client` не потеряла переменные: host-vars из `hosts.yml` (ansible_host/private_ip/
bench_source_host/bench_replica_host) на месте, `group_vars/client.yml` даёт `cdc_node_role`/
`mariadb_mode`/`bench_use_proxysql: true`, `host_vars/client.yml` переопределяет флаг в `false`,
`group_vars/local.yml` даёт docker-connection. Дополнительно прогнал плей `hosts: client` на копии
`ansible/` (чтобы не писать в репозиторий): `bench_use_proxysql=False ansible_connection=
community.docker.docker cdc_node_role=client mariadb_mode=none` — то есть и в play-time group_vars
подхватываются (Ansible ищет `group_vars` рядом с каталогом плейбука), и клиентские плеи пойдут в
контейнер, а не по ssh.

Историческая nit: в `86b5bf5` `client` был **хостом** группы `local` (без группы `client`),
поэтому `hosts: client` в `site.yml`/`bench.yml` не находил хостов; `56636f3` это починил, но
commit message `86b5bf5` («the client group sits under local again») описывает уже исправленное
состояние. Плюс каждый запуск Ansible печатает предупреждения про group/host с одинаковыми
именами — работает, но хрупко; переименование хостов (`src`/`rep`/`cli`) убрало бы и warning, и
особый приоритет group_vars над host vars из `hosts.yml`.

---

## 13. Прочие несоответствия документации коду (nit)

* `ansible/roles/bench/defaults/main.yml:37`: «the stand turns `bench_use_proxysql` off in
  `group_vars/local.yml`» — на самом деле в `ansible/inventories/local/host_vars/client.yml`
  (в `group_vars/local.yml` такого ключа нет).
* `local/README.md:63`: «`--context` понимают все скрипты» — `up.sh` и `down.sh` принимают только
  `--context NAME`; `--context=NAME` у них «unknown argument» (проверено: `./local/up.sh
  --context=homelab` → rc 2), тогда как `status.sh`/`check-routing.sh`/`reset.sh` понимают обе формы.
* `bench/README.md` не описывает `--set`/`--keep-hold` вообще (только `--help` и
  `docs/features-local-bench.md`).
* `docs/features-local-bench.md:553` против `:574` — см. 6.1.

---

## Что проверено статически

* Прочитаны диффы всех четырёх коммитов целиком (`git show 86b5bf5`, `56636f3`, `ecea325`,
  `c9c4e9a`) и текущие файлы под ревью: `ansible/playbooks/{site,local,teardown,engine,cdc}.yml`,
  `ansible/roles/{mariadb,cdc_plugin,duckdb_engine,bench}/**`, `ansible/inventory/from_terraform.py`,
  `ansible/inventories/local/**`, `bench/lib/common.sh`, `bench/run_{cdc_apply,proxysql,queries}.sh`,
  `bench/summarize.py`, `bench/tests/{smoke.sh,make_fixture.py}`, `bench/tools/write_meta.py`,
  `local/{up,down,reset,status,check-routing}.sh`, `local/compose.yaml`, `local/.dockerignore`,
  `local/README.md`, `bench/README.md`, `docs/features-local-bench.md`.
* `ansible-playbook --syntax-check` для `site/local/teardown/bench/cdc/engine.yml` — OK (все шесть).
* `git show`-сверка состава коммитов (что именно попало в каждый), `grep` по `BENCH_SET_OVERRIDES`,
  `set_overrides`, `apply_hold`, `teardown_remove_data`, `last_seen`, `bench_target_*`.
* Анализ путей поиска `group_vars` в ansible-core 2.20.5 (plugin `host_group_vars`, `vars/manager.py`)
  и поведения `always` при SIGINT.

## Что проверено прогоном

| Проверка | Результат |
|---|---|
| `bash bench/tests/smoke.sh` | **PASS** (все проверки: lock/token/EPERM/PID/endpoint, label guard, CDC-фолбэки shell, fixture size, rule 90, summarize на 4 фикстурах, rollup partial+reason, digest, meta writer, hygiene) |
| `python3 -B -m unittest discover -s ansible/inventory/tests -v` | **OK**, 12 тестов, 2 skip (PyYAML не установлен для `/opt/homebrew/bin/python3`) |
| `ansible-inventory -i ansible/inventories/local/hosts.yml --graph/--host client` | группа `client` под `local`, переменные на месте (см. §12) |
| Плей `hosts: client` на копии `ansible/` | docker-connection и `cdc_node_role=client` подхватываются в play-time |
| Probe реального assert из `site.yml` (role defaults + role vars) | **FAIL** на дефолте, PASS с `-e cdc_plugin_capture_position=true` и с `vars:` плея |
| Probe «role default виден в pre_tasks, role vars — нет» | подтверждено (`default_value` vs `UNDEF`) |
| Probe handler'ов (две fallback-роли, с `mariadb` и без) | с `mariadb` — 1 рестарт, без — 2 |
| Probe `until` с неопределённой переменной | `'cdc_plugin_container_state' is undefined`, play fails |
| Probe block/always + SIGINT | `[ERROR]: User interrupted execution`, `always` не выполнился |
| Probe `drain_node` (5 кейсов swap/restore/ENOSPC) в `/tmp` | swap/restore/восстановление backup работают; сигналов нет; staging-мусор остаётся |
| Стресс лока (300 пар одновременных захватов мёртвого лока) | `both=1 once=299 neither=0` — гонка воспроизводится |
| Probe `from_terraform` (system python без PyYAML и ansible-venv с PyYAML) | расхождение путей на вложенных группах и host-as-group |
| `reset.sh --context` с заглушками `down.sh`/`up.sh` в копии `local/` | контекст уходит в оба шага |
| `./local/up.sh --context=homelab` | «unknown argument», rc 2 |

**Ограничения:** живой стенд (MariaDB/DUCKDB_CDC/ProxySQL 3.0.13) не запускался, `docker` не
трогался; выводы про поведение плагина, ProxySQL и sysbench — из кода, документации и фикстур.
Shellcheck не установлен. Стресс лока — синтетический (локальные каталоги, без контейнеров).

## Что нужно проверить на стенде (по приоритету)

1. **`site.yml` на чистом стенде** после фикса §1.1 — снапшот и CDC должны подняться без `-e`.
2. **Ctrl-C paced-прогона** (§5): `SELECT @@global.duckdb_cdc_apply_hold` после прерывания и
   следующий `drain.yml` — должны стартовать (после добавления сброса).
3. **`local/up.sh --pair` дважды** (§11.1): после пересоздания реплики посмотреть, применяется ли
   runtime SQL и не остаются ли старые rules/servers.
4. **SIGKILL `drain_node.py`** между переименованиями (§4.1) — проверить, что реплика поднимается
   (сейчас нужен ручной запуск).
5. **`--set` + `--keep-hold`** (§6.1/6.2) — после фикса в `meta.json` должен быть `set_overrides`,
   а стенд — либо восстановлен, либо явно помечен как оставленный с тогглом.

## Что осталось (вне этого ревью)

* `bench/branching/` (28517bd) и untracked `ansible/roles/grafana/` — в объём не входили.
* Не исправлено этими коммитами (было в прошлых ревью): `--check` в `run_cdc_apply.sh:300-312`
  использует `bench_cdc_pick` (наличие), а прогон — `pick_value`; в rollup попадают только
  `status: ok`; `bench_harness_digest` включает `.md`; асимметрия кодов D (direct=1, proxied=3).
* Сам стенд не запускался — числа не перепроверялись.
