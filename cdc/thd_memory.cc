#define MYSQL_SERVER 1
#include <my_global.h>
#include <mysql/plugin.h>
#include "sql_class.h"
#include "protocol.h"

#include "thd_memory.h"

namespace myduck::cdc
{

bool InitServerThread()
{
  return my_thread_init() == 0;
}

void EndServerThread()
{
  my_thread_end();
}

std::string FoldServerName(const std::string &name)
{
  std::string out(name.size() * 3 + 1, '\0');
  out.resize(system_charset_info->casedn(name.data(), name.size(), &out[0], out.size()));
  return out;
}

void ReleaseStatementMemory(void *local_connection)
{
  if (!local_connection) return;
  THD *thd = static_cast<Protocol *>(local_connection)->thd;
  if (!thd) return;
  THD *previous = current_thd;
  set_current_thd(thd);
  thd->lex->m_sql_cmd = nullptr;
  thd->reset_query();
  free_root(thd->mem_root, MYF(MY_KEEP_PREALLOC));
  set_current_thd(previous);
}

}
