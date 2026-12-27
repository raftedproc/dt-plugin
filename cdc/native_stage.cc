#include "native_stage.h"
#include "applier.h"
#include "plugin.h"

#include <stdexcept>

namespace myduck::cdc
{
namespace
{
[[noreturn]] void Throw(const std::string &error)
{
  const std::string message = error + FailureCause(error);
  if (Passes(error)) throw LockConflict(0, message);
  throw std::runtime_error(message);
}

struct EffectViews
{
  std::vector<duckdb_cdc_effect> effects;
  std::vector<const char *> statements;
  std::vector<size_t> lengths;

  EffectViews(const std::vector<Effects> &source, size_t first, size_t last)
  {
    size_t total = 0;
    for (size_t i = first; i < last; ++i) total += source[i].statements.size();
    statements.reserve(total);
    lengths.reserve(total);
    for (size_t i = first; i < last; ++i)
      for (const auto &statement : source[i].statements)
      {
        statements.push_back(statement.data());
        lengths.push_back(statement.size());
      }
    effects.reserve(last - first);
    size_t offset = 0;
    for (size_t i = first; i < last; ++i)
    {
      const size_t count = source[i].statements.size();
      effects.push_back({statements.data() + offset, lengths.data() + offset, count});
      offset += count;
    }
  }
};
}

NativeBatch::NativeBatch() : handle_(EngineApi()->native_create())
{
  if (!handle_) throw std::runtime_error("CDC native: cannot create the native decoder");
}

NativeBatch::~NativeBatch()
{
  EngineApi()->native_destroy(handle_);
}

bool NativeBatch::Known(const std::string &database, const std::string &table) const
{
  return EngineApi()->native_known(handle_, database.c_str(), table.c_str()) != 0;
}

void NativeBatch::Describe(NativeTableMeta meta)
{
  std::vector<duckdb_native_column> columns;
  columns.reserve(meta.columns.size());
  for (const auto &column : meta.columns)
    columns.push_back({column.name.c_str(), column.charset.c_str(), column.is_unsigned ? 1 : 0,
                       column.primary ? 1 : 0});
  if (EngineApi()->native_describe(handle_, meta.database.c_str(), meta.table.c_str(), columns.data(),
                                   columns.size()))
    throw std::runtime_error("CDC native: cannot describe " + meta.database + "." + meta.table);
}

void NativeBatch::Forget()
{
  EngineApi()->native_forget(handle_);
}

bool NativeBatch::Prepare(const std::vector<Effects> &effects, bool checksum, std::vector<unsigned char> &native,
                          std::string &reason)
{
  EffectViews views(effects, 0, effects.size());
  native.assign(views.statements.size(), 0);
  char buffer[1024] = {0};
  int status = EngineApi()->native_prepare(handle_, views.effects.data(), views.effects.size(),
                                           checksum ? 1 : 0, native.data(), native.size(), buffer,
                                           sizeof(buffer));
  if (status < 0) Throw(buffer);
  if (!status) reason = buffer;
  return status > 0;
}

void NativeBatch::Inject(const std::vector<Effects> &effects, size_t first, size_t last,
                         const unsigned char *native, unsigned worker, uint64_t base,
                         uint64_t generation) const
{
  EffectViews views(effects, first, last);
  char buffer[1024] = {0};
  if (EngineApi()->native_inject(handle_, views.effects.data(), 0, views.effects.size(), native, worker, base,
                                 generation, buffer, sizeof(buffer)))
    Throw(buffer);
}

}
