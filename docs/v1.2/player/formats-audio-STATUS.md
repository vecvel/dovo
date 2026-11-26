# formats-audio: status (paused 2026-11-25)

Branch `formats-audio`, from `v1.2-wip`. Paused by the owner to free the Mac for a phone build.
**The code has not been built yet**: the first harness build was interrupted. Start by building it.

## Done (written, not yet compiled)

- **Shared framework**
  - `RawAudioReader.swift`: `MediaContainer.rawAudio` reader for standalone audio files.
    - Per-format `RawAudioDemuxer` registry.
    - `IndexedAudioDemuxer`: seek-table formats.
    - `AudioTagReader`: ID3v2.2/2.3/2.4 with APIC cover, APEv1/v2 with binary cover, ID3v1.
    - Companion-file opener for WavPack `.wvc`.
  - `NativeIntegerPcm.swift`: `NativeIntegerPcmDecoder` (integer samples, so the harness can
    compare bit-exactly) and `IntegerPcmOutput` (Float32 sample buffers, WAVE channel-mask
    layouts).
  - `NativeAudioFormats.swift`: routing for the new codec ids, called from the `default:` branch
    of `NativeFormats.audio`. It maps MP4 `samr`/`sawb`/`ac-4`/`mha1`/`mhm1` from
    `A_QUICKTIME/<type>`.
  - `MediaReader.swift`: small additive hook. It adds the `rawAudio` case, the extensions, and
    tries raw audio before the extension fallback.
  - Harness `main.swift`: new mode `rawpcm <file> <out> [seconds]`. It decodes the first audio
    track through the reader and routing, writes s32le left-justified for integer decoders
    (f32le otherwise), and prints tags.
- **TTA** (`TtaFile.swift`): reader using the seek table, and the decoder (adaptive Rice, 8-tap
  sign-sign filter, fixed predictor, channel decorrelation). Plain TTA1 only; password-protected
  files stay on libmpv.
- **DSD** (`DsdFile.swift`):
  - DSF reader with its ID3v2 tag.
  - DSDIFF reader:
    - uncompressed DSD and DST;
    - the DIIN title and artist, and the ID3 chunk;
    - DSTI index seek, otherwise a proportional seek with resync.
  - DST frame decoder: single segment per channel.
  - Our own two-stage decimation filter: Kaiser FIR byte tables down to 352.8 kHz, then a 256-tap
    vDSP stage down to 88.2 kHz (176.4 kHz for DSD256 and up).

## Placeholders (stub files that compile to "not supported")

`AmrFile.swift`, `WavPackFile.swift`, `MusepackFile.swift`, `Ac4File.swift` and
`MpeghFormat.swift`.

Codec ids are fixed in `NativeAudioFormats.swift`:

| Codec | Ids |
|---|---|
| AMR | `A_AMR/NB`, `A_AMR/WB` (formats-containers must route its 3GP AMR tracks to these) |
| Monkey's Audio | `A_APE` |
| WavPack | `A_WAVPACK4` |
| TTA | `A_TTA1` |
| Musepack | `A_MPC/SV7`, `A_MPC/SV8` |
| DSD | `A_DSD/LSBF`, `A_DSD/MSBF`, `A_DSD/MSBF/INTERLEAVED`, `A_DST` |
| AC-4 | `A_AC4` |
| MPEG-H | `A_MPEGH/MHA1`, `A_MPEGH/MHM1` |

## Next steps

1. Build the harness and fix compile errors.
   - Use a source snapshot so edits don't break the build: the scratch script `build.sh` copies
     `ios/Classes/Native` and builds there.
   - Note: `run.sh` writes to the shared `$TMPDIR/dovo_native_codecs`, so parallel agents
     overwrite each other. Run it with your own `TMPDIR`.
2. TTA: `rawpcm` vs the oracle's s32le decode on
   `dovo-test-media/audio/tta/*.tta`; it must be bit-exact.
3. DST check:
   - Write the DST-decoded DSD into a DSF file.
   - Decode it with the installed oracle (its own DSD-to-PCM), and decode the original
     `.dff` with the oracle too. Identical floats mean our DST layer is lossless.
   - DSD decimation: there is no spec; report our filter's response and the SNR against the oracle
     after resampling and alignment.
4. AMR-NB/WB: fixed point following 3GPP TS 26.073/26.173 (all modes, DTX/SID/comfort noise).
   - Raw `.amr`/`.awb` reader with the frame-size scan.
   - Oracle: the installed 3GPP fixed-point AMR decoders; it
     must be bit-exact.
