-- Q2: primary-key range filter with aggregates (no rows returned).
SELECT COUNT(*) AS n_rows, MIN(id) AS min_id, MAX(id) AS max_id, SUM(k) AS sum_k
FROM sbtest2
WHERE id BETWEEN 1000 AND 250000;
