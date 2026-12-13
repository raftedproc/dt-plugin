-- Q6: 1000-group aggregation with an ORDER BY on the aggregate.
-- Matches the stand's ProxySQL rule prefix (k % 1000 AS b, ...).
SELECT k % 1000 AS b, COUNT(*) AS n_rows, AVG(LENGTH(c)) AS avg_c_len
FROM sbtest5
GROUP BY b
ORDER BY n_rows DESC
LIMIT 10;
