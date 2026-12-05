#pragma once

#include "events.h"

#include <cstdint>
#include <string>
#include <vector>

namespace myduck::cdc
{

struct NativeColumn
{
  std::string name;
  std::string charset;
  bool is_unsigned = false;
  bool primary = false;
};

struct NativeTableMeta
{
  std::string database, table;
  std::vector<NativeColumn> columns;
};

class NativeBatch
{
public:
  NativeBatch();
  ~NativeBatch();
  NativeBatch(const NativeBatch &) = delete;
  NativeBatch &operator=(const NativeBatch &) = delete;
  bool Known(const std::string &database, const std::string &table) const;
  void Describe(NativeTableMeta meta);
  void Forget();
  bool Prepare(const std::vector<Effects> &effects, bool checksum, std::vector<unsigned char> &native,
               std::string &reason);
  void Inject(const std::vector<Effects> &effects, size_t first, size_t last,
              const unsigned char *native, unsigned worker, uint64_t base, uint64_t generation) const;

private:
  void *handle_;
};

}
