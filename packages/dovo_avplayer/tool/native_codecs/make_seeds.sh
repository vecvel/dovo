#!/bin/sh
# Small seed files for fuzz.py, one or more per reader and decoder, written OUTSIDE the repo:
#
#   make_seeds.sh <media folder>      (writes <media folder>/seeds)
#
# Synthetic pictures and tones are encoded with the reference tools on this Mac; formats they
# cannot write (VC-1, WMA Pro / Lossless / Voice, DTS-HD, PGS …) are cut from the public sample
# suite under <media folder>/fate-suite when it is there.
set -u
media="$1"
out="$media/seeds"
fate="$media/fate-suite"
mkdir -p "$out"
ff() { ffmpeg -v error -y "$@" < /dev/null || echo "seed failed: $*" >&2; }
v="-f lavfi -i testsrc2=size=176x144:rate=15:duration=1.2"
a="-f lavfi -i sine=frequency=440:sample_rate=44100:duration=1.2"
a48="-f lavfi -i sine=frequency=330:sample_rate=48000:duration=1.2"
# shellcheck disable=SC2086
{
ff $v $a -c:v libvpx -b:v 150k -g 6 -c:a libvorbis "$out/vp8_vorbis.webm"
ff $v $a48 -c:v libvpx-vp9 -b:v 120k -g 6 -c:a libopus "$out/vp9_opus.webm"
ff $v $a48 -c:v mpeg2video -b:v 300k -g 6 -bf 2 -c:a dca -strict -2 -ac 2 "$out/mpeg2_dts.mkv"
ff $v $a48 -c:v mpeg4 -b:v 200k -g 6 -bf 2 -c:a truehd -strict -2 -ac 2 "$out/mpeg4_truehd.mkv"
ff $v $a -c:v libtheora -b:v 200k -g 6 -c:a libvorbis "$out/theora_vorbis.mkv"
ff $v $a -c:v mjpeg -q:v 8 -c:a pcm_s16le "$out/mjpeg_pcm.mkv"
ff $v $a -c:v libx264 -preset ultrafast -g 6 -c:a aac -b:a 48k "$out/h264_aac.mkv"
ff $v $a48 -c:v mpeg2video -b:v 300k -g 6 -bf 2 -c:a mp2 -b:a 64k "$out/mpeg2_mp2.ts"
ff $v $a48 -c:v libx264 -preset ultrafast -g 6 -c:a aac -b:a 48k "$out/h264_aac.ts"
ff $v $a48 -c:v libx264 -preset ultrafast -g 6 -c:a ac3 -b:a 64k -f mpegts -mpegts_m2ts_mode 1 "$out/h264_ac3.m2ts"
ff $v $a48 -c:v mpeg2video -b:v 300k -g 6 -bf 2 -c:a mp2 -b:a 64k -f vob "$out/mpeg2_mp2.vob"
ff $v $a48 -r 25 -c:v mpeg1video -b:v 300k -g 6 -c:a mp2 -b:a 64k -f mpeg "$out/mpeg1_mp2.mpg"
ff $v $a -c:v mpeg4 -b:v 200k -g 6 -bf 2 -c:a libmp3lame -b:a 48k "$out/mpeg4_mp3.avi"
ff $v $a -c:v mjpeg -q:v 8 -c:a pcm_s16le "$out/mjpeg_pcm.avi"
ff $v $a -c:v msmpeg4 -b:v 200k -g 6 -c:a wmav2 -b:a 48k "$out/mp43_wmav2.avi"
ff $v $a -c:v flv -b:v 200k -g 6 -c:a libmp3lame -b:a 48k "$out/flv1_mp3.flv"
ff $v $a -c:v libx264 -preset ultrafast -g 6 -c:a aac -b:a 48k "$out/h264_aac.flv"
ff $v $a -c:v libtheora -b:v 200k -g 6 -c:a libvorbis "$out/theora_vorbis.ogv"
ff $a48 -c:a libopus -b:a 32k "$out/opus.opus"
ff $a48 -ac 6 -c:a libopus -b:a 96k "$out/opus_51.mka"
ff $a -c:a flac "$out/flac.oga"
ff $v $a -c:v wmv2 -b:v 200k -g 6 -c:a wmav2 -b:a 48k "$out/wmv2_wmav2.wmv"
ff $v $a -c:v wmv1 -b:v 200k -g 6 -c:a wmav1 -b:a 48k "$out/wmv1_wmav1.asf"
ff $v $a -c:v mpeg4 -b:v 200k -g 6 -c:a aac -b:a 48k "$out/mpeg4_aac.mp4"
ff $v $a -c:v mjpeg -q:v 8 -c:a pcm_s16be "$out/mjpeg_pcm.mov"
ff $v $a -c:v libx264 -preset ultrafast -g 6 -c:a aac -b:a 48k -movflags frag_keyframe+empty_moov "$out/h264_aac_frag.mp4"
ff $v $a -c:v h263 -b:v 200k -g 6 -c:a aac -b:a 48k "$out/h263_aac.3gp"
ff $v $a -c:v libx265 -preset ultrafast -x265-params log-level=error -g 6 -c:a alac "$out/hevc_alac.mov"
}
if [ -d "$fate" ]; then
  ff -i "$fate/vc1/SA00040.vc1" -c copy -frames:v 12 "$out/vc1_advanced.mkv"
  ff -i "$fate/vc1/SMM0005.rcv" -c copy -frames:v 4 "$out/wmv3.mkv"
  ff -i "$fate/vc1/ilaced_twomv.vc1" -c copy -frames:v 1 "$out/vc1_interlaced.mkv"
  ff -i "$fate/wmv8/wmv8_x8intra.wmv" -c copy -t 0.6 "$out/wmv2_x8.wmv"
  ff -i "$fate/wmapro/Beethovens_9th-1_small.wma" -c copy -t 1.5 "$out/wmapro.wma"
  ff -i "$fate/wmavoice/streaming_CBR-7K.wma" -c copy -t 3 "$out/wmavoice.wma"
  ff -i "$fate/lossless-audio/luckynight-partial.wma" -c copy -t 1 "$out/wmalossless.wma"
  ff -i "$fate/dts/master_audio_7.1_24bit.dts" -c copy -t 0.3 "$out/dts_hd_ma.mkv"
  ff -i "$fate/dts/dts_es.dts" -c copy -t 0.5 "$out/dts_es.mkv"
  ff -i "$fate/dts/dtsx_7.1.4_24bit.dts" -c copy "$out/dts_x.mkv"
  ff -i "$fate/truehd/atmos.thd" -c copy -t 0.5 "$out/truehd_atmos.mkv"
  ff -i "$fate/sub/pgs_sub.sup" -map 0 -c copy -f matroska "$out/pgs.mks"
  ff -i "$fate/sub/vobsub.idx" -map 0 -c copy -t 60 -f matroska "$out/vobsub.mks"
  head -c 40044 "$fate/sub/dvbsubtest_filter.ts" > "$out/dvbsub.ts"
  head -c 60160 "$fate/mpegts/loewe.ts" > "$out/loewe.ts"
  cp "$fate/mpegps/pcm_aud.mpg" "$out/pcm_aud.mpg"
  head -c 60160 "$fate/aac/latm_stereo_to_51.ts" > "$out/latm.ts" 2> /dev/null
  cp "$fate/vp9-test-vectors/vp90-2-02-size-16x16.webm" "$out/vp9_16x16.webm" 2> /dev/null
  cp "$fate/ogg/empty_theora_packets.ogv" "$out/theora_empty_packets.ogv"
  ff -i "$fate/vp8-test-vectors-r1/vp80-00-comprehensive-007.ivf" -c copy -frames:v 10 "$out/vp8_vector.mkv"
