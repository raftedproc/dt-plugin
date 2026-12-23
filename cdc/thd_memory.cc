#define MYSQL_SERVER 1
#include <my_global.h>
#include <mysql/plugin.h>
#include "sql_class.h"
#include "protocol.h"

#include "thd_memory.h"

#include <zlib.h>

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

std::string Uncompressed(std::string_view value)
{
  if (value.empty()) return {};
  const auto damaged = [] { return std::runtime_error("DT: a compressed value in the log cannot be read"); };
  const unsigned char header = value[0];
  value.remove_prefix(1);
  if (!(header >> 4)) return std::string(value);
  constexpr unsigned zlib = 8;
  const unsigned bytes = header & 7;
  if (header >> 4 != zlib || value.size() < bytes) throw damaged();
  uLongf length = 0;
  for (unsigned i = 0; i < bytes; ++i) length = length << 8 | static_cast<unsigned char>(value[i]);
  value.remove_prefix(bytes);
  std::string out(length, '\0');
  z_stream stream{};
  stream.next_in = reinterpret_cast<Bytef *>(const_cast<char *>(value.data()));
  stream.avail_in = static_cast<uInt>(value.size());
  stream.next_out = reinterpret_cast<Bytef *>(&out[0]);
  stream.avail_out = static_cast<uInt>(out.size());
  if (inflateInit2(&stream, header & 8 ? -MAX_WBITS : MAX_WBITS) != Z_OK) throw damaged();
  const int result = inflate(&stream, Z_FINISH);
  const bool whole = result == Z_STREAM_END && stream.total_out == length;
  inflateEnd(&stream);
  if (!whole) throw damaged();
  return out;
}

std::string FoldServerName(const std::string &name)
{
  std::string out(name.size() * 3 + 1, '\0');
  out.resize(system_charset_info->casedn(name.data(), name.size(), &out[0], out.size()));
  return out;
}

std::function<std::string(std::string_view)> Utf8Converter(const std::string &charset)
{
  const CHARSET_INFO *from = get_charset_by_csname(charset.c_str(), MY_CS_PRIMARY, MYF(0));
  if (!from) throw std::runtime_error("DT: the target does not know the character set " + charset);
  return [from](std::string_view text) {
    std::string out(text.size() * 4 / from->mbminlen + 4, '\0');
    uint errors = 0;
    out.resize(my_convert(&out[0], static_cast<uint32>(out.size()), &my_charset_utf8mb4_general_ci, text.data(),
                          static_cast<uint32>(text.size()), from, &errors));
    return out;
  };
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
