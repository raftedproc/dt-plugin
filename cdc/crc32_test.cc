#include "crc32.h"

#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <stdexcept>
#include <string>
#include <zlib.h>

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

uint32_t Zlib(std::string_view bytes)
{
  uLong crc= ::crc32(0L, Z_NULL, 0);
  crc= ::crc32(crc, reinterpret_cast<const Bytef *>(bytes.data()), static_cast<uInt>(bytes.size()));
  return static_cast<uint32_t>(crc);
}

void Check(bool ok)
{
  if (!ok) throw std::runtime_error("crc32 test failed");
}

std::string Random(size_t size, uint64_t seed)
{
  std::string data(size, 0);
  uint64_t state= seed;
  for (auto &c : data)
  {
    state^= state << 13;
    state^= state >> 7;
    state^= state << 17;
    c= static_cast<char>(state);
  }
  return data;
}

void Basics()
{
  Check(myduck::cdc::Crc32("123456789") == 0xcbf43926);
  Check(myduck::cdc::Crc32("") == 0);
  auto data= Random(5000, 88172645463325252ULL);
  for (size_t offset : {0, 1, 3, 7})
    for (size_t length= 0; length + offset <= data.size() && length < 1100; ++length)
      Check(myduck::cdc::Crc32(std::string_view(data).substr(offset, length)) ==
            Oracle(data.substr(offset, length)));
  for (size_t length : {2047, 2048, 2049, 4096, 4999, 5000})
    Check(myduck::cdc::Crc32(std::string_view(data).substr(0, length)) == Oracle(data.substr(0, length)));
}

uint64_t AgainstZlib()
{
  uint64_t checked= 0;
  auto data= Random((4u << 20) + 64, 0x9e3779b97f4a7c15ULL);
  for (size_t offset= 0; offset < 16; ++offset)
  {
    for (size_t length= 0; length <= 5000; ++length)
    {
      std::string_view view(data.data() + offset, length);
      const uint32_t expected= Zlib(view);
      Check(myduck::cdc::Crc32(view) == expected);
      Check(myduck::cdc::Crc32Zlib(view) == expected);
      if (myduck::cdc::Crc32HardwareAvailable()) Check(myduck::cdc::Crc32Hardware(view) == expected);
      ++checked;
    }
    for (size_t length : {size_t(65536), size_t(65537), size_t(1) << 20, (size_t(4) << 20) + 33})
    {
      std::string_view view(data.data() + offset, length);
      const uint32_t expected= Zlib(view);
      Check(myduck::cdc::Crc32(view) == expected);
      if (myduck::cdc::Crc32HardwareAvailable()) Check(myduck::cdc::Crc32Hardware(view) == expected);
      ++checked;
    }
  }
  for (uint64_t seed= 1; seed <= 2000; ++seed)
  {
    const size_t length= static_cast<size_t>((seed * 2654435761u) % 9000);
    auto bytes= Random(length + 16, seed);
    std::string_view view(bytes.data() + seed % 16, length);
    const uint32_t expected= Zlib(view);
    Check(myduck::cdc::Crc32(view) == expected);
    if (myduck::cdc::Crc32HardwareAvailable()) Check(myduck::cdc::Crc32Hardware(view) == expected);
    ++checked;
  }
  return checked;
}
}

int main()
{
  try
  {
    const char *expect_hardware= std::getenv("CDC_EXPECT_CRC32_HW");
    if (expect_hardware && std::string(expect_hardware) == "1")
      Check(myduck::cdc::Crc32HardwareAvailable());
    myduck::cdc::SetCrc32Hardware(false);
    Check(!myduck::cdc::Crc32HardwareActive());
    Basics();
    const uint64_t software= AgainstZlib();
    myduck::cdc::SetCrc32Hardware(true);
    Check(myduck::cdc::Crc32HardwareActive() == myduck::cdc::Crc32HardwareAvailable());
    Basics();
    const uint64_t switched= AgainstZlib();
    myduck::cdc::SetCrc32Hardware(false);
    std::cout << "crc32 hardware " << (myduck::cdc::Crc32HardwareAvailable() ? "available" : "not available")
              << ", " << software + switched << " buffers matched zlib\n";
    std::cout << "crc32 tests passed\n";
    return 0;
  }
  catch (const std::exception &error)
  {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
