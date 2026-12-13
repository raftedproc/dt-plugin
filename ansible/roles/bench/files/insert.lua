-- Insert-only workload for the source.
function thread_init()
  drv = sysbench.sql.driver()
  con = drv:connect()
end
function thread_done()
  con:disconnect()
end
function event()
  local t = sysbench.rand.uniform(1, sysbench.opt.tables)
  con:query(string.format("INSERT IGNORE INTO sbtest%d (id,k,c,pad) VALUES (%d,%d,'%s','%s')", t,
    sysbench.rand.uniform(1, 2000000000), sysbench.rand.uniform(1, 10000000),
    sysbench.rand.string(string.rep('@', 120)), sysbench.rand.string(string.rep('@', 60))))
end
