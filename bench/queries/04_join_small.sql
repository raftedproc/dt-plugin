-- Q4: join a 16-row derived table; no reference DDL is needed, so the query
-- behaves the same on DuckDB and InnoDB and does not touch the CDC stream.
SELECT d.bucket AS bucket, COUNT(*) AS n_rows, SUM(s.id) AS sum_id
FROM sbtest3 AS s
JOIN (
  SELECT 0 AS bucket
  UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3
  UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6
  UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9
  UNION ALL SELECT 10 UNION ALL SELECT 11 UNION ALL SELECT 12
  UNION ALL SELECT 13 UNION ALL SELECT 14 UNION ALL SELECT 15
) AS d ON s.k % 16 = d.bucket
GROUP BY d.bucket
ORDER BY d.bucket;
