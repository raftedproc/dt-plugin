-- Q7: top-5 groups by a computed sum.
-- Matches the stand's ProxySQL rule prefix (k % 100 AS bucket, ...).
SELECT k % 100 AS bucket, SUM(id) AS sum_id, COUNT(*) AS n_rows
FROM sbtest6
GROUP BY bucket
ORDER BY sum_id DESC
LIMIT 5;