fi
# The readers merged later (formats-containers, formats-real): MXF, PCM wrappers, raw streams,
# RealMedia, QCP, WTV.
# shellcheck disable=SC2086
{
ff $v $a48 -r 25 -c:v mpeg2video -b:v 300k -g 6 -c:a pcm_s16le "$out/mpeg2_pcm.mxf"
ff $a -c:a pcm_s16le "$out/pcm.wav"
ff $a -c:a pcm_s16le -f w64 "$out/pcm.w64"
ff $a -c:a pcm_s16be "$out/pcm.aiff"
ff $a -c:a pcm_s16le "$out/pcm.caf"
ff $v -c:v libx264 -preset ultrafast -g 6 -bf 2 -f h264 "$out/raw.h264"
ff $v -c:v libx265 -preset ultrafast -x265-params log-level=error -g 6 -f hevc "$out/raw.hevc"
ff $v -c:v mpeg4 -b:v 200k -g 6 -f m4v "$out/raw.m4v"
ff $v -c:v libvpx -b:v 150k -g 6 -f ivf "$out/vp8.ivf"
ff $v -frames:v 3 -pix_fmt yuv420p "$out/raw.y4m"
ff $a -c:a aac -b:a 48k -f adts "$out/raw.aac"
ff $a48 -c:a ac3 -b:a 64k "$out/raw.ac3"
ff $a -c:a libmp3lame -b:a 48k "$out/raw.mp3"
ff $a -c:a flac "$out/raw.flac"
}
real="$media/real"
containers="$media/containers"
[ -f "$real/sipr_5k0.rm" ] && cp "$real/sipr_5k0.rm" "$out/sipr.rm"
[ -f "$real/ra_cook.rm" ] && cp "$real/ra_cook.rm" "$out/cook.rm"
[ -f "$real/ra4_288.ra" ] && cp "$real/ra4_288.ra" "$out/ra288.ra"
[ -f "$real/rv30.rm" ] && head -c 120000 "$real/rv30.rm" > "$out/rv30.rm"
[ -f "$containers/0036580847.QCP" ] && cp "$containers/0036580847.QCP" "$out/qcelp.qcp"
[ -f "$containers/law-and-order-partial.wtv" ] && head -c 262144 "$containers/law-and-order-partial.wtv" > "$out/recording.wtv"
ls -l "$out" | awk 'NR > 1 { print $5, $9 }'
