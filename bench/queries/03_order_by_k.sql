-- Q3: sort by the k column with a small LIMIT (the index k_1 is usable, but
-- the plan is a light 20-row index scan and the report still crosses engines).
-- ProxySQL matches the raw statement text of rule 1, so the statement is kept
-- on one line with no space after the comma: a newline or a space after
-- "id," makes it miss the rule and fall through to the OLTP hostgroup.
SELECT id,k FROM sbtest1 ORDER BY k LIMIT 20;
