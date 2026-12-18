# Инвентарь magento (демо-стенд)

Пример инвентаря для трёх хостов Александра. Скопируйте каталог, впишите
адреса и имена вместо `*_PLACEHOLDER`, проверьте SSH-доступ с control-хоста:

```
cp -r inventories/magento inventories/magento-alexander
$EDITOR inventories/magento-alexander/hosts.yml
ansible -i inventories/magento-alexander/hosts.yml all -m ansible.builtin.ping
```

## Что заполнить

| Поле | Значение |
|---|---|
| `ansible_user` | пользователь с `sudo` без пароля (в примере `ubuntu`) |
| `OLTP_PUBLIC_IP_PLACEHOLDER` | адрес, по которому control-хост ходит на OLTP |
| `OLTP_PRIVATE_IP_PLACEHOLDER` | адрес OLTP в сети стенда (для Grafana и CDC) |
| `ANALYTICS_*` | то же для аналитического хоста |
| `CLIENT_*` | то же для клиента, где живут ProxySQL и Grafana |

`private_ip` можно оставить равным публичному адресу, если хосты не в одной
сети: главное, чтобы с клиента открывались 3306 (OLTP и аналитика) и чтобы
аналитика могла читать binlog источника.

## Группы

| Группа | Хост | Зачем |
|---|---|---|
| `oltp` | OLTP | MariaDB/MySQL Магенты; здесь создаётся база `cdc_bench` с фикстурой |
| `analytics` | аналитика | MariaDB + DuckDB engine + `duckdb_cdc.so`, сюда приходит CDC |
| `client` | клиент | sysbench, ProxySQL, Grafana, сборщик метрик |
| `source` | алиас `oltp` | существующие роли читают группу `source` |
| `replica` | алиас `analytics` | существующие роли читают группу `replica` |

Один и тот же хост входит в две группы: `oltp` (контракт) и `source`
(group_vars существующих ролей). Это штатное поведение Ansible.

## Переменные контракта

`group_vars/all.yml` задаёт `demo_mode`, `oltp_host`, `analytics_host`,
`proxysql_host` и размер демо-фикстуры. Подробности — `docs/demo-contract.md`.

Маршрутизация отчётов в ProxySQL (пользователь `report`, паттерн правила и
проверочный запрос) здесь не задаётся: `playbooks/demo.yml` берёт её из
`vars/demo_proxysql.yml`, того же файла, что и AWS-стенд. Переопределить
значение на один запуск можно через `-e`.

## Проверка без запуска

```
ansible-playbook -i inventories/magento/hosts.yml playbooks/demo.yml --syntax-check
```

`--syntax-check` не подключается к хостам и не требует реальных адресов.
