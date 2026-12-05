#include "crc32.h"

#include <cstdint>
#include <iostream>
#include <stdexcept>
#include <string>

namespace
{
uint32_t Oracle(const std::string &bytes)
{
  uint32_t crc= 0xffffffff;
  for (unsigned char byte : bytes)
  {
    crc^= byte;
    for (unsigned i= 0; i < 8; ++i)
      crc= (crc >> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
  }
  return ~crc;
}

void Check(bool ok)
{
  if (!ok) throw std::runtime_error("crc32 test failed");
}
}

int main()
{
  try
  {
    Check(myduck::cdc::Crc32("123456789") == 0xcbf43926);
    Check(myduck::cdc::Crc32("") == 0);
    std::string data(5000, 0);
    uint64_t state= 88172645463325252ULL;
    for (auto &c : data)
    {
      state^= state << 13;
      state^= state >> 7;
      state^= state << 17;
      c= static_cast<char>(state);
    }
    for (size_t offset : {0, 1, 3, 7})
      for (size_t length= 0; length + offset <= data.size() && length < 1100; ++length)
        Check(myduck::cdc::Crc32(std::string_view(data).substr(offset, length)) ==
              Oracle(data.substr(offset, length)));
    for (size_t length : {2047, 2048, 2049, 4096, 4999, 5000})
      Check(myduck::cdc::Crc32(std::string_view(data).substr(0, length)) == Oracle(data.substr(0, length)));
    std::cout << "crc32 tests passed\n";
    return 0;
  }
  catch (const std::exception &error)
  {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
