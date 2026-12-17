## Демо-стенд: устройство и проверка

> **Коротко.**
>
> - Стенд рассчитан на подъём одной командой `bench/aws/demo.sh up`: три машины на AWS, данные из сохранённого в S3 набора, живая нагрузка 200 транзакций/с и Grafana с двумя дашбордами. Через заданное время (по умолчанию 4 часа) стенд должен удалять себя сам; на AWS это удаление ещё не проверено.
> - Проверка на AWS: {{demo-status}}
> - Тесты сценария с подставными terraform, aws и ansible (70 проверок) и тесты схемы и запросов дашбордов (94 проверки) проходят.
> - Вариант для внешней команды (тот же плейбук на трёх готовых хостах) с её инвентарём не запускался.

### Из чего состоит стенд

Три машины в одной зоне доступности (`us-east-1c`), процессоры arm (Graviton), диски gp3. Стенд замеров описан в разделе «Как мерили: стенд на AWS и тестовая нагрузка». <!-- src: terraform/envs/demo/terraform.tfvars -->

| Машина | Роль | Тип | Диск | Что на ней работает |
|---|---|---|---|---|
| `src` | источник | m7g.2xlarge (8 vCPU) | 200 ГиБ gp3, 3000 IOPS, 500 МиБ/с | MariaDB 13.2.1 с базой `cdc_bench` (8 таблиц sysbench по 10 млн строк); сюда пишет живая нагрузка |
| `rep` | реплика | m7g.2xlarge (8 vCPU) | 200 ГиБ gp3, 3000 IOPS, 500 МиБ/с | MariaDB с движком DuckDB и модулем CDC; таблица метрик `cdc_demo.metrics` |
| `cli` | клиент | m7g.xlarge (4 vCPU) | 40 ГиБ gp3, 3000 IOPS, 125 МиБ/с | sysbench (живая нагрузка и отчётные запросы), ProxySQL, Grafana в Docker, сборщик метрик источника и прокси |

<!-- src: terraform/envs/demo/terraform.tfvars; ansible/vars/demo_aws.yml; ansible/roles/grafana/README.md -->

Диск источника здесь пропускает 500 МиБ/с, а на стенде замеров 125 МиБ/с, поэтому предел источника со стенда замеров на демо-стенд не переносится. <!-- src: terraform/envs/demo/terraform.tfvars (src throughput 500); terraform/envs/arm-article/terraform.tfvars (src throughput 125) -->

Метрики собирают два таймера: на реплике (состояние CDC, память и размер DuckDB) и на клиенте (транзакции источника и статистика ProxySQL). Оба пишут в таблицу `cdc_demo.metrics` на реплике, Grafana читает её как обычную базу MySQL. <!-- src: ansible/roles/grafana/README.md; ansible/roles/grafana/templates/datasource.yml.j2 -->

Живая нагрузка: 200 транзакций/с записи (sysbench `oltp_write_only`, 4 потока) через ProxySQL в источник и 2 потока отчётных запросов со случайной паузой до 1 с. Семь отчётов идут под пользователем `report`, и прокси отправляет все его запросы в реплику DuckDB. Запрос по индексу `ORDER BY k LIMIT 20` идёт под пользователем приложения и попадает в источник. <!-- src: ansible/vars/demo_aws.yml (rate 200, threads 4, query_streams 2, pause_ms 1000, report default_hostgroup 30); ansible/roles/demo_load/defaults/main.yml; ansible/roles/demo_load/files/cdc-demo-queries.sh (pause = RANDOM % (pause_ms + 1)) -->

Готовый набор данных лежит в закрытом бакете S3 как архив каталогов данных обеих баз (tar и zstd); доступ к бакету есть только у источника и реплики. Архив выбран вместо снапшотов EBS: диск из снапшота подгружает блоки при первом чтении, и первые минуты демо шли бы на медленном диске. <!-- src: docs/stand.md §1.10.5-1.10.7; terraform/envs/demo-data/main.tf; terraform/envs/demo/main.tf (iam_instance_profile_roles source, replica) -->

