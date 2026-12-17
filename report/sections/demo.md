## Демо-стенд: устройство и проверка

> **Коротко.**
>
> - Демо-стенд сейчас проверяется на AWS, результаты будут в подразделе «Проверка на AWS».
> - Стенд поднимается одной командой `bench/aws/demo.sh up`: три машины на AWS, данные из сохранённого в S3 набора, живая нагрузка 200 транзакций/с и Grafana с двумя дашбордами. Через заданное время (по умолчанию 4 часа) стенд удаляет себя сам.
> - Скрипты проверены тестами с подставными terraform, aws и ansible: 70 проверок сценария и 94 проверки дашбордов проходят.
> - Вариант для внешней команды (плейбук на трёх готовых хостах) ещё нигде не запускался.

### Из чего состоит стенд

Стенд состоит из трёх машин в одной зоне доступности (`us-east-1c`), все на процессорах arm (Graviton), диски gp3. Стенд замеров описан в разделе «Как мерили: стенд на AWS и тестовая нагрузка»; здесь только то, что относится к демо. <!-- src: terraform/envs/demo/terraform.tfvars -->

| Машина | Роль | Тип | Диск | Что на ней работает |
|---|---|---|---|---|
| `src` | источник | m7g.2xlarge (8 vCPU) | 200 ГБ gp3, 3000 IOPS, 500 МБ/с | MariaDB 13.2.1 с базой `cdc_bench` (8 таблиц sysbench по 10 млн строк); сюда пишет живая нагрузка |
| `rep` | реплика | m7g.2xlarge (8 vCPU) | 200 ГБ gp3, 3000 IOPS, 500 МБ/с | MariaDB с движком DuckDB и модулем CDC, который применяет изменения источника; таблица метрик `cdc_demo.metrics` |
| `cli` | клиент | m7g.xlarge (4 vCPU) | 40 ГБ gp3, 3000 IOPS, 125 МБ/с | sysbench (живая нагрузка и отчётные запросы), ProxySQL, Grafana в Docker, сборщик метрик источника и прокси |

<!-- src: terraform/envs/demo/terraform.tfvars; ansible/vars/demo_aws.yml; ansible/roles/grafana/README.md -->

Диск источника здесь пропускает 500 МБ/с, а на стенде замеров 125 МБ/с. Поэтому предел источника, измеренный на стенде замеров, на демо-стенд не переносится. <!-- src: terraform/envs/demo/terraform.tfvars (src throughput 500); terraform/envs/arm-article/terraform.tfvars (src throughput 125) -->

Метрики собирают два таймера: на реплике (состояние CDC, память и размер DuckDB) и на клиенте (транзакции источника и статистика ProxySQL). Оба пишут в таблицу `cdc_demo.metrics` на реплике, а Grafana читает её как обычную базу MySQL. <!-- src: ansible/roles/grafana/README.md; ansible/roles/grafana/templates/datasource.yml.j2 -->

Живая нагрузка: 200 транзакций/с записи (sysbench `oltp_write_only`, 4 потока) идут через ProxySQL в источник. Параллельно идут 2 потока отчётных запросов со случайной паузой до 1 с между запросами. Семь отчётов идут под пользователем `report`, и прокси отправляет все его запросы в реплику DuckDB. Запрос по индексу `ORDER BY k LIMIT 20` идёт под пользователем приложения и попадает в источник. <!-- src: ansible/vars/demo_aws.yml (rate 200, threads 4, query_streams 2, pause_ms 1000, report default_hostgroup 30); ansible/roles/demo_load/defaults/main.yml; ansible/roles/demo_load/files/cdc-demo-queries.sh (pause = RANDOM % (pause_ms + 1)) -->

Откуда берутся данные: готовый набор лежит в закрытом бакете S3 как архив каталогов данных обеих баз (tar и zstd). Архив выбран вместо снапшотов дисков EBS: диск из снапшота EBS подгружает блоки при первом чтении, и первые минуты демо работали бы на медленном диске. Доступ к бакету есть только у источника и реплики. <!-- src: docs/stand.md §1.10.5-1.10.7; terraform/envs/demo-data/main.tf; terraform/envs/demo/main.tf (iam_instance_profile_roles source, replica) -->

### Что делает одна команда

`bench/aws/demo.sh up` по шагам:

