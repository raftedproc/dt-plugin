## Демо-стенд: устройство и проверка

> **Коротко.**
> - Демо-стенд поднимается одной командой `bench/aws/demo.sh up`: три машины на AWS, данные из сохранённого в S3 набора, живая нагрузка 200 транзакций/с и Grafana с двумя дашбордами.
> - Через заданное время (по умолчанию 4 часа) стенд удаляет себя сам.
> - Скрипты проверены статически и тестами с подставными terraform, aws и ansible: 68 проверок сценария и 94 проверки дашбордов проходят, ошибок нет.
> - Для внешней команды есть вариант: тот же стенд ставится плейбуком на три готовых хоста.

### Из чего состоит стенд

Стенд состоит из трёх машин в одной зоне доступности (`us-east-1c`), все на процессорах arm (Graviton), диски gp3. Машины и стоимость бенчмарка описаны в разделе «Как мерили: стенд на AWS и тестовая нагрузка»; здесь только то, что относится к демо. <!-- src: terraform/envs/demo/terraform.tfvars -->

| Машина | Роль | Тип | Диск | Что на ней работает |
|---|---|---|---|---|
| `src` | источник | m7g.2xlarge (8 vCPU) | 200 ГБ gp3, 3000 IOPS, 500 МБ/с | MariaDB 13.2.1 с базой `cdc_bench` (8 таблиц sysbench по 10 млн строк); сюда пишет живая нагрузка |
| `rep` | реплика | m7g.2xlarge (8 vCPU) | 200 ГБ gp3, 3000 IOPS, 500 МБ/с | MariaDB с движком DuckDB и модулем CDC, который применяет изменения источника; таблица метрик `cdc_demo.metrics` |
| `cli` | клиент | m7g.xlarge (4 vCPU) | 40 ГБ gp3, 3000 IOPS, 125 МБ/с | sysbench (живая нагрузка и отчётные запросы), ProxySQL, Grafana в Docker, сборщик метрик источника и прокси |

<!-- src: terraform/envs/demo/terraform.tfvars; ansible/vars/demo_aws.yml; ansible/roles/grafana/README.md -->

Prometheus в стенде нет. Метрики собирают два таймера: один на реплике (состояние CDC, память и размер DuckDB), второй на клиенте (транзакции источника и статистика ProxySQL). Оба пишут в таблицу `cdc_demo.metrics` на реплике, а Grafana читает её как обычную базу MySQL. <!-- src: ansible/roles/grafana/README.md; ansible/roles/grafana/templates/datasource.yml.j2 -->

Живая нагрузка: 200 транзакций/с записи (4 потока sysbench) идут через ProxySQL в источник. Параллельно 2 потока отчётных запросов с паузой 1 с идут через ProxySQL под отдельным пользователем `report`; прокси отправляет их в реплику DuckDB. <!-- src: ansible/vars/demo_aws.yml -->

Откуда берутся данные: готовый набор лежит в закрытом бакете S3 как архив каталогов данных обеих баз (tar и zstd). Архив выбран вместо снимков дисков EBS: снимок подтягивает блоки лениво, и первые минуты демо работали бы на медленном диске. Архив к тому же дешевле (0,023 USD против 0,05 USD за ГБ в месяц). Хранение ожидается в 10–25 ГБ, то есть 0,25–0,6 USD в месяц (оценка, не замер). Доступ к бакету есть только у источника и реплики. <!-- src: docs/stand.md §1.10.5-1.10.7; terraform/envs/demo-data/main.tf -->

### Что делает одна команда

`bench/aws/demo.sh up` по шагам:
1. Проверяет, что в AWS нет чужих машин с тегом `cluster=htap-demo`, что сохранённый набор подходит к текущим версиям MariaDB и пары «движок + CDC» (по манифесту), и что S3 отвечает. Любая ошибка S3, кроме «набора нет», останавливает команду.
2. Показывает план terraform и после подтверждения поднимает три машины, выставляет им срок жизни.
3. Настраивает машины плейбуком: MariaDB, движок DuckDB и CDC, ProxySQL, sysbench, Grafana.
4. Скачивает сохранённый набор из S3 и распаковывает его. Если набора нет или указан `--fresh`, данные создаются с нуля, это намного дольше. Реплика продолжает CDC с контрольной точки внутри DuckDB, нового снапшота не нужно.
5. Запускает живую нагрузку и сборщики метрик.
6. Печатает адрес Grafana, логин `demo`, команду ssh-туннеля и время, когда стенд удалит себя.

