#pragma once

#include <array>
#include <cstdint>
#include <cstring>
#include <string_view>
#include <zlib.h>

namespace myduck::cdc
{

constexpr size_t SMALL_CRC_BYTES = 256;

inline uint32_t Crc32Small(std::string_view data)
{
  using Tables = std::array<std::array<uint32_t, 256>, 8>;
  static const Tables tables = [] {
    Tables result{};
    for (uint32_t i = 0; i < 256; ++i)
    {
      uint32_t c = i;
      for (int bit = 0; bit < 8; ++bit) c = (c >> 1) ^ (0xedb88320U & (0U - (c & 1)));
      result[0][i] = c;
    }
    for (uint32_t i = 0; i < 256; ++i)
      for (int slice = 1; slice < 8; ++slice)
        result[slice][i] = (result[slice - 1][i] >> 8) ^ result[0][result[slice - 1][i] & 255];
    return result;
  }();
  uint32_t crc = ~0U;
  const auto *p = reinterpret_cast<const unsigned char *>(data.data());
  size_t n = data.size();
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
  while (n >= 8)
  {
    uint64_t word;
    std::memcpy(&word, p, 8);
    word ^= crc;
    crc = tables[7][word & 255] ^ tables[6][(word >> 8) & 255] ^ tables[5][(word >> 16) & 255] ^
          tables[4][(word >> 24) & 255] ^ tables[3][(word >> 32) & 255] ^
          tables[2][(word >> 40) & 255] ^ tables[1][(word >> 48) & 255] ^ tables[0][word >> 56];
    p += 8;
    n -= 8;
  }
#endif
  while (n--) crc = tables[0][(crc ^ *p++) & 255] ^ (crc >> 8);
  return ~crc;
}

inline uint32_t Crc32(std::string_view data)
{
  if (data.size() < SMALL_CRC_BYTES) return Crc32Small(data);
  uLong crc = ::crc32(0L, Z_NULL, 0);
  const auto *p = reinterpret_cast<const Bytef *>(data.data());
  size_t n = data.size();
  while (n)
  {
    const uInt chunk = n > (1U << 30) ? (1U << 30) : static_cast<uInt>(n);
    crc = ::crc32(crc, p, chunk);
    p += chunk;
    n -= chunk;
  }
  return static_cast<uint32_t>(crc);
}

}