1. Проверяет, что в AWS нет чужих машин с тегом `cluster=htap-demo`, что сохранённый набор подходит к текущим версиям MariaDB и пары «движок + CDC» (по манифесту), и что S3 отвечает. Любая ошибка S3, кроме «набора нет», останавливает команду.
2. Показывает план terraform и после подтверждения поднимает три машины, выставляет им срок жизни.
3. Настраивает машины плейбуком: MariaDB, движок DuckDB и CDC, ProxySQL, sysbench, Grafana.
4. Скачивает сохранённый набор из S3 и распаковывает его. Если набора нет или указан `--fresh`, данные создаются с нуля, это намного дольше. Реплика продолжает CDC с позиции в журнале источника, которую плагин хранит в самой базе DuckDB, поэтому заново копировать данные не нужно.
5. Запускает живую нагрузку и сборщики метрик.
6. Печатает адрес Grafana, логин `demo`, команду ssh-туннеля и время, когда стенд удалит себя.

Остальные команды: `tunnel` (туннель к Grafana), `url`, `status`, `extend H` (продлить, не больше 12 часов от подъёма), `save` (сохранить данные работающего стенда в S3, демо на несколько минут встаёт на паузу), `provision` (повторить настройку), `down` (удалить стенд, данные в S3 остаются), `data-init`, `data-status` и `data-destroy` (создать бакет с набором, показать его состояние, удалить его). <!-- src: bench/aws/demo.sh (usage) -->

**Как стенд удаляет себя.** Защита в четыре уровня:

1. Сторож на управляющей машине удаляет стенд в срок: по умолчанию через 4 часа после подъёма, допустимо от 1 до 12 часов. `extend` сдвигает срок, но не дальше 12 часов от подъёма.
2. Каждая машина сама выключается через 2 часа после срока. Это выключение задаётся уже при загрузке машины и переставляется при продлении.
3. При выключении AWS удаляет машину вместе с диском. Остаются группа безопасности и запись в состоянии terraform, поэтому `down` всё равно нужен.
4. Если настройка машин упала, срок сокращается до 90 минут от сбоя, а машины выключаются сами через час после нового срока. То же при сбое подъёма, если машины уже поднялись и их список для ansible записан. Если подъём упал до этого, действует полный срок.

<!-- src: bench/aws/demo.sh (DEFAULT_HOURS 4, MAX_HOURS 12, FAIL_GRACE_MIN 90; up: grace только при STATE_FILE и INVENTORY); bench/aws/stand.sh (ensure: узлы выключаются в want + 7200; grace: want = сейчас + 90 мин, узлы в want + 3600; CDC_BENCH_BACKSTOP_HOURS = часы + 2 в user-data); terraform/modules/bench-cluster/main.tf (instance_initiated_shutdown_behavior terminate, delete_on_termination true) -->

**Доступ.** Порт Grafana (3000) снаружи закрыт по умолчанию, смотреть можно через ssh-туннель. Прямой доступ открывается только для адресов, заданных ключом `--grafana-cidr` (блок не шире /8). Пользователь `demo` имеет роль Viewer: смотрит дашборды и ничего не меняет. Анонимного входа нет.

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

Времена InnoDB на дашборде для зрителя (и время DuckDB для запроса по индексу) не живые, а вшитые в настройки дашборда. Они сняты на первом стенде замеров ProxySQL, при двух запросах одновременно, и не совпадают с числами раздела про ProxySQL: по InnoDB расхождение до 4 %, а `ORDER BY k LIMIT 20` на DuckDB записан как 15,3 мс против 6,68 мс в том разделе. Ускорение на дашборде считается как это вшитое время InnoDB, делённое на живое время DuckDB. <!-- src: ansible/roles/grafana/defaults/main.yml (grafana_report_reference, grafana_reference_note «measured 16.12 … 2 parallel report streams»); ansible/roles/grafana/templates/cdc-demo-story-dashboard.json.j2 (r.innodb_ms / d.ms); report/data/proxysql-queries.csv; панели: cdc-demo-story-dashboard.json.j2, cdc-demo-dashboard.json.j2 -->

### Вариант для внешней команды: плейбук на трёх готовых хостах

> **Этот вариант ещё нигде не запускался**, ни на AWS, ни на домашнем стенде. Проверены только `--syntax-check`, `ansible-lint` и статические проверки. Перед запуском нужно учесть:
>
> - модули движка `ha_duckdb.so` и плагина `duckdb_cdc.so` вместе с файлом `SHA256SUMS` должны лежать на управляющей машине в `local/artifacts/pair/<arch>/` (`arm64` или `amd64`), иначе плейбук не поставит движок и плагин;
> - хостам нужен выход на `github.com`: пакет ProxySQL скачивается оттуда;
> - живая нагрузка по умолчанию выключена, включается переменной `demo_live_load=true`;
> - таблицы по умолчанию по 1 млн строк, а не по 10 млн, поэтому ускорение на дашборде с ними не сопоставимо: вшитые времена InnoDB сняты на 10 млн строк;
> - сохранённого набора в S3 нет, данные создаются на хостах с нуля.