Остальные команды: `tunnel` (туннель к Grafana), `url`, `status`, `extend H` (продлить, не больше 12 часов от подъёма), `save` (сохранить данные работающего стенда в S3, демо на несколько минут встаёт на паузу), `provision` (повторить настройку), `down` (удалить стенд, данные в S3 остаются), `data-init` и `data-destroy` (создать и удалить бакет с набором). <!-- src: bench/aws/demo.sh -->

**Как стенд удаляет себя.** Срок жизни по умолчанию 4 часа (1–12 допустимо). Сторож на управляющей машине удаляет стенд по сроку. Если управляющая машина недоступна, каждая из трёх машин выключается сама через 2 часа после срока, и при выключении AWS удаляет её диск. Останется только бесплатная группа безопасности и запись в состоянии terraform, поэтому `down` всё равно нужен. Если `up` упал на середине, срок сокращается до 90 минут. <!-- src: bench/aws/demo.sh; docs/stand.md §1.10.4 -->

**Доступ.** Порт Grafana (3000) снаружи закрыт по умолчанию, смотреть можно через ssh-туннель. Прямой доступ открывается только для адресов, заданных ключом `--grafana-cidr` (блок не шире /8). Пользователь `demo` имеет роль Viewer: смотрит дашборды и ничего не меняет. Анонимного входа нет.

{{diagram:demo-stand}}
<!-- diagram-facts:
region us-east-1, AZ us-east-1c, one security group, arm64 (Graviton), Ubuntu 24.04
hosts:
- src: role source, m7g.2xlarge, 200 GB gp3 (3000 IOPS, 500 MB/s); MariaDB 13.2.1 (InnoDB), db cdc_bench, 8 tables x 10M rows; IAM instance profile for S3
- rep: role replica, m7g.2xlarge, 200 GB gp3 (3000 IOPS, 500 MB/s); MariaDB + DuckDB engine + CDC plugin; table cdc_demo.metrics; metrics timer; IAM instance profile for S3
- cli: role client, m7g.xlarge, 40 GB gp3 (3000 IOPS, 125 MB/s); sysbench (writes 200 tx/s, 4 threads; report queries, 2 streams, user "report"), ProxySQL (port 6033 app, 6032 admin local only), Grafana in Docker (port 3000), metrics timer; no S3 access
- S3 bucket htap-demo-data-<account> (private, TLS only, prefix datasets/): archive of both data dirs (tar+zstd) and manifest current.json; created by terraform/envs/demo-data, outlives the stand
- operator machine: runs bench/aws/demo.sh, terraform, ansible, watchdog timer; ssh to the three hosts (port 22, from operator CIDR only); ssh tunnel to cli:3000
connections:
- cli sysbench writes -> ProxySQL (cli:6033) -> src:3306 (hostgroup 10)
- cli report queries (user report) -> ProxySQL (cli:6033) -> rep:3306 (hostgroup 30, DuckDB)
- rep CDC plugin reads binlog from src:3306
- cli metrics timer reads src:3306 (commits) and local ProxySQL admin 6032; writes rep:3306 table cdc_demo.metrics
- rep metrics timer writes local cdc_demo.metrics
- Grafana (cli:3000) reads rep:3306 cdc_demo.metrics through a MySQL datasource
- src and rep download/upload the dataset archive to/from S3 (restore on up, save on demand)
- viewer browser -> ssh tunnel -> cli:3000 (or direct to 3000 only from --grafana-cidr)
lifetime: operator watchdog destroys the stand after 4 h by default (1-12 h); each host also powers off 2 h after the deadline and AWS deletes its disk
-->

### Что показывают два дашборда

**Дашборд для зрителя (`cdc-demo-story`).** Показывает, что даёт связка:
- время отчётного запроса на реплике DuckDB и свежесть данных на ней (отставание в секундах);
- сравнение отчётов на InnoDB-источнике и на реплике DuckDB по результатам бенчмарка, и запрос по индексу, который остаётся на InnoDB;
- что запись не страдает, пока идут отчёты: p95 задержки записи на источнике и число транзакций источника в секунду рядом с применёнными на реплике;
- маршрутизацию: сколько отчётов в минуту ушло в реплику и сколько записей в секунду пошло в источник;
- стоимость часа аналитической реплики.