### Что делает `demo.sh up`

1. Проверяет, что в AWS нет чужих машин с тегом `cluster=htap-demo`, что сохранённый набор подходит к версиям MariaDB и пары «движок + CDC» (по манифесту) и что S3 отвечает. Любая ошибка S3, кроме «набора нет», останавливает команду.
2. Показывает план terraform и после подтверждения поднимает три машины со сроком жизни.
3. Настраивает машины плейбуком `playbooks/demo.yml`: MariaDB, движок DuckDB и CDC, ProxySQL, sysbench, Grafana.
4. Скачивает и распаковывает сохранённый набор. Если набора нет или указан `--fresh`, данные создаются с нуля, это намного дольше. Реплика продолжает CDC с позиции, которую плагин хранит в самой базе DuckDB.
5. Запускает живую нагрузку и сборщики метрик.
6. Печатает адрес Grafana, логин `demo`, команду ssh-туннеля и время самоудаления.

Остальные команды (`tunnel`, `url`, `status`, `extend`, `save`, `provision`, `down`, `data-init`, `data-status`, `data-destroy`) описаны в `demo.sh --help`. <!-- src: bench/aws/demo.sh (usage) -->

**Самоудаление.**

- Сторож на управляющей машине удаляет стенд в срок: по умолчанию через 4 часа, допустимо 1–12 часов; `extend` продлевает не дальше 12 часов от подъёма.
- Каждая машина сама выключается через 2 часа после срока, и AWS удаляет её вместе с диском; группа безопасности и состояние terraform остаются до `down`.
- Если настройка упала после подъёма машин, срок сокращается до 90 минут, а машины выключаются через час после него.

<!-- src: bench/aws/demo.sh (DEFAULT_HOURS 4, MAX_HOURS 12, FAIL_GRACE_MIN 90; up: grace только при STATE_FILE и INVENTORY); bench/aws/stand.sh (ensure: узлы выключаются в want + 7200; grace: want = сейчас + 90 мин, узлы в want + 3600; CDC_BENCH_BACKSTOP_HOURS = часы + 2 в user-data, переставляется при extend); terraform/modules/bench-cluster/main.tf (instance_initiated_shutdown_behavior terminate, delete_on_termination true) -->

**Доступ.** Порт Grafana (3000) снаружи закрыт по умолчанию, смотреть можно через ssh-туннель. Прямой доступ открывается только для адресов из ключа `--grafana-cidr` (блок не шире /8). Пользователь `demo` имеет роль Viewer, анонимного входа нет.

{{diagram:demo-stand}}
<!-- diagram-facts:
region us-east-1, AZ us-east-1c, one security group, arm64 (Graviton), Ubuntu 24.04
hosts:

- src: role source, m7g.2xlarge, 200 GB gp3 (3000 IOPS, 500 MB/s); MariaDB 13.2.1 (InnoDB), db cdc_bench, 8 tables x 10M rows; IAM instance profile for S3
- rep: role replica, m7g.2xlarge, 200 GB gp3 (3000 IOPS, 500 MB/s); MariaDB + DuckDB engine + CDC plugin; table cdc_demo.metrics; metrics timer; IAM instance profile for S3
- cli: role client, m7g.xlarge, 40 GB gp3 (3000 IOPS, 125 MB/s); sysbench (writes 200 tx/s, 4 threads; report queries, 2 streams, random pause up to 1 s), ProxySQL (port 6033 app, 6032 admin local only), Grafana in Docker (port 3000), metrics timer; no S3 access
- S3 bucket htap-demo-data-<account> (private, TLS only, prefix datasets/): archive of both data dirs (tar+zstd) and manifest current.json; created by terraform/envs/demo-data, outlives the stand
- operator machine: runs bench/aws/demo.sh, terraform, ansible, watchdog timer; ssh to the three hosts (port 22, from operator CIDR only); ssh tunnel to cli:3000
connections:

- cli sysbench writes -> ProxySQL (cli:6033) -> src:3306 (hostgroup 10)
- cli report queries (user report, 7 queries) -> ProxySQL (cli:6033) -> rep:3306 (hostgroup 30, DuckDB)
- cli index query ORDER BY k LIMIT 20 (user app) -> ProxySQL (cli:6033) -> src:3306 (hostgroup 10)
- rep CDC plugin reads binlog from src:3306
- cli metrics timer reads src:3306 (commits) and local ProxySQL admin 6032; writes rep:3306 table cdc_demo.metrics
- rep metrics timer writes local cdc_demo.metrics
- Grafana (cli:3000) reads rep:3306 cdc_demo.metrics through a MySQL datasource
- src and rep download/upload the dataset archive to/from S3 (restore on up, save on demand)
- viewer browser -> ssh tunnel -> cli:3000 (or direct to 3000 only from --grafana-cidr)
lifetime: operator watchdog destroys the stand after 4 h by default (1-12 h); each host also powers off 2 h after the deadline and AWS deletes it with its disk; after a failed provisioning the deadline becomes 90 min and hosts power off 1 h after it
-->

### Что показывают два дашборда

- **`cdc-demo-story`, для зрителя:** время отчёта на DuckDB рядом с InnoDB, свежесть данных на реплике, p95 записи (замер на клиенте), что запись не страдает и реплика успевает, куда прокси отправляет запросы.
- **`cdc-demo`, инженерный:** скорость получения и применения CDC, лаг применения и накопленная очередь, состояние CDC, память и размер файла DuckDB, транзакции и p95 записи, запросы и соединения ProxySQL по группам серверов.

На дашборде для зрителя время DuckDB живое, а времена InnoDB для семи отчётов вшиты в настройки дашборда; у запроса по индексу наоборот: время InnoDB живое, вшито время DuckDB. Вшитые времена InnoDB отличаются от медиан раздела о ProxySQL не больше чем на 4 %; вшитое время DuckDB для `ORDER BY k LIMIT 20` 15,3 мс, а в замерах 6,68 мс. Ускорение на дашборде — вшитое время InnoDB, делённое на живое время DuckDB. <!-- src: ansible/roles/grafana/defaults/main.yml (grafana_report_reference: Q1 3505, Q2 55,5, Q4 5411, Q5 1970, Q6 5168, Q7 3494, Q8 3821, Q3 innodb 0,4 duckdb 15,3; grafana_reference_note «measured … 2 parallel report streams … median through ProxySQL»); ansible/roles/grafana/templates/cdc-demo-story-dashboard.json.j2 (r.innodb_ms / d.ms; панель app: primary_ms живое, r.duckdb_ms вшитое); пять из семи значений InnoDB совпадают с медианами proxy-client-a1 через прокси (Q1 3504,2, Q2 55,58, Q4 5411,0, Q5 1970,15, Q8 3820,91), Q6 и Q7 нет; 15,3 не совпадает ни с одним прогоном первого подъёма; report/data/proxysql-queries.csv -->

### Вариант для внешней команды: плейбук на трёх готовых хостах

| Роль | Минимум | Что ставит плейбук |
|---|---|---|
| OLTP (источник) | 4 vCPU, 16 ГиБ RAM, диск 100 ГБ, Ubuntu 24.04 | MariaDB 13.2.1, база `cdc_bench` с фикстурой |
| Аналитика (реплика) | 8 vCPU, 32 ГиБ RAM, диск 150 ГБ, Ubuntu 24.04 | MariaDB 13.2.1, движок DuckDB, модуль CDC `duckdb_cdc.so` |
| Клиент | 4 vCPU, 8 ГиБ RAM, диск 50 ГБ, Ubuntu 24.04 | sysbench, ProxySQL, Docker, Grafana |

