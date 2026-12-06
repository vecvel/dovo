// OWNER: SHR-09
//
// CRC-32 (the reflected 0x04C11DB7 polynomial of zip, gzip and PNG) for Share on Wi-Fi's streamed
// archives: the arm64 CRC instructions where the CPU has them, else eight table lookups per 8
// bytes.

#ifndef DOVO_CRC32_H
#define DOVO_CRC32_H

#include <stddef.h>
#include <stdint.h>

/// [crc] continued over [length] bytes of [data]; start with 0 and pass the result back in for
/// the next block.
uint32_t dovo_crc32(uint32_t crc, const uint8_t *data, size_t length);

#endif
