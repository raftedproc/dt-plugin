-- Q1: low-cardinality GROUP BY over one sbtest table.
-- Matches the stand's ProxySQL report rule prefix and is valid on both the
-- DuckDB engine and plain InnoDB: only expressions, aggregates and aliases.
SELECT k % 100 AS bucket, COUNT(*) AS n_rows, SUM(id) AS sum_id
FROM sbtest1
GROUP BY bucket
ORDER BY bucket;