Тот же плейбук `playbooks/demo.yml` работает с выданным инвентарём, AWS-ключи и terraform не нужны. На AWS его запускает `demo.sh` со своими значениями; с инвентарём и значениями для готовых хостов (`inventories/magento`) он не запускался, проверены только `--syntax-check`, `ansible-lint` и статические проверки. Здесь таблицы по 1 млн строк, поэтому ускорение на дашборде с ними не сопоставимо (вшитые времена InnoDB сняты на 10 млн строк); набора в S3 нет, данные создаются на хостах; живая нагрузка включается только с `demo_live_load=true`. Нужны: модули `ha_duckdb.so` и `duckdb_cdc.so` с файлом `SHA256SUMS` на управляющей машине в `local/artifacts/pair/<arch>/`; пользователь с sudo без пароля на хостах; выход к `archive.mariadb.org`, `github.com` (пакет ProxySQL), репозиториям Ubuntu и Docker Hub; порт 3306 от реплики к источнику и от клиента к обоим. Версии зафиксированы: MariaDB 13.2.1, Grafana 13.3.3, ProxySQL 3.0.13. Начальная копия для CDC снимается только при остановленной записи: плейбук останавливается, если позиция binlog источника сдвинулась за 5 с. Резервная выгрузка в `/opt/snapshot/<метка>` идёт без остановки CDC и согласована только внутри каждой таблицы. Плейбук не настраивает firewall, DNS и TLS для Grafana, пароль администратора Grafana виден в `docker inspect`. <!-- src: docs/demo-contract.md §2, §9; ansible/group_vars/all.yml (duckdb_pair_dir, SHA256SUMS, demo_live_load false, demo_snapshot_enabled true); ansible/vars/demo_aws.yml (demo_snapshot_enabled false); ansible/roles/proxysql/tasks/install.yml (get_url с github.com); ansible/inventories/magento/group_vars/all.yml (demo_bench_table_size 1000000); bench/aws/demo.sh run_demo_playbook (playbooks/demo.yml с vars/demo_aws.yml); ansible/roles/cdc_plugin/tasks/position.yml (два SHOW MASTER STATUS через 5 с, «Require a quiet source»); roles/cdc_plugin/files/snapshot_load.sh (--single-transaction); ansible/roles/snapshot/README.md -->

**Открытый вопрос: источник на рабочем сервере Magento.** Нужно решить, где у внешней команды будет источник: на отдельном хосте, куда плейбук сам ставит MariaDB и фикстуру, или на рабочем сервере Magento. Для рабочего сервера есть режим `demo_manage_oltp=false`, но в нём плейбук не трогает этот хост и пропускает фикстуру и начальную копию для CDC, поэтому CDC не включается. Базу `cdc_bench`, начальную копию и позицию binlog там нужно готовить вручную; на сервере Magento демо не проверялось. <!-- src: ansible/playbooks/demo.yml (plays «Demo fixture», «Initial CDC snapshot and stream» с условием demo_manage_oltp; play «Analytics server…» cdc_plugin_manage_switch false); docs/demo-contract.md §2.1, §9 -->

### Проверка на AWS

{{demo-live}}

### Тесты с подставными сервисами

| Что | Результат |
|---|---|
| `bench/aws/tests/demo_test.sh`: сценарий `demo.sh` с подставными terraform, aws и ansible | 70 проверок прошли, 0 не прошли |
| `bench/aws/tests/demo_dashboard_test.sh`: схема и запросы дашбордов, сборщики метрик | 94 проверки прошли, 0 не прошли |
| terraform-окружения `demo` и `demo-data` | проверены `terraform validate` и тестами с подставным провайдером; на текущем коде не запускались |

<!-- src: запуск обоих тестов на текущем коде (70 PASS / 0 FAIL, 94 PASS / 0 FAIL); docs/stand.md §1.10.9 -->

Время подъёма (15–20 минут с набором из S3, 45–60 минут с нуля) — оценка, а не замер. <!-- src: docs/stand.md §1.10 (таблица «Итого ~15–20 мин / ~45–60 мин») -->
