// OWNER: SHR-09
//
// CRC-32 for Share on Wi-Fi's archives (dovo_crc32.h). The hardware path runs the arm64 CRC32X
// instruction over 8 bytes at a time; CPUs without it (and other architectures) use eight
// 256-entry tables, built once, that fold 8 bytes per step.

#include "dovo_crc32.h"

#include <pthread.h>
#include <string.h>

#if defined(__APPLE__)
#include <sys/sysctl.h>
#endif

static uint32_t tables[8][256];
#if defined(__aarch64__)
static int hardware;
#endif
static pthread_once_t ready = PTHREAD_ONCE_INIT;

static void prepare(void) {
  for (uint32_t i = 0; i < 256; i++) {
    uint32_t c = i;
    for (int k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
    tables[0][i] = c;
  }
  for (uint32_t i = 0; i < 256; i++) {
    for (int t = 1; t < 8; t++) tables[t][i] = (tables[t - 1][i] >> 8) ^ tables[0][tables[t - 1][i] & 0xFF];
  }
#if defined(__aarch64__) && defined(__APPLE__)
  int present = 0;
  size_t size = sizeof(present);
  hardware = sysctlbyname("hw.optional.armv8_crc32", &present, &size, NULL, 0) == 0 && present;
#endif
}

static uint32_t crc_tables(uint32_t c, const uint8_t *p, size_t n) {
  while (n >= 8) {
    uint32_t lo, hi;
    memcpy(&lo, p, 4);
    memcpy(&hi, p + 4, 4);
#if defined(__BIG_ENDIAN__)
    lo = __builtin_bswap32(lo);
    hi = __builtin_bswap32(hi);
#endif
    lo ^= c;
    c = tables[7][lo & 0xFF] ^ tables[6][(lo >> 8) & 0xFF] ^ tables[5][(lo >> 16) & 0xFF] ^ tables[4][lo >> 24] ^
        tables[3][hi & 0xFF] ^ tables[2][(hi >> 8) & 0xFF] ^ tables[1][(hi >> 16) & 0xFF] ^ tables[0][hi >> 24];
    p += 8;
    n -= 8;
  }
  while (n--) c = tables[0][(c ^ *p++) & 0xFF] ^ (c >> 8);
  return c;
}

#if defined(__aarch64__)
__attribute__((target("crc"))) static uint32_t crc_hardware(uint32_t c, const uint8_t *p, size_t n) {
  while (n >= 8) {
    uint64_t v;
    memcpy(&v, p, 8);
    c = __builtin_arm_crc32d(c, v);
    p += 8;
    n -= 8;
  }
  while (n--) c = __builtin_arm_crc32b(c, *p++);
  return c;
}
#endif

uint32_t dovo_crc32(uint32_t crc, const uint8_t *data, size_t length) {
  pthread_once(&ready, prepare);
  uint32_t c = ~crc;
#if defined(__aarch64__)
  if (hardware) return ~crc_hardware(c, data, length);
#endif
  return ~crc_tables(c, data, length);
}
