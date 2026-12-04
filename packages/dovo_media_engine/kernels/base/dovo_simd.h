// OWNER: NAT-SIMD
//
// Dovo's own SIMD kernels for the software decoders' hot loops (docs/v1.2/player/NATIVE_ENGINE.md,
// "SIMD kernels"). Each kernel is C with NEON intrinsics on arm64 and a plain C path elsewhere;
// every kernel reproduces its Swift reference exactly (tool/native_codecs checks it on random
// input). The headers are plain C so the pod's umbrella header can carry them to Swift. This header
// gathers every kernel's: the shared ones here in base/, the audio and video ones in ../av/.

#ifndef DOVO_SIMD_H
#define DOVO_SIMD_H

#include "../av/dovo_simd_vp9.h"
#include "../av/dovo_simd_vc1.h"
#include "../av/dovo_simd_audio.h"
#include "../av/dovo_simd_idct.h"
#include "dovo_crc32.h"

#endif