**Инженерный (`cdc-demo`).** Показывает состояние механизма:
- скорость применения CDC, скорость получения, число изменённых строк в секунду;
- отставание применения и размер очереди (в записях и в байтах), состояние CDC, возраст последней пробы;
- память DuckDB и размер файла базы DuckDB;
- число транзакций источника в секунду и p95 задержки записи;
- запросы и соединения ProxySQL, число запросов и среднее время по каждой из двух групп (источник и реплика).

<!-- src: ansible/roles/grafana/templates/cdc-demo-story-dashboard.json.j2; cdc-demo-dashboard.json.j2 -->

### Вариант для внешней команды: плейбук на трёх готовых хостах

Тот же стенд ставится плейбуком `playbooks/demo.yml` на три готовых хоста. AWS-ключи и terraform не нужны, плейбук работает только с выданным инвентарём. Этот вариант ещё не запускался ни на AWS, ни на домашнем стенде. Проверены `--syntax-check`, `ansible-lint` и статические проверки.

| Роль | Минимум | Что ставит плейбук |
|---|---|---|
| OLTP (источник) | 4 vCPU, 16 ГБ RAM, 100 ГБ, Ubuntu 24.04 | MariaDB 13.2.1, база `cdc_bench` с фикстурой |
| Аналитика (реплика) | 8 vCPU, 32 ГБ RAM, 150 ГБ, Ubuntu 24.04 | MariaDB 13.2.1, движок DuckDB, модуль CDC `duckdb_cdc.so` |
| Клиент | 4 vCPU, 8 ГБ RAM, 50 ГБ, Ubuntu 24.04 | sysbench, ProxySQL, Docker, Grafana |

Что нужно от внешней команды:
- SSH-ключ и пользователь с sudo без пароля на всех трёх хостах;
- выход в интернет к `archive.mariadb.org`, репозиториям Ubuntu и Docker Hub;
- порт 3306 от реплики к источнику и от клиента к обоим, порт 3000 для Grafana (лучше через туннель); порты ProxySQL (6032, 6033) открывать не нужно, они только локальные;
- модуль `ansible/artifacts/duckdb/duckdb_cdc.so` нужно положить вручную: в релиз он не входит, без него плейбук остановится на роли `cdc_plugin`;
- версии зафиксированы: MariaDB 13.2.1, Grafana 13.3.3, ProxySQL 3.0.13. Другие не проверялись.

Фикстура: восемь таблиц `sbtest1..8` в базе `cdc_bench`, по умолчанию по 1 млн строк (`demo_bench_table_size`). Схемы Magento плейбук не читает и не меняет. Он не настраивает firewall, DNS и TLS для Grafana, не является промышленной установкой (пароль администратора Grafana виден в `docker inspect`). Снапшот в этом варианте согласован по каждой таблице отдельно (один `SELECT` на таблицу), а не по всему кластеру. <!-- src: docs/demo-contract.md §2-§3, §9 -->

### Проверка на AWS

{{demo-live}}

### Статические проверки и тесты с подставными сервисами

| Что | Статус |
|---|---|
| `bench/aws/tests/demo_test.sh` (сценарий `demo.sh` с подставными terraform, aws и ansible) | 68 проверок прошли, 0 не прошли |
| `bench/aws/tests/demo_dashboard_test.sh` (схема и запросы дашбордов, сборщики метрик) | 94 проверки прошли, 0 не прошли |
| terraform-окружения `demo` и `demo-data` | описаны, проверены `terraform validate` и тестами с подставным провайдером |

<!-- src: запуск обоих тестов; docs/stand.md §1.10.9 -->

Эти тесты проверяют логику скриптов и запросы дашбордов. Они не заменяют запуск на реальных машинах: время подъёма и стоимость в документах (15–20 минут с набором из S3, 45–60 минут с нуля, порядка 1 USD в час) остаются оценками.

### Открытые вопросы

1. **Сопряжение с Magento.** Плейбук умеет режим `demo_manage_oltp=false`: на OLTP-хосте ничего не ставится. Тогда не создаются ни фикстура, ни начальный снапшот CDC. Дамп OLTP без своих учётных данных (`snapshot_oltp_user`, `snapshot_oltp_password`) или без `snapshot_oltp_enabled=false` не снимется. Подготовка базы `cdc_bench` с фикстурой в существующей базе остаётся ручной. Демонстрация на реальных таблицах Magento не делалась.
2. **Отдельный репозиторий для ansible и ProxySQL.** Роли `grafana`, `snapshot`, `demo_load` и `proxysql` живут рядом с бенчмарк-инфраструктурой. Решения о выносе нет.