<!-- src: ansible/group_vars/all.yml (duckdb_pair_dir = repo_root/local/artifacts/pair/duckdb_pair_arch, duckdb_pair_sums lookup SHA256SUMS, demo_live_load false); ansible/roles/proxysql (get_url с github.com/sysown/proxysql/releases); ansible/inventories/magento/group_vars/all.yml (demo_bench_table_size 1000000); docs/demo-contract.md §1, §9 -->

Тот же стенд ставится плейбуком `playbooks/demo.yml` на три готовых хоста. AWS-ключи и terraform не нужны, плейбук работает только с выданным инвентарём.

| Роль | Минимум | Что ставит плейбук |
|---|---|---|
| OLTP (источник) | 4 vCPU, 16 ГБ RAM, 100 ГБ, Ubuntu 24.04 | MariaDB 13.2.1, база `cdc_bench` с фикстурой |
| Аналитика (реплика) | 8 vCPU, 32 ГБ RAM, 150 ГБ, Ubuntu 24.04 | MariaDB 13.2.1, движок DuckDB, модуль CDC `duckdb_cdc.so` |
| Клиент | 4 vCPU, 8 ГБ RAM, 50 ГБ, Ubuntu 24.04 | sysbench, ProxySQL, Docker, Grafana |

Что нужно от внешней команды:

- SSH-ключ и пользователь с sudo без пароля на всех трёх хостах;
- выход в интернет к `archive.mariadb.org`, `github.com`, репозиториям Ubuntu и Docker Hub;
- порт 3306 от реплики к источнику и от клиента к обоим, порт 3000 для Grafana (лучше через туннель); порты ProxySQL (6032, 6033) открывать не нужно, они только локальные;
- версии зафиксированы: MariaDB 13.2.1, Grafana 13.3.3, ProxySQL 3.0.13. Другие не проверялись.

Фикстура: восемь таблиц `sbtest1..8` в базе `cdc_bench`, по 1 млн строк (`demo_bench_table_size`). Схемы Magento (приложения внешней команды, его база стоит на OLTP-хосте) плейбук не читает и не меняет. Он не настраивает firewall, DNS и TLS для Grafana и не является промышленной установкой (пароль администратора Grafana виден в `docker inspect`). Начальная копия данных для CDC в этом варианте согласована по каждой таблице отдельно (один `SELECT` на таблицу), а не по всей базе. <!-- src: docs/demo-contract.md §2-§3, §9 -->

### Проверка на AWS

{{demo-live}}

### Статические проверки и тесты с подставными сервисами

| Что | Статус |
|---|---|
| `bench/aws/tests/demo_test.sh` (сценарий `demo.sh` с подставными terraform, aws и ansible) | 70 проверок прошли, 0 не прошли |
| `bench/aws/tests/demo_dashboard_test.sh` (схема и запросы дашбордов, сборщики метрик) | 94 проверки прошли, 0 не прошли |
| terraform-окружения `demo` и `demo-data` | проверены `terraform validate` и тестами с подставным провайдером; повторно не запускались |

<!-- src: запуск обоих тестов на текущем коде (70 PASS / 0 FAIL, 94 PASS / 0 FAIL); docs/stand.md §1.10.9 -->

Эти тесты проверяют логику скриптов и запросы дашбордов, но не заменяют запуск на реальных машинах. Время подъёма (15–20 минут с набором из S3, 45–60 минут с нуля) пока остаётся оценкой.

### Открытый вопрос: подключение к базе Magento

В режиме `demo_manage_oltp=false` плейбук ничего не ставит на OLTP-хост, то есть не создаёт ни фикстуру, ни начальную копию данных для CDC. Дамп OLTP тогда требует своих учётных данных (`snapshot_oltp_user`, `snapshot_oltp_password`) или `snapshot_oltp_enabled=false`. Базу `cdc_bench` с фикстурой на существующем сервере готовят вручную. Демонстрация на реальных таблицах Magento не делалась. <!-- src: docs/demo-contract.md; ansible/playbooks/demo.yml -->
