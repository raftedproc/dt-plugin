-- Q5: filtered aggregate over the text columns.
SELECT COUNT(*) AS n_rows, MIN(id) AS min_id, MAX(id) AS max_id,
       SUM(k) AS sum_k, AVG(k) AS avg_k, MAX(LENGTH(c)) AS max_c_len
FROM sbtest4
WHERE k % 10 = 0;
