#pragma once

#include <array>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <string_view>
#include <zlib.h>

#if defined(__aarch64__) && defined(__linux__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
#include <arm_acle.h>
#include <sys/auxv.h>
#include <asm/hwcap.h>
#endif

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

inline uint32_t Crc32Zlib(std::string_view data)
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

inline std::atomic<bool> crc32_hardware_requested{true};

#if defined(__aarch64__) && defined(__linux__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
__attribute__((target("+crc"))) inline uint32_t Crc32Hardware(std::string_view data)
{
  uint32_t crc = ~0U;
  const auto *p = reinterpret_cast<const unsigned char *>(data.data());
  size_t n = data.size();
  while (n >= 32)
  {
    uint64_t words[4];
    std::memcpy(words, p, sizeof(words));
    crc = __crc32d(crc, words[0]);
    crc = __crc32d(crc, words[1]);
    crc = __crc32d(crc, words[2]);
    crc = __crc32d(crc, words[3]);
    p += 32;
    n -= 32;
  }
  while (n >= 8)
  {
    uint64_t word;
    std::memcpy(&word, p, 8);
    crc = __crc32d(crc, word);
    p += 8;
    n -= 8;
  }
  if (n >= 4)
  {
    uint32_t word;
    std::memcpy(&word, p, 4);
    crc = __crc32w(crc, word);
    p += 4;
    n -= 4;
  }
  while (n--) crc = __crc32b(crc, *p++);
  return ~crc;
}

inline bool Crc32HardwareAvailable()
{
  static const bool available = (getauxval(AT_HWCAP) & HWCAP_CRC32) != 0;
  return available;
}
#else
inline uint32_t Crc32Hardware(std::string_view data)
{
  return Crc32Zlib(data);
}

inline bool Crc32HardwareAvailable()
{
  return false;
}
#endif

inline void SetCrc32Hardware(bool enabled)
{
  crc32_hardware_requested.store(enabled, std::memory_order_relaxed);
}

inline bool Crc32HardwareActive()
{
  return crc32_hardware_requested.load(std::memory_order_relaxed) && Crc32HardwareAvailable();
}

inline uint32_t Crc32(std::string_view data)
{
#if defined(__aarch64__) && defined(__linux__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
  if (Crc32HardwareActive()) return Crc32Hardware(data);
#endif
  return Crc32Zlib(data);
}

}
