-- Q8: full scan with column aggregates; the most I/O-heavy query in the set.
SELECT COUNT(*) AS n_rows, SUM(k) AS sum_k, SUM(LENGTH(c)) AS sum_c_len,
       AVG(LENGTH(pad)) AS avg_pad_len
FROM sbtest7;
