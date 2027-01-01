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

std::function<std::string(std::string_view)> Utf8Converter(const std::string &charset, std::bitset<128> &plain)
{
  const CHARSET_INFO *from = get_charset_by_csname(charset.c_str(), MY_CS_PRIMARY, MYF(0));
  if (!from) throw std::runtime_error("DT: the target does not know the character set " + charset);
  for (char byte = 0; from->mbminlen == 1; ++byte)
  {
    char out[4];
    uint errors = 0;
    plain[byte] = my_convert(out, sizeof(out), &my_charset_utf8mb4_general_ci, &byte, 1, from, &errors) == 1 &&
                  !errors && out[0] == byte;
    if (byte == 127) break;
  }
  return [from, charset](std::string_view text) {
    std::string out(text.size() * 4 / from->mbminlen + 4, '\0');
    uint errors = 0;
    out.resize(my_convert(&out[0], static_cast<uint32>(out.size()), &my_charset_utf8mb4_general_ci, text.data(),
                          static_cast<uint32>(text.size()), from, &errors));
    if (errors)
      throw std::runtime_error("DT: a text in the character set " + charset + " holds a character that has no equivalent "
                               "in UTF-8");
    return out;
  };
}

std::string CharsetName(unsigned collation)
{
  const CHARSET_INFO *found = get_charset(collation, MYF(0));
  if (!found) throw std::runtime_error("DT: the target does not know the collation " + std::to_string(collation));
  return std::string(found->cs_name.str, found->cs_name.length);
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