5. Monkey's Audio: **done** (branch `formats-audio-ape`).
   - `ApeFile.swift` (reader), `ApeDecoder.swift`, `ApeEntropy.swift`, `ApePrediction.swift`, and
     `ApeTables.swift` from `tool/native_codecs/gen_ape_tables.py` (reference numbers: the range
     coder's symbol frequencies, starting weights, filter stages per level; Licences credit).
   - Reader: both header layouts (before 3.98 and the 3.98+ descriptor), the seek table (32-bit
     wrap past 4 GiB handled) and the pre-3.81 start-bit table, cut files (the frame the cut runs
     through is kept short). Seeks land on a frame; no pre-roll.
   - Decoder: versions 3.80–3.99, all five levels (insane from 3.93), mono, stereo, pseudo-stereo
     and silent frames, 8/16/24 bits; every entropy generation (pre-3.86 Rice, 3.86–3.89 Rice,
     3.90–3.92 range coder with the channel restart, 3.93–3.98, 3.99), the pre-3.93 predictors with
     their long filters, the 3.93 and 3.95+ predictors, 16 to 1280-tap stages with both step rules,
     and the 24-bit stereo 32/64-bit prediction choice.
   - Bit-exact against the oracle's s32le on all 19 files in `dovo-test-media/audio/ape/` (the 14
     cut test files plus `luckynight-mac399-c2000`, `sh3-mac397-c2000`, `sandra-mac397-c3000-cut`,
     `ticket1662-mac399-c2000`, `ticket1675-mac399-c5000`), on 36 of 39 header-edited variants
     (other levels, mono, 8/24 bits on the same coded data; the other 3 are the double-overflow
     case below) and on 12 synthetic range-coded files (mono, pseudo-stereo, silence, 8/24 bits,
     wide pivots). Fuzzing (truncated and corrupted copies): no crash, no hang.
   - Speed (`-O` Mac harness): `luckynight-mac394b1-c4000` (3.3 s) in 16 ms, about 210× real
     time; 3.99 normal about 260×, 3.99 insane about 80×.
   - Pre-3.90 frames whose CRC has its top bit set read the flags word from the bit stream (the
     oracle reads it from the frame's first bytes); no test file has such a frame.
   - Not covered: versions before 3.80 and after 3.99, 32-bit and multichannel streams (newer
     encoders; no oracle, no samples), and damaged 24-bit stereo where both prediction widths
     overflow (the oracle then reads a misaligned history; ours stays on 32 bits).
6. WavPack: lossless, hybrid, float, multichannel and `.wvc` (blocks with their correction
   blocks appended).
   - Samples: `dovo-test-media/audio/wavpack/` (28 files); must be bit-exact.
7. Musepack SV7/SV8: reader (SV8 packets with the ST seek table; SV7 frames are bit-packed) and the
   decoder.
   - Compare by SNR against the oracle (float synthesis).
8. AC-4 and MPEG-H:
   - Neither the oracle nor its current source has a decoder. The public test suite only has samples (`ac4/` with
     `clip-stereo-ref.pcm`, and one MPEG-H LC file).
   - Plan:
     - MP4 `dac4`/`mhaC`, TS (AC-4 DVB descriptor; MPEG-H stream types 0x2D/0x2E) and a raw
       `.ac4` sync-frame reader.
     - TOC/presentation parsing.
     - An AC-4 decoder from ETSI TS 103 190-1/-2 as far as it can be reached; list the gaps.
   - MPEG-H: ISO/IEC 23008-3 is not freely available, so the decoder is likely gap-only.
     Until then the tracks must show as unsupported, never as silent.
9. Mp4Demuxer/TS hooks for `ac-4`/`mha1`/`mhm1` config boxes (additive). Then the whole-plugin iOS
   typecheck, the DTS/TrueHD regressions, the third-party-name grep, and an update to
   NATIVE_ENGINE.md.

## Test media

These files are already downloaded to `/Users/besaoct/Desktop/vecvel/dovo-test-media/audio/`
(49 MB): `amrnb`, `amrwb`, `ape`, `tta`, `wavpack`, `musepack`, `dsd` (DST .dff with reference
PCM), `ac4` and `mpegh`.

The reference source is kept outside the repo, in the session scratchpad (`ref/ff`).
