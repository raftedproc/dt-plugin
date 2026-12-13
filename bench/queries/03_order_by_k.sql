-- Q3: sort by the non-indexed k column with a small LIMIT.
-- ProxySQL matches the raw statement text here, so the projection is written
-- exactly as the rule expects: no space after the comma. A space makes the
-- statement miss the rule and fall through to the OLTP hostgroup.
SELECT id,k
FROM sbtest1
ORDER BY k
LIMIT 20;
