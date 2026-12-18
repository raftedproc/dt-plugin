-- Update N consecutive rows per event, the CDC write mix used in the runs.
dofile('/usr/share/sysbench/oltp_read_write.lua')
local rows_per_event = tonumber(os.getenv('CDC_N') or '10')
function sysbench.hooks.before_restart_event(errdesc)
  local code = errdesc.sql_errno
  if code ~= 1213 and code ~= 1020 and code ~= 1205 then
    error('Unexpected retry code ' .. tostring(code))
  end
  con:query('ROLLBACK')
end
function event()
  local tn = sysbench.rand.uniform(1, sysbench.opt.tables)
  local a = sysbench.rand.uniform(0, sysbench.opt.table_size / rows_per_event - 1) * rows_per_event + 1
  con:query(string.format('UPDATE sbtest%d SET k=k+1 WHERE id BETWEEN %d AND %d', tn, a, a + rows_per_event - 1))
end
