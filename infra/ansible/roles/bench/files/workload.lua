-- sysbench workload used by the CDC measurements.
-- Creates the fixture without writing it to the binlog, retries deadlocks.
dofile('/usr/share/sysbench/oltp_read_write.lua')
local original = create_table
function create_table(drv, con, n)
  con:query('SET SESSION sql_log_bin=0')
  original(drv, con, n)
end
function sysbench.hooks.before_restart_event(errdesc)
  local code = errdesc.sql_errno
  if code ~= 1213 and code ~= 1020 and code ~= 1205 then
    error('Unexpected retry code ' .. tostring(code))
  end
  con:query('ROLLBACK')
  io.stderr:write(string.format('CDC_RETRY sql_errno=%d thread=%d\n', code, sysbench.tid))
end
