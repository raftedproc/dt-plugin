## Озеро данных: Iceberg или DuckLake (оценка по документации)

> **Коротко.** По документации DuckLake ближе к нуждам CDC, Iceberg шире поддержан другими движками и облачными сервисами. У обоих форматов есть препятствие для записи из CDC: у Iceberg риск двойной записи при повторной отправке коммита, у DuckLake каталог на PostgreSQL вместо MariaDB.
> Это оценка по документации и тикетам проектов: озеро не собирали и не мерили.

Сейчас реплика хранит данные в одном файле DuckDB на одной машине. В озере те же таблицы могли бы читать несколько реплик и внешние инструменты (Iceberg — Athena, Spark, Snowflake; DuckLake — Spark, Trino, DataFusion), а длинная история изменений хранилась бы дёшево. <!-- src: docs/iceberg-ducklake.md §1–§2 (DuckLake: клиенты Spark, Trino, DataFusion; Iceberg: Athena, Snowflake, Spark, S3 Tables) -->

| | Iceberg | DuckLake |
|---|---|---|
| Каталог | отдельная служба (REST-каталог) | обычная SQL-база; рекомендован PostgreSQL, MySQL не рекомендован |
| Запись из DuckDB | INSERT, UPDATE, DELETE, MERGE только через REST-каталог, только merge-on-read; сжатие файлов есть (`iceberg_rewrite_data_files`), удаление старых версий таблицы и потерянных файлов — вне DuckDB | INSERT, UPDATE, DELETE, MERGE, транзакции на несколько таблиц |
| Главное препятствие | открытый тикет `duckdb-iceberg` #1792: повторная отправка коммита после таймаута может записать строки дважды | каталог нужен на PostgreSQL; MariaDB как каталог не проверена |

Для обоих форматов предложенное подключение озера к MariaDB (MDEV-41384) привязано к DuckDB 1.5.5 и умеет только чтение и INSERT, а реплика работает на DuckDB 2.0.1. <!-- src: docs/iceberg-ducklake.md §2 (таблица сравнения), §3.1 MDEV-41384, §3.3 #1792; gh: duckdb/duckdb-iceberg#1792 open; https://ducklake.select/docs/stable/duckdb/usage/choosing_a_catalog_database.html: «We therefore do not recommend to use MySQL as a catalog for DuckLake» -->

Задержка записи в озеро и скорость обоих форматов с применителем CDC неизвестны.
